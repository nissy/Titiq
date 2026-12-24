// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <utility>

#include "base/file/temp_dir.h"
#include "base/file_util.h"
#include "base/system_util.h"
#include "composer/table.h"
#include "engine/engine.h"
#include "engine/engine_factory.h"
#include "engine/modules.h"
#include "engine/zenz_rejection_store.h"
#include "prediction/user_history_storage.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "session/session.h"
#include "session/zenz_test_peer.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc::session {
namespace {

using commands::KeyEvent;
using commands::SessionCommand;
using engine::ZenzChange;
using engine::ZenzRejectionStore;

bool Send(Session& session, KeyEvent key, commands::Command& command,
          std::optional<bool> private_input = std::nullopt) {
  command.Clear();
  auto* input = command.mutable_input();
  input->set_type(commands::Input::SEND_KEY);
  *input->mutable_key() = std::move(key);
  if (private_input.has_value()) {
    input->mutable_context()->set_is_private_input(*private_input);
  }
  return session.SendKey(&command);
}

KeyEvent Special(KeyEvent::SpecialKey special) {
  KeyEvent key;
  key.set_special_key(special);
  return key;
}

bool Action(Session& session, SessionCommand::CommandType op,
            commands::Command& command,
            std::optional<bool> private_input = std::nullopt,
            std::optional<uint64_t> undo_id = std::nullopt) {
  command.Clear();
  auto* input = command.mutable_input();
  input->set_type(commands::Input::SEND_COMMAND);
  input->mutable_command()->set_type(op);
  if (private_input.has_value()) {
    input->mutable_context()->set_is_private_input(*private_input);
  }
  if (undo_id.has_value()) input->mutable_command()->set_undo_id(*undo_id);
  return session.SendCommand(&command);
}

void Configure(Session& session, bool live) {
  config::Config config;
  config.set_session_keymap(config::Config::MACOS);
  config.set_use_live_conversion(live);
  config.set_use_auto_conversion(false);
  config.set_use_zenz_live_correction(false);
  config.set_history_learning_level(config::Config::DEFAULT_HISTORY);
  session.SetConfig(config);
  commands::Request request;
  session.SetRequest(request);
  auto table = std::make_shared<composer::Table>();
  ASSERT_TRUE(table->InitializeWithRequestAndConfig(request, config));
  session.SetTable(std::move(table));
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);
}

void ChooseSurface(Session& session, commands::Command& command,
                   std::string_view surface,
                   std::optional<bool> first_key_private = std::nullopt) {
  for (char letter : std::string_view("kyouha")) {
    KeyEvent key;
    key.set_key_code(letter);
    ASSERT_TRUE(Send(session, key, command, first_key_private));
    first_key_private.reset();
  }
  ASSERT_TRUE(Send(session, Special(KeyEvent::SPACE), command));
  for (int candidate = 0; candidate < 10; ++candidate) {
    std::string displayed;
    for (const auto& segment : command.output().preedit().segment()) {
      displayed += segment.value();
    }
    if (displayed == surface) return;
    ASSERT_TRUE(Send(session, Special(KeyEvent::SPACE), command));
  }
  FAIL() << "The candidate was not available: " << surface;
}

void ChooseHiragana(Session& session, commands::Command& command,
                    std::optional<bool> first_key_private = std::nullopt) {
  ChooseSurface(session, command, "きょうは", first_key_private);
}

class ExternalPersistenceTest : public ::testing::Test {
 protected:
  void SetUp() override {
    // Never use the machine's real profile. The singleton captures the same
    // temporary directory for every case, even with --gtest_repeat.
    static const TempDirectory profile = testing::MakeTempDirectoryOrDie();
    SystemUtil::SetUserProfileDirectory(profile.path());
    path_ = FileUtil::JoinPath(profile.path(), "zenz_rejections.tsv");
    static const bool isolated = [&] {
      const ZenzChange marker{"profile", profile.path(), "test-only"};
      ZenzRejectionStore(path_).Record({marker});
      return ZenzRejectionStore::Instance().Contains(marker);
    }();
    ASSERT_TRUE(isolated);
    auto& store = ZenzRejectionStore::Instance();
    store.Clear();
    auto engine = EngineFactory::Create();
    ASSERT_TRUE(engine.ok()) << engine.status();
    engine_ = std::move(*engine);
    engine_->GetModulesForTesting().GetUserHistoryStorage().Wait();
  }

  int Frequency() const {
    return Frequency(engine_->GetModulesForTesting().GetUserHistoryStorage());
  }

