// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#include "engine/engine.h"

#include <sys/stat.h>

#include <chrono>
#include <filesystem>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "absl/algorithm/container.h"
#include "absl/log/check.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/notification.h"
#include "absl/time/time.h"
#include "base/config_file_stream.h"
#include "base/file/temp_dir.h"
#include "base/file_util.h"
#include "base/stored_file.h"
#include "base/thread.h"
#include "config/character_form_manager.h"
#include "config/config_handler.h"
#include "converter/candidate.h"
#include "converter/converter_interface.h"
#include "converter/segments.h"
#include "data_manager/data_manager.h"
#include "data_manager/testing/mock_data_manager.h"
#include "dictionary/user_dictionary_storage.h"
#include "engine/modules.h"
#include "engine/supplemental_model_interface.h"
#include "prediction/user_history_storage.h"
#include "protocol/engine_builder.pb.h"
#include "protocol/user_dictionary_storage.pb.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"
#include "testing/test_peer.h"

namespace mozc {
namespace prediction {

class UserHistoryStorageTestPeer
    : public testing::TestPeer<UserHistoryStorage> {
 public:
  using testing::TestPeer<UserHistoryStorage>::TestPeer;

  PEER_METHOD(AsyncLoad);

  // Holds the save task open after it has written its snapshot.
  void PauseAfterSnapshot(absl::Notification& release) {
    absl::Notification saved;
    value_.task_manager_.Schedule([&] {
      EXPECT_TRUE(value_.Save());
      saved.Notify();
      EXPECT_TRUE(release.WaitForNotificationWithTimeout(absl::Seconds(30)));
    });
    saved.WaitForNotification();
  }
};

}  // namespace prediction

namespace engine {

namespace {

class SupplementalModelForTesting : public engine::SupplementalModelInterface {
 public:
  bool LoadAsync(const EngineReloadRequest& request) override {
    ++load_async_count_;
    last_request_ = request;
    return true;
  }

  void ClearOldModels() override { ++clear_old_models_count_; }

  int load_async_count() const { return load_async_count_; }
  int clear_old_models_count() const { return clear_old_models_count_; }
  const EngineReloadRequest& last_request() const { return last_request_; }

 private:
  int load_async_count_ = 0;
  int clear_old_models_count_ = 0;
  EngineReloadRequest last_request_;
};

constexpr absl::string_view kMockMagicNumber = "MOCK";
constexpr absl::string_view kOssMagicNumber = "\xEFMOZC\x0D\x0A";
constexpr int kMiddlePriority = 50;

// All tests share the manager, so its file must not be in the folder of one of
// them: a file in a folder that is gone cannot be cleared.
class CharacterFormHistoryEnvironment : public ::testing::Environment {
 public:
  void SetUp() override {
    config::CharacterFormManager::GetCharacterFormManager();
  }
};

::testing::Environment* const kCharacterFormHistoryEnvironment =
    ::testing::AddGlobalTestEnvironment(new CharacterFormHistoryEnvironment);
}  // namespace

class EngineTest : public testing::TestWithTempUserProfile {
 protected:
  EngineTest() {
    const std::string mock_path =
        testing::GetSourcePath({"data_manager", "testing", "mock_mozc.data"});
    mock_request_.set_file_path(mock_path);
    mock_request_.set_magic_number(kMockMagicNumber);
    mock_request_.set_priority(kMiddlePriority);

    const std::string oss_path =
        testing::GetSourcePath({"data_manager", "oss", "mozc.data"});
    oss_request_.set_file_path(oss_path);
    oss_request_.set_magic_number(kOssMagicNumber);
    oss_request_.set_priority(kMiddlePriority);

    const std::string invalid_path =
        testing::GetSourcePath({"data_manager", "invalid", "mozc.data"});
    invalid_path_request_.set_file_path(invalid_path);
    invalid_path_request_.set_magic_number(kOssMagicNumber);
    invalid_path_request_.set_priority(kMiddlePriority);

    invalid_data_request_.set_file_path(mock_path);
    invalid_data_request_.set_magic_number(kOssMagicNumber);
    invalid_data_request_.set_priority(kMiddlePriority);

    mock_version_ = DataManager::CreateFromFile(mock_request_.file_path(),
                                                mock_request_.magic_number())
                        .value()
                        ->GetDataVersion();
    oss_version_ = DataManager::CreateFromFile(oss_request_.file_path(),
                                               oss_request_.magic_number())
                       .value()
                       ->GetDataVersion();
  }

