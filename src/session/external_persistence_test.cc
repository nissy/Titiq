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

void ChooseHiragana(Session& session, commands::Command& command,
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
    if (displayed == "きょうは") return;
    ASSERT_TRUE(Send(session, Special(KeyEvent::SPACE), command));
  }
  FAIL() << "The hiragana candidate was not available";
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
      return ZenzRejectionStore(path_).Add({marker}).size() == 1 &&
             ZenzRejectionStore::Instance().Contains(marker);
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
    const auto entry =
        engine_->GetModulesForTesting().GetUserHistoryStorage().Lookup(
            "きょうは", "きょうは");
    return entry && !entry->removed() ? entry->suggestion_freq() : 0;
  }

  std::string path_;
  std::unique_ptr<Engine> engine_;
};

TEST_F(ExternalPersistenceTest, PrivateCommitKeepsBothStoresUnchangedOnReload) {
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
        if (withheld) ASSERT_EQ(store.Add({change}).size(), 1);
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
        ASSERT_TRUE(engine_->ReloadAndWait());
        EXPECT_EQ(Frequency(), frequency);
        EXPECT_EQ(ZenzRejectionStore(path_).Contains(change), withheld);
      }
    }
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