  // What the next start would read.
  static int SavedFrequency() {
    prediction::UserHistoryStorage saved;
    EXPECT_TRUE(saved.Wait());
    return Frequency(saved);
  }

  static int Frequency(const prediction::UserHistoryStorage& history) {
    const auto entry = history.Lookup("きょうは", "きょうは");
    return entry && !entry->removed() ? entry->suggestion_freq() : 0;
  }

  std::string path_;
  std::unique_ptr<Engine> engine_;
};

TEST_F(ExternalPersistenceTest, PrivateCommitKeepsBothStoresUnchangedOnDisk) {
  for (bool live : {false, true}) {
    for (bool withheld : {false, true}) {
      for (bool submit : {false, true}) {
        SCOPED_TRACE(::testing::Message()
                     << live << "/" << withheld << "/" << submit);
        auto& store = ZenzRejectionStore::Instance();
        store.Clear();
        const ZenzChange change =
            withheld ? ZenzChange{"きょうは", "今日は", "きょうは"}
                     : ZenzChange{"きょうは", "きょうは", "今日は"};
        if (withheld) store.Record({change});
        ASSERT_EQ(ZenzRejectionStore(path_).Contains(change), withheld);
        const int frequency = Frequency();
        {
          Session session(*engine_);
          ASSERT_NO_FATAL_FAILURE(Configure(session, live));
          commands::Command command;
          ASSERT_NO_FATAL_FAILURE(ChooseHiragana(session, command));
          SessionTestPeer::SetPendingZenzChoice(session, "きょうは",
                                                {change, 0, 15}, withheld);
          ASSERT_TRUE(
              submit ? Action(session, SessionCommand::SUBMIT, command, true)
                     : Send(session, Special(KeyEvent::ENTER), command, true));
          EXPECT_EQ(command.output().result().value(), "きょうは");
          EXPECT_TRUE(command.output().private_input());
        }
        ASSERT_TRUE(engine_->Sync());
        ASSERT_TRUE(engine_->Wait());
        EXPECT_EQ(Frequency(), frequency);
        EXPECT_EQ(SavedFrequency(), frequency);
        EXPECT_EQ(ZenzRejectionStore(path_).Contains(change), withheld);
      }
    }
  }
}

TEST_F(ExternalPersistenceTest, ClearFailsWhileTheRejectionsAreLeft) {
  ZenzRejectionStore::Instance().Record({{"きょうは", "きょうは", "今日は"}});
  EXPECT_TRUE(engine_->ClearUserHistory());
  // A folder in the place of the file cannot be removed as one.
  ASSERT_OK(FileUtil::UnlinkIfExists(path_));
  ASSERT_OK(FileUtil::CreateDirectory(path_));
  EXPECT_FALSE(engine_->ClearUserHistory());
  ASSERT_OK(FileUtil::RemoveDirectory(path_));
  EXPECT_TRUE(engine_->ClearUserHistory());
}

// The dictionary tool asks for a reload each time a word is saved (#491). What
// was learned or taken back since the last save must outlive it.
TEST_F(ExternalPersistenceTest, DictionaryReloadKeepsUnsavedLearning) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    Session session(*engine_);
    ASSERT_NO_FATAL_FAILURE(Configure(session, live));
    commands::Command command;
    const int before = Frequency();
    ASSERT_NO_FATAL_FAILURE(ChooseHiragana(session, command));
    ASSERT_TRUE(Send(session, Special(KeyEvent::ENTER), command));
    ASSERT_EQ(command.output().result().value(), "きょうは");
    ASSERT_EQ(Frequency(), before + 1);
    ASSERT_TRUE(engine_->ReloadAndWait());
    EXPECT_EQ(Frequency(), before + 1);

    // Saved, then taken back: the saved file still has it.
    ASSERT_NO_FATAL_FAILURE(ChooseHiragana(session, command));
    ASSERT_TRUE(Send(session, Special(KeyEvent::ENTER), command));
    ASSERT_TRUE(command.output().result().has_undo_id());
    const uint64_t undo_id = command.output().result().undo_id();
    const int learned = Frequency();
    ASSERT_TRUE(engine_->Sync());
    ASSERT_TRUE(engine_->Wait());
    ASSERT_TRUE(
        Action(session, SessionCommand::UNDO, command, std::nullopt, undo_id));
    ASSERT_EQ(Frequency(), learned - 1);
    ASSERT_TRUE(engine_->ReloadAndWait());
    EXPECT_EQ(Frequency(), learned - 1);

    // Learning goes on, and all of it is saved. The undo put the conversion
    // back in the first session, so type in another.
    Session next(*engine_);
    ASSERT_NO_FATAL_FAILURE(Configure(next, live));
    ASSERT_NO_FATAL_FAILURE(ChooseHiragana(next, command));
    ASSERT_TRUE(Send(next, Special(KeyEvent::ENTER), command));
    EXPECT_EQ(Frequency(), learned);
    ASSERT_TRUE(engine_->Sync());
    ASSERT_TRUE(engine_->Wait());
    EXPECT_EQ(SavedFrequency(), learned);
  }
}