  void SetUp() override {
    engine_ = Engine::CreateEngine();
    engine_->SetAlwaysWaitForTesting(true);
  }

  std::unique_ptr<Engine> engine_;

  std::string mock_version_;
  std::string oss_version_;

  EngineReloadRequest mock_request_;
  EngineReloadRequest oss_request_;
  EngineReloadRequest invalid_path_request_;
  EngineReloadRequest invalid_data_request_;
};

TEST_F(EngineTest, ExternalDictionaryMultiSourceConfigReload) {
  const auto dir = testing::MakeTempDirectoryOrDie();
  const std::string first = FileUtil::JoinPath(dir.path(), "one.tsv");
  const std::string second = FileUtil::JoinPath(dir.path(), "two.tsv");
  ASSERT_TRUE(FileUtil::SetContents(first, "ぐう\t第一\n").ok());
  ASSERT_TRUE(FileUtil::SetContents(second, "ぐう\t第二\n").ok());
  config::Config config = config::ConfigHandler::GetCopiedConfig();
  config.set_enable_external_dictionary(true);
  config.set_external_dictionary_path(first);
  config.clear_external_dictionary_paths();
  config.add_external_dictionary_paths(first);
  config.add_external_dictionary_paths(second);
  config::ConfigHandler::SetConfig(config);
  auto modules = Modules::Create(std::make_unique<testing::MockDataManager>());
  ASSERT_TRUE(modules.ok());
  ASSERT_TRUE(engine_->ReloadModules(std::move(*modules)).ok());
  auto manager = engine_->GetModulesForTesting().GetExternalDictionaryManager();
  ASSERT_NE(manager, nullptr);
  ASSERT_TRUE(manager->PollOnceForTesting().ok());
  EXPECT_EQ(manager->LookupExact("ぐう"),
            (std::vector<std::string>{"第一", "第二"}));
  config.set_enable_external_dictionary(false);
  config::ConfigHandler::SetConfig(config);
  EXPECT_TRUE(engine_->Reload());
  EXPECT_TRUE(manager->LookupExact("ぐう").empty());
  config.clear_external_dictionary_paths();
  config.set_external_dictionary_path("");
  config::ConfigHandler::SetConfig(config);
}

TEST_F(EngineTest, ExternalDictionaryConfigSurvivesEngineReload) {
  const auto dir = testing::MakeTempDirectoryOrDie();
  const std::string path = FileUtil::JoinPath(dir.path(), "external.tsv");
  ASSERT_TRUE(FileUtil::SetContents(path, "001234\tテスト会社\n").ok());
  config::Config config = config::ConfigHandler::GetCopiedConfig();
  config.set_enable_external_dictionary(true);
  config.set_external_dictionary_path(path);
  config::ConfigHandler::SetConfig(config);
  auto modules = Modules::Create(std::make_unique<testing::MockDataManager>());
  ASSERT_TRUE(modules.ok());
  ASSERT_TRUE(engine_->ReloadModules(std::move(*modules)).ok());
  auto manager = engine_->GetModulesForTesting().GetExternalDictionaryManager();
  ASSERT_NE(manager, nullptr);
  EXPECT_EQ(manager->GetStatus().path, path);
  ASSERT_TRUE(manager->PollOnceForTesting().ok());
  EXPECT_EQ(manager->LookupExact("001234").size(), 1u);

  config.set_enable_external_dictionary(false);
  config::ConfigHandler::SetConfig(config);
  EXPECT_TRUE(engine_->Reload());
  EXPECT_EQ(manager->GetStatus().state,
            dictionary::ExternalDictionaryManager::State::kDisabled);
  EXPECT_TRUE(manager->LookupExact("001234").empty());

  config.set_enable_external_dictionary(true);
  config.set_external_dictionary_path(path);
  config::ConfigHandler::SetConfig(config);
  EXPECT_TRUE(engine_->Reload());
  ASSERT_TRUE(manager->PollOnceForTesting().ok());
  EXPECT_EQ(manager->LookupExact("001234").size(), 1u);

  // Restore settings before subsequent tests in this process.
  config.set_enable_external_dictionary(false);
  config.set_external_dictionary_path("");
  config::ConfigHandler::SetConfig(config);
  EXPECT_TRUE(engine_->Reload());
}

TEST_F(EngineTest, ReloadModulesTest) {
  std::unique_ptr<Modules> modules =
      engine::Modules::Create(std::make_unique<testing::MockDataManager>())
          .value();

  CHECK_OK(engine_->ReloadModules(std::move(modules)));
}

// Tests the interaction with DataLoader for successful Engine
// reload event.
TEST_F(EngineTest, DataLoadSuccessfulScenarioTest) {
  EngineReloadResponse response;

  // The engine is not updated yet.
  EXPECT_NE(engine_->GetDataVersion(), mock_version_);

  // The engine is updated with the request.
  EXPECT_TRUE(engine_->SendEngineReloadRequest(mock_request_));
  EXPECT_TRUE(engine_->MaybeReloadEngine(&response));
  EXPECT_EQ(engine_->GetDataVersion(), mock_version_);

  // The engine is not updated with the same request.
  EXPECT_FALSE(engine_->SendEngineReloadRequest(mock_request_));
  EXPECT_FALSE(engine_->MaybeReloadEngine(&response));
  EXPECT_EQ(engine_->GetDataVersion(), mock_version_);
}

// Tests situations to handle multiple new requests.
TEST_F(EngineTest, DataUpdateSuccessfulScenarioTest) {
  EngineReloadResponse response;

  // Send a request, and update the engine.
  EXPECT_TRUE(engine_->SendEngineReloadRequest(mock_request_));
  EXPECT_TRUE(engine_->MaybeReloadEngine(&response));
  EXPECT_EQ(engine_->GetDataVersion(), mock_version_);

  // Send another request, and update the engine again.
  EXPECT_TRUE(engine_->SendEngineReloadRequest(oss_request_));
  EXPECT_TRUE(engine_->MaybeReloadEngine(&response));
  EXPECT_EQ(engine_->GetDataVersion(), oss_version_);
}

// Tests the interaction with DataLoader in the situation where
// requested data is broken.
TEST_F(EngineTest, ReloadInvalidDataTest) {
  EXPECT_TRUE(engine_->SendEngineReloadRequest(invalid_path_request_));

  // The new request is performed, but it returns invalid data.
  EngineReloadResponse response;
  EXPECT_FALSE(engine_->MaybeReloadEngine(&response));

  // Sends the same request again, but the request is already marked as
  // unregistered.
  EXPECT_FALSE(engine_->SendEngineReloadRequest(invalid_path_request_));
  EXPECT_FALSE(engine_->MaybeReloadEngine(&response));
}

// Tests the rollback scenario
TEST_F(EngineTest, RollbackDataTest) {
  // Sends multiple requests three times.
  EXPECT_TRUE(engine_->SendEngineReloadRequest(mock_request_));
  EXPECT_TRUE(engine_->SendEngineReloadRequest(invalid_path_request_));
  EXPECT_TRUE(engine_->SendEngineReloadRequest(invalid_data_request_));

  // The last two requests are invalid. The first request is immediately used as
  // a fallback.
  EngineReloadResponse response;
  EXPECT_TRUE(engine_->MaybeReloadEngine(&response));
  EXPECT_EQ(response.request().file_path(), mock_request_.file_path());

  // DataVersion comes from the first request (i.e. mock_request_).
  EXPECT_EQ(engine_->GetDataVersion(), mock_version_);
}

TEST_F(EngineTest, SupplementalModelReloadTest) {
  // Requests sent while converter_ is nullptr are deferred, keeping the latest.
  EXPECT_TRUE(engine_->SendSupplementalModelReloadRequest(mock_request_));
  EXPECT_TRUE(engine_->SendSupplementalModelReloadRequest(oss_request_));
  engine_->ClearOldSupplementalModels();

  auto supplemental_model = std::make_unique<SupplementalModelForTesting>();
  const SupplementalModelForTesting* supplemental_model_ptr =
      supplemental_model.get();
  std::unique_ptr<Modules> modules =
      engine::ModulesPresetBuilder()
          .PresetSupplementalModel(std::move(supplemental_model))
          .Build(std::make_unique<testing::MockDataManager>())
          .value();
  CHECK_OK(engine_->ReloadModules(std::move(modules)));

  // The pending latest request is loaded upon converter_ initialization.
  EXPECT_EQ(supplemental_model_ptr->load_async_count(), 1);
  EXPECT_EQ(supplemental_model_ptr->last_request().file_path(),
            oss_request_.file_path());

  // Subsequent requests after converter_ is initialized are loaded immediately.
  EXPECT_TRUE(engine_->SendSupplementalModelReloadRequest(mock_request_));
  EXPECT_EQ(supplemental_model_ptr->load_async_count(), 2);
  EXPECT_EQ(supplemental_model_ptr->last_request().file_path(),
            mock_request_.file_path());
  engine_->ClearOldSupplementalModels();
  EXPECT_EQ(supplemental_model_ptr->clear_old_models_count(), 1);
}

// EncryptedStringStorage::Save() uses CryptProtectData on Windows, which fails
// with ERROR_ACCESS_DENIED on headless test VMs without a user profile.
TEST_F(EngineTest, ReloadModulesSyncsUserHistoryStorageTest) {
  ASSERT_OK_AND_ASSIGN(
      std::unique_ptr<Modules> initial_modules,
      engine::Modules::Create(std::make_unique<testing::MockDataManager>()));
  ASSERT_OK(engine_->ReloadModules(std::move(initial_modules)));

  EXPECT_TRUE(engine_->AddUserHistory("てすと", "テスト"));
  EXPECT_TRUE(engine_->Sync());
  EXPECT_TRUE(engine_->Wait());
  EXPECT_FALSE(
      engine_->GetModulesForTesting().GetUserHistoryStorage().IsEmpty());

  // Simulate DataLoader building a new Modules instance in the background while
  // the user history file still exists on disk.
  ASSERT_OK_AND_ASSIGN(
      std::unique_ptr<Modules> prebuilt_modules,
      engine::Modules::Create(std::make_unique<testing::MockDataManager>()));
  prebuilt_modules->GetUserHistoryStorage().Wait();
  EXPECT_FALSE(prebuilt_modules->GetUserHistoryStorage().IsEmpty());

  // Clear user prediction on the active engine before ReloadModules swaps in
  // the prebuilt Modules instance.
  EXPECT_TRUE(engine_->ClearUserPrediction());
  EXPECT_TRUE(
      engine_->GetModulesForTesting().GetUserHistoryStorage().IsEmpty());

  ASSERT_OK(engine_->ReloadModules(std::move(prebuilt_modules)));
  EXPECT_TRUE(
      engine_->GetModulesForTesting().GetUserHistoryStorage().IsEmpty());

  // Conversely, user history added to the active engine after another Modules
  // instance was prebuilt must be in the engine after ReloadModules.
  ASSERT_OK_AND_ASSIGN(
      std::unique_ptr<Modules> empty_prebuilt_modules,
      engine::Modules::Create(std::make_unique<testing::MockDataManager>()));
  empty_prebuilt_modules->GetUserHistoryStorage().Wait();
  EXPECT_TRUE(empty_prebuilt_modules->GetUserHistoryStorage().IsEmpty());

  EXPECT_TRUE(engine_->AddUserHistory("あたらしい", "新しい"));
  ASSERT_OK(engine_->ReloadModules(std::move(empty_prebuilt_modules)));
  EXPECT_FALSE(
      engine_->GetModulesForTesting().GetUserHistoryStorage().IsEmpty());
}

// The history of the engine in use goes on in the modules that replace its own
// (#491). They were built before, with a copy that may be old by now.
class ReplaceModulesTest : public EngineTest {
 protected:
  void SetUp() override {
    EngineTest::SetUp();
    ASSERT_OK(engine_->ReloadModules(Build()));
    ASSERT_TRUE(engine_->Wait());
    Learn("むかし", "昔");
    ASSERT_TRUE(Save());
  }

  static std::unique_ptr<Modules> Build() {
    auto modules =
        Modules::Create(std::make_unique<testing::MockDataManager>()).value();
    modules->GetUserHistoryStorage().Wait();
    return modules;
  }

  static bool Has(const prediction::UserHistoryStorage& history,
                  absl::string_view key, absl::string_view value) {
    const auto entry = history.Lookup(key, value);
    return entry && !entry->removed() && entry->suggestion_freq() > 0;
  }

  prediction::UserHistoryStorage& History() {
    return engine_->GetModulesForTesting().GetUserHistoryStorage();
  }

  bool Learned(absl::string_view key, absl::string_view value) {
    return Has(History(), key, value);
  }

  // What the next start would read.
  static bool Saved(absl::string_view key, absl::string_view value) {
    prediction::UserHistoryStorage saved;
    EXPECT_TRUE(saved.Wait());
    return Has(saved, key, value);
  }

  void Learn(absl::string_view key, absl::string_view value) {
    EXPECT_TRUE(engine_->AddUserHistory(key, value));
    EXPECT_TRUE(Learned(key, value));
  }

  bool Delete(absl::string_view key, absl::string_view value) {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key(key);
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = candidate->content_key = std::string(key);
    candidate->value = candidate->content_value = std::string(value);
    return engine_->GetConverter()->DeleteCandidateFromHistory(segments, 0, 0);
  }