TEST_F(ExternalPersistenceTest,
       PrivateUndoChangesTextWithoutRevertingPublicLearning) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    auto& store = ZenzRejectionStore::Instance();
    store.Clear();
    const ZenzChange change{"きょうは", "きょうは", "今日は"};
    Session session(*engine_);
    ASSERT_NO_FATAL_FAILURE(Configure(session, live));
    commands::Command command;
    ASSERT_NO_FATAL_FAILURE(ChooseHiragana(session, command));
    SessionTestPeer::SetPendingZenzChoice(session, "きょうは", {change, 0, 15},
                                          false);
    const int frequency = Frequency();
    ASSERT_TRUE(Send(session, Special(KeyEvent::ENTER), command));
    ASSERT_EQ(command.output().result().value(), "きょうは");
    ASSERT_TRUE(command.output().result().has_undo_id());
    const auto undo_id = command.output().result().undo_id();
    ASSERT_EQ(Frequency(), frequency + 1);
    ASSERT_TRUE(ZenzRejectionStore(path_).Contains(change));
    ASSERT_TRUE(
        Action(session, SessionCommand::PREPARE_UNDO, command, true, undo_id));
    ASSERT_TRUE(command.output().has_deletion_range());
    ASSERT_TRUE(ZenzRejectionStore(path_).Contains(change));
    ASSERT_TRUE(Action(session, SessionCommand::UNDO, command, true, undo_id));
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_TRUE(command.output().has_preedit());
    EXPECT_TRUE(command.output().private_input());
    EXPECT_EQ(Frequency(), frequency + 1);
    EXPECT_TRUE(ZenzRejectionStore(path_).Contains(change));
  }
}