  bool Save() { return engine_->Sync() && engine_->Wait(); }

  const std::string path_ = ConfigFileStream::GetFileName("user://.history.db");
};

TEST_F(ReplaceModulesTest, KeepsTheLatestHistory) {
  enum class Change { kLearn, kDelete, kClear };
  enum class Disk { kUsable, kUnreadable, kUnwritable };
  for (const Change change :
       {Change::kLearn, Change::kDelete, Change::kClear}) {
    for (const Disk disk :
         {Disk::kUsable, Disk::kUnreadable, Disk::kUnwritable}) {
      SCOPED_TRACE(
          absl::StrCat(static_cast<int>(change), "/", static_cast<int>(disk)));
      ASSERT_TRUE(engine_->ClearUserPrediction());
      Learn("むかし", "昔");
      ASSERT_TRUE(Save());
      std::unique_ptr<Modules> modules = Build();
      ASSERT_TRUE(Has(modules->GetUserHistoryStorage(), "むかし", "昔"));

      switch (change) {
        case Change::kLearn:
          Learn("あたらしい", "新しい");
          break;
        case Change::kDelete:
          ASSERT_TRUE(Delete("むかし", "昔"));
          break;
        case Change::kClear:
          ASSERT_TRUE(engine_->ClearUserPrediction());
          Learn("あたらしい", "新しい");
          break;
      }
      const std::string tmp = absl::StrCat(path_, ".tmp");
      if (disk == Disk::kUnreadable) {
        // Saved first: a pending change would write a readable file again.
        ASSERT_TRUE(Save());
        ASSERT_OK(FileUtil::SetContents(path_, "broken"));
      } else if (disk == Disk::kUnwritable) {
        ASSERT_OK(FileUtil::CreateDirectory(tmp));
        ASSERT_FALSE(Save());
      }

      ASSERT_OK(engine_->ReloadModules(std::move(modules)));
      EXPECT_EQ(Learned("むかし", "昔"), change == Change::kLearn);
      EXPECT_EQ(Learned("あたらしい", "新しい"), change != Change::kDelete);

      // Learning goes on, and nothing that was deleted comes back later.
      if (disk == Disk::kUnwritable) ASSERT_OK(FileUtil::RemoveDirectory(tmp));
      Learn("つぎ", "次");
      ASSERT_TRUE(Save());
      EXPECT_TRUE(Saved("つぎ", "次"));
      EXPECT_EQ(Saved("むかし", "昔"), change == Change::kLearn);
      EXPECT_EQ(Saved("あたらしい", "新しい"), change != Change::kDelete);
    }
  }
}

// What is learned while the file cannot be read goes on with the history.
TEST_F(ReplaceModulesTest, KeepsWhatWasLearnedWhileTheFileCannotBeRead) {
  engine_.reset();
  ASSERT_EQ(::chmod(path_.c_str(), 0), 0);
  engine_ = Engine::CreateEngine(Build()).value();
  Learn("あたらしい", "新しい");
  EXPECT_FALSE(Save());
  ASSERT_OK(engine_->ReloadModules(Build()));
  EXPECT_TRUE(Learned("あたらしい", "新しい"));
  EXPECT_FALSE(Save());
  ASSERT_EQ(::chmod(path_.c_str(), 0600), 0);
  engine_.reset();
  EXPECT_TRUE(Saved("むかし", "昔"));
  EXPECT_TRUE(Saved("あたらしい", "新しい"));
}

#ifdef __APPLE__
// The history of segments is opened again for the new modules.
TEST_F(ReplaceModulesTest, ClearedSegmentHistoryDoesNotComeBack) {
  const std::string path = ConfigFileStream::GetFileName("user://segment.db");
  engine_.reset();
  ASSERT_OK_AND_ASSIGN(const std::string empty, FileUtil::GetContents(path));
  std::string learned = empty;
  // The first item: a fingerprint, the time of use and the value.
  ASSERT_GT(learned.size(), 28);
  learned.replace(12, 16, std::string(16, '\1'));
  ASSERT_OK(FileUtil::SetContents(path, learned));

  ASSERT_EQ(::chmod(path.c_str(), 0), 0);
  engine_ = Engine::CreateEngine(Build()).value();
  ASSERT_EQ(::chmod(path.c_str(), 0600), 0);
  ASSERT_EQ(::chflags(path.c_str(), UF_IMMUTABLE), 0);
  EXPECT_FALSE(engine_->ClearUserHistory());
  ASSERT_EQ(::chflags(path.c_str(), 0), 0);
  EXPECT_EQ(FileUtil::GetContents(path).value_or(""), learned);
  ASSERT_OK(engine_->ReloadModules(Build()));
  EXPECT_EQ(FileUtil::GetContents(path).value_or(""), empty);
}
#endif  // __APPLE__

// For the rejections of corrections, see external_persistence_test.cc.
TEST_F(ReplaceModulesTest, ClearReportsEachFileThatIsLeft) {
  EXPECT_TRUE(engine_->ClearUserHistory());
  // A folder where a file is to be removed.
  for (const absl::string_view name : {"segment.db", "boundary.db"}) {
    SCOPED_TRACE(name);
    const std::string path =
        ConfigFileStream::GetFileName(absl::StrCat("user://", name));
    const std::string broken = absl::StrCat(path, ".broken");
    ASSERT_OK(FileUtil::CreateDirectory(broken));
    ASSERT_OK(FileUtil::SetContents(FileUtil::JoinPath(broken, "x"), "x"));
    EXPECT_FALSE(engine_->ClearUserHistory());
    ASSERT_OK(FileUtil::Unlink(FileUtil::JoinPath(broken, "x")));
    ASSERT_OK(FileUtil::RemoveDirectory(broken));
    EXPECT_TRUE(engine_->ClearUserHistory());
  }
}

TEST_F(ReplaceModulesTest, ClearUnusedFailsOnlyWithSomethingToDelete) {
  // Without a word that is left, the file is removed and not written.
  Learn("のこる", "残る");
  ASSERT_TRUE(Save());
  EXPECT_TRUE(engine_->ClearUnusedUserPrediction());
  const std::string tmp = absl::StrCat(path_, ".tmp");
  ASSERT_OK(FileUtil::CreateDirectory(tmp));
  // Nothing is unused.
  EXPECT_TRUE(engine_->ClearUnusedUserPrediction());
  ASSERT_TRUE(Delete("むかし", "昔"));
  EXPECT_FALSE(engine_->ClearUnusedUserPrediction());
  ASSERT_OK(FileUtil::RemoveDirectory(tmp));
  EXPECT_TRUE(engine_->ClearUnusedUserPrediction());
  EXPECT_FALSE(Saved("むかし", "昔"));

  ASSERT_TRUE(engine_->ClearUserPrediction());
  EXPECT_TRUE(engine_->ClearUnusedUserPrediction());  // There is no file.
}

// The user presses the button right after the start of the server.
TEST_F(ReplaceModulesTest, ClearUnusedWaitsForTheFirstReading) {
  class SlowDisk : public StoredFileCalls {
   public:
    explicit SlowDisk(std::string path) : path_(std::move(path)) {
      SetForUnitTest(this);
    }
    ~SlowDisk() override { SetForUnitTest(nullptr); }
    int Open(const char* path, int flags, mode_t mode) override {
      if (path_ == path) {
        release.WaitForNotificationWithTimeout(absl::Seconds(5));
      }
      return StoredFileCalls::Open(path, flags, mode);
    }
    absl::Notification release;

   private:
    const std::string path_;
  };
  engine_.reset();
  ASSERT_EQ(::chmod(path_.c_str(), 0), 0);
  SlowDisk disk(path_);
  engine_ =
      Engine::CreateEngine(
          Modules::Create(std::make_unique<testing::MockDataManager>()).value())
          .value();
  ASSERT_FALSE(disk.release.HasBeenNotified());
  Thread responding([&disk] {
    absl::SleepFor(absl::Milliseconds(200));
    disk.release.Notify();
  });
  EXPECT_FALSE(engine_->ClearUnusedUserPrediction());
  responding.Join();
  ASSERT_EQ(::chmod(path_.c_str(), 0600), 0);
  engine_.reset();
}

TEST_F(ReplaceModulesTest, KeepsAChangeMadeAfterTheSnapshotOfASave) {
  std::unique_ptr<Modules> modules = Build();
  Learn("まえ", "前");
  absl::Notification release;
  prediction::UserHistoryStorageTestPeer(History()).PauseAfterSnapshot(release);
  Learn("あと", "後");
  // The replacement waits for the save if it gets there before the release.
  // Either order must keep both.
  Thread replace(
      [&] { EXPECT_OK(engine_->ReloadModules(std::move(modules))); });
  release.Notify();
  replace.Join();
  EXPECT_TRUE(Learned("まえ", "前"));
  EXPECT_TRUE(Learned("あと", "後"));
  ASSERT_TRUE(Save());
  EXPECT_TRUE(Saved("まえ", "前"));
  EXPECT_TRUE(Saved("あと", "後"));
}

TEST_F(ReplaceModulesTest, DropsACopyThatIsStillBeingRead) {
  std::unique_ptr<Modules> modules = Build();
  prediction::UserHistoryStorage& copy = modules->GetUserHistoryStorage();
  Learn("あたらしい", "新しい");
  auto lock = copy.AcquireUniqueLock();
  prediction::UserHistoryStorageTestPeer(copy).AsyncLoad();
  // The read may end before the copy is dropped. Either order must do.
  Thread replace(
      [&] { EXPECT_OK(engine_->ReloadModules(std::move(modules))); });
  lock.unlock();
  replace.Join();
  EXPECT_TRUE(Learned("むかし", "昔"));
  EXPECT_TRUE(Learned("あたらしい", "新しい"));
}

TEST_F(ReplaceModulesTest, DroppingTheCopyDoesNotWriteTheFile) {
  std::unique_ptr<Modules> modules = Build();
  Learn("あたらしい", "新しい");  // Not saved.
  ASSERT_OK_AND_ASSIGN(const std::string before, FileUtil::GetContents(path_));
  ASSERT_OK(engine_->ReloadModules(std::move(modules)));
  // Each save uses another salt.
  ASSERT_OK_AND_ASSIGN(const std::string after, FileUtil::GetContents(path_));
  EXPECT_TRUE(before == after);
  EXPECT_TRUE(Learned("あたらしい", "新しい"));
}

TEST_F(ReplaceModulesTest, CanBeRepeatedWhileAnOldConverterIsHeld) {
  std::shared_ptr<const ConverterInterface> old = engine_->GetConverter();
  std::unique_ptr<Modules> second = Build();
  std::unique_ptr<Modules> third = Build();
  Learn("いち", "一");
  ASSERT_OK(engine_->ReloadModules(std::move(second)));
  Learn("に", "二");
  ASSERT_OK(engine_->ReloadModules(std::move(third)));
  old.reset();
  Learn("さん", "三");
  ASSERT_TRUE(Save());
  for (const auto& [key, value] : {std::pair{"むかし", "昔"},
                                   {"いち", "一"},
                                   {"に", "二"},
                                   {"さん", "三"}}) {
    SCOPED_TRACE(key);
    EXPECT_TRUE(Learned(key, value));
    EXPECT_TRUE(Saved(key, value));
  }
}

TEST_F(ReplaceModulesTest, SavesWhatIsLearnedAfterwardsWhenTheEngineEnds) {
  Learn("まえ", "前");
  ASSERT_OK(engine_->ReloadModules(Build()));
  Learn("あと", "後");
  engine_.reset();
  EXPECT_TRUE(Saved("むかし", "昔"));
  EXPECT_TRUE(Saved("まえ", "前"));
  EXPECT_TRUE(Saved("あと", "後"));
}

// What the dictionary tool does: it saves the file, then asks for a reload.
TEST_F(ReplaceModulesTest, ReloadTakesAddedAndRemovedWords) {
  const std::string path =
      ConfigFileStream::GetFileName("user://user_dictionary.db");
  auto time = std::filesystem::file_time_type::clock::now();
  const auto save = [&](bool with_word) {
    UserDictionaryStorage storage(path);
    ASSERT_TRUE(storage.Lock());
    ASSERT_OK(storage.CreateDictionary("test"));
    if (with_word) {
      auto* entry = storage.GetProto().mutable_dictionaries(0)->add_entries();
      entry->set_key("てすとご");
      entry->set_value("試験語");
      entry->set_pos(user_dictionary::UserDictionary::NOUN);
    }
    ASSERT_OK(storage.Save());
    ASSERT_TRUE(storage.UnLock());
    // A file with the same time is not read again.
    time += std::chrono::seconds(10);
    std::filesystem::last_write_time(path, time);
  };
  const auto usable = [&] {
    std::vector<UserDictionaryLookupResult> results;
    engine_->GetConverter()->LookupUserDictionaryPrefixEntries("てすとご",
                                                               &results);
    return absl::c_any_of(
        results, [](const auto& result) { return result.value == "試験語"; });
  };
  ASSERT_FALSE(usable());
  for (const bool with_word : {true, false}) {
    SCOPED_TRACE(with_word);
    ASSERT_NO_FATAL_FAILURE(save(with_word));
    ASSERT_TRUE(engine_->ReloadAndWait());
    EXPECT_EQ(usable(), with_word);
  }
}

TEST_F(ReplaceModulesTest, ReadsTheUserDictionaryAgain) {
  std::unique_ptr<Modules> modules = Build();
  modules->GetUserDictionary().WaitForReloader();
  ASSERT_TRUE(
      engine_->GetModulesForTesting().GetUserDictionary().AddSuppressionEntry(
          "グーグル", "グーグル"));
  ASSERT_FALSE(
      modules->GetUserDictionary().IsSuppressedEntry("ぐーぐる", "グーグル"));
  ASSERT_OK(engine_->ReloadModules(std::move(modules)));
  EXPECT_TRUE(
      engine_->GetModulesForTesting().GetUserDictionary().IsSuppressedEntry(
          "ぐーぐる", "グーグル"));
}

TEST_F(ReplaceModulesTest, BrokenDataLeavesTheHistoryInUse) {
  Learn("まえ", "前");
  ASSERT_TRUE(engine_->SendEngineReloadRequest(invalid_data_request_));
  EngineReloadResponse response;
  ASSERT_FALSE(engine_->MaybeReloadEngine(&response));
  Learn("あと", "後");
  ASSERT_TRUE(Save());
  EXPECT_TRUE(Saved("まえ", "前"));
  EXPECT_TRUE(Saved("あと", "後"));
}
}  // namespace engine
}  // namespace mozc