TEST_F(ExternalPersistenceTest, SharedZenzDecisionsFollowBothEditorsUndo) {
  enum class Decision { kReject, kLift };
  struct Case {
    bool initially_rejected;
    Decision a;
    Decision b;
    bool after_a_only_undo;
    bool after_b_only_undo;
  };
  constexpr Case cases[] = {
      {false, Decision::kReject, Decision::kReject, true, true},
      {true, Decision::kLift, Decision::kLift, false, false},
      {false, Decision::kReject, Decision::kLift, false, true},
      {true, Decision::kLift, Decision::kReject, true, false},
  };
  const ZenzChange change{"きょうは", "きょうは", "今日は"};
  const ZenzChange unrelated{"きょう", "今日", "京"};
  for (bool live : {false, true}) {
    for (const Case& c : cases) {
      for (bool undo_a_first : {false, true}) {
        SCOPED_TRACE(::testing::Message()
                     << live << "/" << c.initially_rejected << "/"
                     << static_cast<int>(c.a) << "/" << static_cast<int>(c.b)
                     << "/" << undo_a_first);
        auto& store = ZenzRejectionStore::Instance();
        store.Clear();
        store.Record({unrelated});
        if (c.initially_rejected) {
          store.Record({change});
        }
        Session a(*engine_), b(*engine_);
        commands::Command command;
        ASSERT_NO_FATAL_FAILURE(Configure(a, live));
        ASSERT_NO_FATAL_FAILURE(Configure(b, live));
        // Both fields saw their candidates before either field committed.
        // In a lift case the dictionary's real 今日は is selected; otherwise
        // きょうは is selected. The correction decision is supplied as a
        // synthetic scorer outcome, not fetched from a model.
        for (auto [session, decision] :
             {std::pair{&a, c.a}, std::pair{&b, c.b}}) {
          const std::string& value =
              decision == Decision::kReject ? change.mozc : change.zenz;
          ASSERT_NO_FATAL_FAILURE(ChooseSurface(*session, command, value));
          SessionTestPeer::SetPendingZenzChoice(*session, value,
                                                {change, 0, value.size()},
                                                decision == Decision::kLift);
        }
        const auto check_store = [&](bool rejected) {
          EXPECT_EQ(store.Contains(change), rejected);
          ZenzRejectionStore reopened(path_);
          EXPECT_EQ(reopened.Contains(change), rejected);
          EXPECT_TRUE(reopened.Contains(unrelated));
        };
        ASSERT_TRUE(Send(a, Special(KeyEvent::ENTER), command));
        ASSERT_EQ(command.output().result().value(),
                  c.a == Decision::kReject ? change.mozc : change.zenz);
        ASSERT_TRUE(command.output().result().has_undo_id());
        const uint64_t a_id = command.output().result().undo_id();
        check_store(c.a == Decision::kReject);
        ASSERT_TRUE(Send(b, Special(KeyEvent::ENTER), command));
        ASSERT_EQ(command.output().result().value(),
                  c.b == Decision::kReject ? change.mozc : change.zenz);
        ASSERT_TRUE(command.output().result().has_undo_id());
        const uint64_t b_id = command.output().result().undo_id();
        check_store(c.b == Decision::kReject);

        Session& first = undo_a_first ? a : b;
        Session& second = undo_a_first ? b : a;
        const uint64_t first_id = undo_a_first ? a_id : b_id;
        const uint64_t second_id = undo_a_first ? b_id : a_id;
        ASSERT_TRUE(Action(first, SessionCommand::PREPARE_UNDO, command,
                           std::nullopt, first_id));
        ASSERT_TRUE(command.output().has_deletion_range());
        check_store(c.b == Decision::kReject);
        ASSERT_TRUE(Action(first, SessionCommand::UNDO, command, std::nullopt,
                           first_id));
        ASSERT_TRUE(command.output().has_deletion_range());
        const bool after_first =
            undo_a_first ? c.after_a_only_undo : c.after_b_only_undo;
        check_store(after_first);
        {
          Session retry(*engine_);
          ASSERT_NO_FATAL_FAILURE(Configure(retry, live));
          ASSERT_NO_FATAL_FAILURE(ChooseSurface(retry, command, change.mozc));
          EXPECT_EQ(SessionTestPeer::AcceptsZenzChange(retry, change),
                    !after_first);
          ASSERT_TRUE(Action(retry, SessionCommand::APPLY_ZENZ_LIVE_CORRECTION,
                             command));
          EXPECT_FALSE(command.output().has_result());
          check_store(after_first);
        }
        ASSERT_TRUE(Action(first, SessionCommand::UNDO, command, std::nullopt,
                           first_id));
        EXPECT_FALSE(command.output().has_deletion_range());
        check_store(after_first);
        ASSERT_TRUE(Action(second, SessionCommand::UNDO, command, std::nullopt,
                           second_id));
        ASSERT_TRUE(command.output().has_deletion_range());
        check_store(c.initially_rejected);
        Session retry(*engine_);
        ASSERT_NO_FATAL_FAILURE(Configure(retry, live));
        ASSERT_NO_FATAL_FAILURE(ChooseSurface(retry, command, change.mozc));
        EXPECT_EQ(SessionTestPeer::AcceptsZenzChange(retry, change),
                  !c.initially_rejected);
      }
    }
  }
}

TEST_F(ExternalPersistenceTest, PrivateReaffirmationDoesNotOutlivePublicUndo) {
  const ZenzChange change{"きょうは", "きょうは", "今日は"};
  auto& store = ZenzRejectionStore::Instance();
  for (bool live : {false, true}) {
    for (bool lifted : {false, true}) {
      SCOPED_TRACE(live);
      SCOPED_TRACE(lifted);
      store.Clear();
      if (lifted) {
        store.Record({change});
      }
      Session a(*engine_), b(*engine_);
      commands::Command command;
      ASSERT_NO_FATAL_FAILURE(Configure(a, live));
      ASSERT_NO_FATAL_FAILURE(Configure(b, live));
      const std::string& value = lifted ? change.zenz : change.mozc;
      for (Session* session : {&a, &b}) {
        ASSERT_NO_FATAL_FAILURE(ChooseSurface(*session, command, value));
        SessionTestPeer::SetPendingZenzChoice(
            *session, value, {change, 0, change.reading.size()}, lifted);
      }
      ASSERT_TRUE(Send(a, Special(KeyEvent::ENTER), command));
      ASSERT_EQ(command.output().result().value(), value);
      ASSERT_TRUE(command.output().result().has_undo_id());
      const uint64_t a_id = command.output().result().undo_id();
      ASSERT_EQ(ZenzRejectionStore(path_).Contains(change), !lifted);
      ASSERT_TRUE(Send(b, Special(KeyEvent::ENTER), command, true));
      ASSERT_EQ(command.output().result().value(), value);
      EXPECT_TRUE(command.output().private_input());
      EXPECT_EQ(ZenzRejectionStore(path_).Contains(change), !lifted);
      ASSERT_TRUE(Action(a, SessionCommand::UNDO, command, std::nullopt, a_id));
      EXPECT_TRUE(command.output().has_deletion_range());
      EXPECT_EQ(store.Contains(change), lifted);
      EXPECT_EQ(ZenzRejectionStore(path_).Contains(change), lifted);
    }
  }
}

TEST_F(ExternalPersistenceTest,
       MissingAndStaleDeclarationsDoNotReopenLearning) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    Session session(*engine_);
    ASSERT_NO_FATAL_FAILURE(Configure(session, live));
    const int frequency = Frequency();
    commands::Command command;
    ASSERT_NO_FATAL_FAILURE(ChooseHiragana(session, command, true));
    ASSERT_TRUE(Action(session, SessionCommand::APPLY_ZENZ_LIVE_CORRECTION,
                       command, false));
    ASSERT_TRUE(Send(session, Special(KeyEvent::ENTER), command));
    EXPECT_TRUE(command.output().private_input());
    EXPECT_EQ(Frequency(), frequency);

    // The reset ends the old edit but the host has not declared a public field.
    ASSERT_TRUE(Action(session, SessionCommand::RESET_CONTEXT, command));
    ASSERT_NO_FATAL_FAILURE(ChooseHiragana(session, command));
    ASSERT_TRUE(Send(session, Special(KeyEvent::ENTER), command));
    EXPECT_TRUE(command.output().private_input());
    EXPECT_EQ(Frequency(), frequency);

    ASSERT_NO_FATAL_FAILURE(ChooseHiragana(session, command, false));
    ASSERT_TRUE(Send(session, Special(KeyEvent::ENTER), command));
    EXPECT_FALSE(command.output().private_input());
    EXPECT_EQ(Frequency(), frequency + 1);
  }
}

TEST_F(ExternalPersistenceTest,
       ANewPublicWordDoesNotLinkToAPrecedingPrivateWord) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    Session session(*engine_);
    ASSERT_NO_FATAL_FAILURE(Configure(session, live));
    auto& history = engine_->GetModulesForTesting().GetUserHistoryStorage();
    commands::Command command;
    ASSERT_NO_FATAL_FAILURE(ChooseHiragana(session, command));
    ASSERT_TRUE(Send(session, Special(KeyEvent::ENTER), command));
    const auto earlier = history.Lookup("きょうは", "きょうは");
    ASSERT_TRUE(earlier);
    const int frequency = earlier->suggestion_freq();
    const int links = earlier->next_entry_fps_size();

    ASSERT_NO_FATAL_FAILURE(ChooseHiragana(session, command, true));
    ASSERT_TRUE(Send(session, Special(KeyEvent::ENTER), command, false));
    EXPECT_TRUE(command.output().private_input());
    EXPECT_EQ(Frequency(), frequency);

    // The host now allows new learning, but reports the previously private
    // word as left context. Even though it already exists in the store, the
    // next commit must not attach a new persistent link from it.
    command.Clear();
    command.mutable_input()->set_type(commands::Input::SEND_KEY);
    command.mutable_input()->mutable_key()->set_key_code('k');
    command.mutable_input()->mutable_context()->set_preceding_text("きょうは");
    ASSERT_TRUE(session.SendKey(&command));
    for (char letter : std::string_view("aigi")) {
      KeyEvent key;
      key.set_key_code(letter);
      ASSERT_TRUE(Send(session, key, command));
    }
    ASSERT_TRUE(Send(session, Special(KeyEvent::SPACE), command));
    ASSERT_TRUE(Send(session, Special(KeyEvent::ENTER), command));
    ASSERT_TRUE(command.output().has_result());
    const auto& learned = command.output().result();
    const auto new_word = history.Lookup(learned.key(), learned.value());
    ASSERT_TRUE(new_word);
    EXPECT_GT(new_word->suggestion_freq(), 0);
    const auto after = history.Lookup("きょうは", "きょうは");
    ASSERT_TRUE(after);
    EXPECT_EQ(after->next_entry_fps_size(), links);
    EXPECT_EQ(Frequency(), frequency);
  }
}

}  // namespace
}  // namespace mozc::session
