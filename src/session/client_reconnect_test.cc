// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include <cstdint>
#include <memory>
#include <string>
#include <utility>

#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "base/version.h"
#include "client/client.h"
#include "client/client_interface.h"
#include "composer/key_parser.h"
#include "config/config_handler.h"
#include "engine/engine.h"
#include "engine/engine_factory.h"
#include "engine/modules.h"
#include "ipc/ipc.h"
#include "prediction/user_history_storage.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "session/session_handler.h"
#include "session/session_handler_test_util.h"
#include "testing/gunit.h"

namespace mozc {
namespace {

using commands::Input;
using commands::Output;
using commands::SessionCommand;

// Never launch, contact or stop an installed converter.
class LocalLauncher final : public client::ServerLauncherInterface {
 public:
  bool StartServer(client::ClientInterface*) override { return true; }
  bool ForceTerminateServer(absl::string_view) override { return false; }
  bool WaitServer(uint32_t) override { return false; }
  void OnFatal(ServerErrorType) override { ADD_FAILURE() << "IPC failure"; }
  std::string server_program() const override { return {}; }
  void set_suppress_error_dialog(bool) override {}
};

// Only the transport is replaced. Expiring the real session leaves the
// client unaware until its next call returns SESSION_FAILURE with ID zero.
class LocalServer final : public IPCClientFactoryInterface {
 public:
  explicit LocalServer(std::unique_ptr<Engine> engine)
      : modules(engine->GetModulesForTesting()),
        history(modules.GetUserHistoryStorage()),
        handler(std::move(engine)) {
    history.Wait();
  }

  std::unique_ptr<IPCClientInterface> NewClient(absl::string_view,
                                                absl::string_view) override {
    return std::make_unique<Connection>(*this);
  }

  std::unique_ptr<IPCClientInterface> NewClient(absl::string_view name) override {
    return NewClient(name, "");
  }

  const engine::Modules& modules;
  const prediction::UserHistoryStorage& history;
  SessionHandler handler;
  int commits = 0;
  std::string letters;
  char expire_on = '\0';
  commands::Context last_key_context;

 private:
  class Connection final : public IPCClientInterface {
   public:
    explicit Connection(LocalServer& server) : server_(server) {}
    bool Connected() const override { return true; }
    uint32_t GetServerProtocolVersion() const override {
      return IPC_PROTOCOL_VERSION;
    }
    absl::string_view GetServerProductVersion() const override {
      return version_;
    }
    uint32_t GetServerProcessId() const override { return 0; }
    IPCErrorType GetLastIPCError() const override { return IPC_NO_ERROR; }

    bool Call(absl::string_view request, std::string* response,
              absl::Duration) override {
      commands::Command command;
      if (!command.mutable_input()->ParseFromString(request)) return false;
      const auto& input = command.input();
      if (input.type() == Input::SEND_KEY)
        server_.last_key_context = input.context();
      if (input.type() == Input::SEND_KEY && input.key().has_key_code()) {
        const auto letter = static_cast<char>(input.key().key_code());
        server_.letters += letter;
        if (letter == server_.expire_on) {
          session::testing::DeleteSession(&server_.handler, input.id());
        }
      }
      if (!server_.handler.EvalCommand(&command)) return false;
      if (command.output().has_result()) ++server_.commits;
      return command.output().SerializeToString(response);
    }

   private:
    LocalServer& server_;
    const std::string version_ = Version::GetMozcVersion();
  };
};

struct Scenario {
  bool live;
  bool reconnect;
};

class ClientReconnectTest : public session::testing::SessionHandlerTestBase,
                            public ::testing::WithParamInterface<Scenario> {
 protected:
  bool live() const { return GetParam().live; }

  void SetUp() override {
    SessionHandlerTestBase::SetUp();
    config::Config config = config::ConfigHandler::GetCopiedConfig();
    config.set_session_keymap(config::Config::MACOS);
    config.set_use_live_conversion(live());
    config.set_use_zenz_live_correction(false);
    config.set_use_auto_conversion(false);
    config::ConfigHandler::SetConfig(config);

    server_ = std::make_unique<LocalServer>(EngineFactory::Create().value());
    client_ = std::make_unique<client::Client>();
    client_->SetIPCClientFactory(server_.get());
    client_->SetServerLauncher(std::make_unique<LocalLauncher>());
    commands::Capability capability;
    capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
    client_->set_client_capability(capability);
    Key("ON");
  }

  void TearDown() override {
    client_.reset();
    server_.reset();
    SessionHandlerTestBase::TearDown();
  }

  void Key(absl::string_view name,
           commands::CompositionMode mode = commands::HIRAGANA) {
    SCOPED_TRACE(name);
    commands::KeyEvent event;
    ASSERT_TRUE(KeyParser::ParseKey(name, &event));
    event.set_mode(mode);
    ASSERT_TRUE(client_->SendKey(event, &out_));
    ASSERT_EQ(out_.error_code(), Output::SESSION_SUCCESS);
    if (out_.has_result()) {
      committed_ += out_.result().value();
      ++visible_commits_;
    }
    // Even a replayed commit hidden from the application can learn twice.
    EXPECT_EQ(server_->commits, visible_commits_);
  }

  void ReconnectOn(absl::string_view key,
                   commands::CompositionMode mode = commands::HIRAGANA) {
    if (!GetParam().reconnect) return Key(key, mode);
    const uint64_t old = out_.id();
    ASSERT_NE(old, 0);
    ASSERT_TRUE(session::testing::DeleteSession(&server_->handler, old));
    Key(key, mode);
    EXPECT_NE(out_.id(), 0);
    EXPECT_NE(out_.id(), old);
  }

  std::string Marked() const {
    std::string text;
    for (const auto& segment : out_.preedit().segment()) text += segment.value();
    return text;
  }

  std::string Reading() const {
    std::string text;
    for (const auto& segment : out_.preedit().segment()) text += segment.key();
    return text;
  }

  int Frequency(absl::string_view key, absl::string_view value) const {
    const auto entry = server_->history.Lookup(key, value);
    return entry && !entry->removed() ? entry->suggestion_freq() : 0;
  }

  void ChooseHiragana() {
    for (const char* key : {"k", "y", "o", "u", "h", "a", "Space", "Space"}) {
      Key(key);
    }
    ASSERT_EQ(Marked(), "きょうは");
    ASSERT_TRUE(committed_.empty());
  }

  void UndoCommit() {
    ASSERT_TRUE(out_.result().has_undo_id());
    SessionCommand command;
    command.set_undo_id(out_.result().undo_id());
    for (const auto type : {SessionCommand::PREPARE_UNDO, SessionCommand::UNDO}) {
      command.set_type(type);
      ASSERT_TRUE(client_->SendCommand(command, &out_));
      ASSERT_TRUE(out_.has_deletion_range());
      ASSERT_EQ(Marked(), committed_);
    }
    committed_.clear();
  }

  // If the environment changed, declining to restore is safe. Replaying a
  // commit or another persistent edit, even if then discarded, is not.
  void MoveAfterChange() {
    const uint64_t old = out_.id();
    if (GetParam().reconnect) {
      ASSERT_TRUE(session::testing::DeleteSession(&server_->handler, old));
    }
    commands::KeyEvent key;
    key.set_mode(commands::HIRAGANA);
    key.set_special_key(commands::KeyEvent::LEFT);
    if (client_->SendKey(key, &out_)) {
      EXPECT_EQ(out_.error_code(), Output::SESSION_SUCCESS);
      EXPECT_EQ(out_.id() != old, GetParam().reconnect);
    } else {
      EXPECT_TRUE(GetParam().reconnect);
      EXPECT_EQ(out_.error_code(), Output::RESTORE_FAILED);
    }
    EXPECT_FALSE(out_.has_result());
    EXPECT_EQ(server_->commits, visible_commits_);
  }

  std::unique_ptr<LocalServer> server_;
  std::unique_ptr<client::Client> client_;
  Output out_;
  std::string committed_;
  int visible_commits_ = 0;
};

TEST_P(ClientReconnectTest, TypingAfterChoiceKeepsOnlyTheEditableText) {
  ChooseHiragana();
  Key("i");
  ASSERT_EQ(committed_, live() ? "" : "きょうは");
  ASSERT_EQ(Marked(), live() ? "きょうはい" : "い");
  const int frequency = Frequency("きょうは", "きょうは");

  ReconnectOn("i");
  EXPECT_FALSE(out_.has_result());
  EXPECT_EQ(Reading(), live() ? "きょうはいい" : "いい");
  EXPECT_EQ(committed_ + Marked(), "きょうはいい");
  EXPECT_EQ(Frequency("きょうは", "きょうは"), frequency);

  ReconnectOn("Enter");
  EXPECT_FALSE(out_.has_preedit());
  EXPECT_EQ(committed_, "きょうはいい");
  EXPECT_EQ(Frequency("きょうは", "きょうは"), 1);
}

TEST_P(ClientReconnectTest, PrefixCommitIsNeverReplayedToReconstructItsRemainingMark) {
  for (char letter : std::string("konohashi")) Key(std::string(1, letter));
  Key("Space");
  if (out_.preedit().segment_size() == 1) Key("Shift Left");
  ASSERT_GT(out_.preedit().segment_size(), 1);
  const std::string prefix = out_.preedit().segment(0).value();
  const std::string prefix_reading = out_.preedit().segment(0).key();
  Key("VirtualEnter");
  ASSERT_EQ(committed_, prefix);
  ASSERT_FALSE(Marked().empty());
  ASSERT_FALSE(out_.replay_key_after_commit());
  const int frequency = Frequency(prefix_reading, prefix);

  if (GetParam().reconnect) {
    ASSERT_TRUE(session::testing::DeleteSession(&server_->handler, out_.id()));
    commands::KeyEvent next;
    ASSERT_TRUE(KeyParser::ParseKey("i", &next));
    next.set_mode(commands::HIRAGANA);
    ASSERT_FALSE(client_->SendKey(next, &out_));
    EXPECT_EQ(out_.error_code(), Output::RESTORE_FAILED);
    EXPECT_FALSE(out_.has_result() || out_.has_preedit());
    EXPECT_EQ(server_->commits, 1);
    // On restore failure the Mac can finish its verified remaining mark
    // locally. The successful next server input then starts from nothing.
    Key("i");
    EXPECT_EQ(Marked(), "い");
    EXPECT_EQ(Frequency(prefix_reading, prefix), frequency);
  } else {
    Key("i");
    ASSERT_FALSE(Marked().empty());
    EXPECT_TRUE(committed_.starts_with(prefix));
    // The live-off key can finish the already submitted conversion and
    // complete its normal learning; reconstruction itself never can.
    EXPECT_EQ(Frequency(prefix_reading, prefix), frequency + (out_.has_result() ? 1 : 0));
  }
}

TEST_P(ClientReconnectTest, ChangingFieldsDiscardsThePreviousEditBeforeReplay) {
  ChooseHiragana();
  if (GetParam().reconnect) {
    ASSERT_TRUE(session::testing::DeleteSession(&server_->handler, out_.id()));
  }
  // Switching fields is the end of this edit, even if the first command
  // that discovers a lost connection is the reset itself.
  server_->letters.clear();
  SessionCommand reset;
  reset.set_type(SessionCommand::RESET_CONTEXT);
  ASSERT_TRUE(client_->SendCommand(reset, &out_));
  EXPECT_TRUE(server_->letters.empty());
  EXPECT_FALSE(out_.has_preedit());
  EXPECT_FALSE(out_.has_result());

  ReconnectOn("i");
  EXPECT_EQ(Reading(), "い");
  EXPECT_EQ(server_->commits, 0);
  Key("Enter");
  EXPECT_EQ(committed_, "い");
  EXPECT_EQ(Frequency("きょうは", "きょうは"), 0);
}

TEST(ModeAfterCompositionTest, DirectAndLegacyOutputsKeepTheirMode) {
  Output output;
  output.set_mode(commands::FULL_KATAKANA);
  EXPECT_EQ(client::ModeAfterComposition(output), commands::FULL_KATAKANA);
  output.set_mode(commands::DIRECT);
  output.mutable_status()->set_comeback_mode(commands::HIRAGANA);
  EXPECT_EQ(client::ModeAfterComposition(output), commands::DIRECT);
}

TEST_P(ClientReconnectTest, ChangingFieldsEndsTemporaryAscii) {
  for (const auto mode : {commands::HIRAGANA, commands::FULL_KATAKANA}) {
    SCOPED_TRACE(mode);
    SessionCommand change;
    change.set_type(SessionCommand::SWITCH_COMPOSITION_MODE);
    change.set_composition_mode(mode);
    ASSERT_TRUE(client_->SendCommand(change, &out_));
    Key("A", mode);
    ASSERT_EQ(Marked(), "A");
    ASSERT_EQ(out_.mode(), commands::HALF_ASCII);
    const auto next = client::ModeAfterComposition(out_);
    EXPECT_EQ(next, mode);
    if (GetParam().reconnect) {
      ASSERT_TRUE(session::testing::DeleteSession(&server_->handler, out_.id()));
    }
    SessionCommand reset;
    reset.set_type(SessionCommand::RESET_CONTEXT);
    ASSERT_TRUE(client_->SendCommand(reset, &out_));
    EXPECT_EQ(out_.mode(), mode);
    Key("i", next);
    const char* expected = mode == commands::HIRAGANA ? "い" : "イ";
    EXPECT_EQ(Marked(), expected);
    EXPECT_EQ(out_.status().comeback_mode(), mode);
    Key("Enter", out_.mode());
    EXPECT_EQ(committed_, expected);
    committed_.clear();
  }
}

TEST_P(ClientReconnectTest, ReconnectingWithinAnEditKeepsTemporaryAscii) {
  Key("A");
  ASSERT_EQ(out_.mode(), commands::HALF_ASCII);
  ReconnectOn("i", out_.mode());
  EXPECT_EQ(Marked(), "Ai");
  EXPECT_EQ(out_.mode(), commands::HALF_ASCII);
  EXPECT_EQ(out_.status().comeback_mode(), commands::HIRAGANA);
  Key("Enter", out_.mode());
  EXPECT_EQ(committed_, "Ai");
  Key("i", out_.mode());
  EXPECT_EQ(Marked(), "い");
}

TEST_P(ClientReconnectTest, ReplayingShiftAfterACommitPreservesTheReturnMode) {
  ChooseHiragana();
  Key("A", out_.mode());
  ASSERT_EQ(committed_, "きょうは");
  ASSERT_EQ(Marked(), "A");
  ASSERT_EQ(out_.mode(), commands::HALF_ASCII);
  const int frequency = Frequency("きょうは", "きょうは");
  ReconnectOn("i", out_.mode());
  EXPECT_EQ(Marked(), "Ai");
  EXPECT_EQ(out_.status().comeback_mode(), commands::HIRAGANA);
  Key("Enter", out_.mode());
  EXPECT_EQ(committed_, "きょうはAi");
  EXPECT_EQ(out_.mode(), commands::HIRAGANA);
  EXPECT_EQ(Frequency("きょうは", "きょうは"), frequency);
}

TEST_P(ClientReconnectTest, ANewFieldsCapabilitiesApplyBeforeItsFirstKey) {
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  for (const bool dictionary_tool : {true, false}) {
    SessionCommand reset;
    reset.set_type(SessionCommand::RESET_CONTEXT);
    ASSERT_TRUE(client_->SendCommand(reset, &out_));
    capability.set_suppress_live_conversion(dictionary_tool);
    client_->set_client_capability(capability);
    Key("k");
    const auto id = out_.id();
    client_->set_client_capability(capability);
    Key("y");
    EXPECT_EQ(out_.id(), id);
    for (const char* key : {"o", "u", "h", "a"}) Key(key);
    EXPECT_EQ(Marked(), (live() && !dictionary_tool) ? "今日は" : "きょうは");
    ReconnectOn("Enter");
    EXPECT_EQ(committed_, (live() && !dictionary_tool) ? "今日は" : "きょうは");
    committed_.clear();
  }
}

TEST_P(ClientReconnectTest, SelectionWaitsForSpaceAcrossReconnect) {
  SessionCommand start;
  start.set_type(SessionCommand::CONVERT_REVERSE);
  start.set_defer_reconversion(true);
  start.set_text("nihon");
  ASSERT_TRUE(client_->SendCommand(start, &out_));
  ASSERT_EQ(Marked(), "nihon");
  EXPECT_FALSE(out_.has_candidate_window());
  ReconnectOn("Space");
  EXPECT_EQ(Marked(), "日本");
  EXPECT_FALSE(out_.live_conversion());
  EXPECT_TRUE(out_.candidate_window().has_focused_index());
  ReconnectOn("Enter");
  EXPECT_EQ(committed_, "日本");
  EXPECT_EQ(visible_commits_, 1);
}

TEST_P(ClientReconnectTest, UndoRestoresTheChoiceWithoutReplayingTheCommit) {
  ChooseHiragana();
  Key("Enter");
  ASSERT_EQ(committed_, "きょうは");
  ASSERT_EQ(Frequency("きょうは", "きょうは"), 1);
  UndoCommit();
  ASSERT_EQ(out_.deletion_range().length(), 4);
  ASSERT_EQ(Frequency("きょうは", "きょうは"), 0);

  ReconnectOn("i");
  EXPECT_EQ(Reading(), live() ? "きょうはい" : "い");
  EXPECT_EQ(committed_ + Marked(), "きょうはい");
  Key("i");
  Key("Enter");
  EXPECT_EQ(committed_, "きょうはいい");
  EXPECT_FALSE(out_.has_preedit());
  EXPECT_EQ(Frequency("きょうは", "きょうは"), 1);
}

TEST_P(ClientReconnectTest, SpaceAfterUndoContinuesTheRestoredConversion) {
  for (const auto key : {"k", "y", "o", "u", "h", "a"}) Key(key);
  if (!live()) Key("Space");
  ASSERT_EQ(Marked(), "今日は");
  ASSERT_EQ(out_.live_conversion(), live());
  Key("Enter");
  ASSERT_EQ(committed_, "今日は");
  UndoCommit();
  ASSERT_FALSE(out_.live_conversion());
  // Undo restored a conversion. Replaying the same letters can produce an
  // automatic conversion with identical text but a different next Space.
  ReconnectOn("Space");
  EXPECT_EQ(Marked(), "きょうは");
  Key("Enter");
  EXPECT_EQ(committed_, "きょうは");
  EXPECT_EQ(Frequency("きょうは", "きょうは"), 1);
}

TEST_P(ClientReconnectTest, ChangedLiveSettingCannotCommitDuringReplay) {
  ChooseHiragana();
  Key("i");
  ASSERT_EQ(Marked(), live() ? "きょうはい" : "い");
  const int frequency = Frequency("きょうは", "きょうは");
  // Turning live conversion off makes the original 'i' commit the prefix
  // if it runs again under the new bindings.
  auto updated = config::ConfigHandler::GetCopiedConfig();
  updated.set_use_live_conversion(!live());
  ASSERT_TRUE(client_->SetConfig(updated));
  MoveAfterChange();
  EXPECT_EQ(Frequency("きょうは", "きょうは"), frequency);
}

TEST_P(ClientReconnectTest, RemappedKeyOnlyCommitsWhenPressedAgain) {
  Key("a");
  Key("F7");
  ASSERT_EQ(Marked(), "ア");
  auto updated = config::ConfigHandler::GetCopiedConfig();
  updated.set_session_keymap(config::Config::CUSTOM);
  updated.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "DirectInput\tON\tIMEOn\n"
      "Precomposition\tON\tIMEOn\n"
      "Composition\tLeft\tMoveCursorLeft\n"
      "Conversion\tLeft\tSegmentFocusLeft\n"
      "Composition\tF7\tCommit\n"
      "Conversion\tF7\tCommit\n");
  ASSERT_TRUE(client_->SetConfig(updated));
  MoveAfterChange();
  if (GetParam().reconnect) {
    ASSERT_EQ(out_.error_code(), Output::RESTORE_FAILED);
    Key("a");
  }
  // Check that the new binding is actually in effect for fresh input.
  Key("F7");
  EXPECT_EQ(committed_, GetParam().reconnect ? "あ" : "ア");
}

TEST_P(ClientReconnectTest, ReplayCannotHideTheNextCandidate) {
  auto& dictionary = server_->modules.GetUserDictionary();
  dictionary.WaitForReloader();
  for (const auto key : {"k", "a", "n", "j", "i", "Space"}) Key(key);
  const std::string removed = Marked();
  ASSERT_EQ(removed, "感じ");
  const auto before = out_.all_candidate_words();
  ASSERT_GT(before.candidates_size(), 1);
  Key("Ctrl Delete");
  ASSERT_TRUE(dictionary.IsSuppressedEntry("かんじ", removed));
  ASSERT_EQ(Marked(), "かんじ");
  // The original row is gone. Repeating Ctrl+Delete would now hide the
  // candidate that took its place in the real temporary dictionary.
  MoveAfterChange();
  for (const auto& candidate : before.candidates()) {
    EXPECT_EQ(dictionary.IsSuppressedEntry("かんじ", candidate.value()),
              candidate.value() == removed) << candidate.value();
  }
}

TEST_P(ClientReconnectTest, PendingRomanJoinsTheNextVowel) {
  ChooseHiragana();
  Key("k");
  ReconnectOn("a");
  EXPECT_EQ(Reading(), live() ? "きょうはか" : "か");
  const std::string shown = live() ? "きょうは可" : "きょうはか";
  EXPECT_EQ(committed_ + Marked(), shown);
  Key("Enter");
  EXPECT_EQ(committed_, shown);
}

TEST_P(ClientReconnectTest, PlaybackCannotCommitWhenAKeyChangesMeaning) {
  ChooseHiragana();
  // A lost candidate shortcut can turn into ordinary typing with an
  // implicit commit. Exercise the commit boundary with unchanged settings.
  commands::Command command;
  auto* input = command.mutable_input();
  input->set_type(Input::SEND_KEY);
  input->set_id(out_.id());
  if (GetParam().reconnect) {
    ASSERT_TRUE(out_.has_replay_settings());
    input->set_expected_replay_settings(out_.replay_settings());
  }
  ASSERT_TRUE(KeyParser::ParseKey(live() ? "Enter" : "i", input->mutable_key()));
  input->mutable_key()->set_mode(commands::HIRAGANA);
  ASSERT_TRUE(server_->handler.EvalCommand(&command));
  EXPECT_EQ(command.output().has_result(), !GetParam().reconnect);
  EXPECT_EQ(Frequency("きょうは", "きょうは"), GetParam().reconnect ? 0 : 1);
  if (GetParam().reconnect) {
    EXPECT_NE(command.output().error_code(), Output::SESSION_SUCCESS);
  }
}

TEST_P(ClientReconnectTest, LostSessionDuringPlaybackStopsBeforeRetry) {
  Key("a");
  ASSERT_EQ(Marked(), "あ");
  if (GetParam().reconnect) {
    ASSERT_TRUE(session::testing::DeleteSession(&server_->handler, out_.id()));
    server_->expire_on = 'a';  // Lose the new session during playback too.
  }
  commands::KeyEvent key;
  key.set_mode(commands::HIRAGANA);
  key.set_key_code('i');
  const bool sent = client_->SendKey(key, &out_);
  if (!GetParam().reconnect) {
    ASSERT_TRUE(sent);
    EXPECT_EQ(Reading(), "あい");
    EXPECT_EQ(server_->letters, "ai");
    return;
  }
  EXPECT_FALSE(sent);
  EXPECT_EQ(out_.error_code(), Output::RESTORE_FAILED);
  EXPECT_FALSE(out_.has_preedit());
  EXPECT_FALSE(out_.has_result());
  EXPECT_EQ(server_->letters, "aia");  // No second 'i' on an empty session.
  Key("u");
  EXPECT_EQ(Reading(), "う");
}

TEST_P(ClientReconnectTest, ReplayWithoutTheEditsPrivatePolicyCannotCommit) {
  ChooseHiragana();
  SessionCommand stale_action;
  stale_action.set_type(SessionCommand::PIN_CANDIDATE);
  for (bool private_input : {true, false}) {
    commands::Context context;
    context.set_is_private_input(private_input);
    ASSERT_TRUE(client_->SendCommandWithContext(stale_action, context, &out_));
    ASSERT_FALSE(out_.consumed());  // Not kept among the replay inputs.
    EXPECT_TRUE(out_.private_input());
  }
  // The next new edit may learn, but the presently marked text may not.
  if (!GetParam().reconnect) {
    Key("Enter");
    ASSERT_EQ(committed_, "きょうは");
    EXPECT_TRUE(out_.private_input());
  } else {
    ASSERT_TRUE(session::testing::DeleteSession(&server_->handler, out_.id()));
    commands::KeyEvent enter;
    ASSERT_TRUE(KeyParser::ParseKey("Enter", &enter));
    EXPECT_FALSE(client_->SendKey(enter, &out_));
    EXPECT_EQ(out_.error_code(), Output::RESTORE_FAILED);
    EXPECT_FALSE(out_.has_result());
    EXPECT_EQ(server_->commits, 0);
  }
  EXPECT_EQ(Frequency("きょうは", "きょうは"), 0);
}

TEST_P(ClientReconnectTest,
       SameOwnerResetKeepsPrivatePolicyUntilTheOwnerChanges) {
  SessionCommand reset;
  reset.set_type(SessionCommand::RESET_CONTEXT);
  commands::Context no_learning;
  no_learning.set_is_private_input(true);
  ASSERT_TRUE(client_->SendCommandWithContext(reset, no_learning, &out_));
  ASSERT_TRUE(client_->SendCommand(reset, &out_));
  if (GetParam().reconnect) {
    ASSERT_TRUE(session::testing::DeleteSession(&server_->handler, out_.id()));
  }
  ChooseHiragana();
  Key("Enter");
  EXPECT_EQ(committed_, "きょうは");
  EXPECT_TRUE(out_.private_input());
  EXPECT_EQ(Frequency("きょうは", "きょうは"), 0);

  client_->NotifyInputOwnerChanged();
  ASSERT_TRUE(client_->SendCommand(reset, &out_));
  committed_.clear();
  ChooseHiragana();
  Key("Enter");
  EXPECT_EQ(committed_, "きょうは");
  EXPECT_FALSE(out_.private_input());
  EXPECT_EQ(Frequency("きょうは", "きょうは"), 1);
}

TEST_P(ClientReconnectTest, ReplayingACompletePrivateEditKeepsItsPolicy) {
  commands::KeyEvent first_key;
  ASSERT_TRUE(KeyParser::ParseKey("k", &first_key));
  first_key.set_mode(commands::HIRAGANA);
  commands::Context no_learning;
  no_learning.set_is_private_input(true);
  ASSERT_TRUE(client_->SendKeyWithContext(first_key, no_learning, &out_));
  for (const char* key : {"y", "o", "u", "h", "a", "Space", "Space"}) {
    Key(key);
  }
  ASSERT_EQ(Marked(), "きょうは");
  ASSERT_TRUE(out_.private_input());
  ReconnectOn("Enter");
  EXPECT_EQ(committed_, "きょうは");
  EXPECT_TRUE(out_.private_input());
  EXPECT_EQ(Frequency("きょうは", "きょうは"), 0);

  // Losing the Session after committing drops its knowledge that the last
  // result was private. The new input is public, but must not use the
  // previous protected word as part of future learning.
  if (GetParam().reconnect) {
    ASSERT_TRUE(session::testing::DeleteSession(&server_->handler, out_.id()));
  }
  commands::Context public_context;
  public_context.set_is_private_input(false);
  public_context.set_preceding_text("きょうは");
  public_context.set_zenz_preceding_text("きょうは");
  public_context.set_following_text("です");
  ASSERT_TRUE(client_->SendKeyWithContext(first_key, public_context, &out_));
  EXPECT_FALSE(out_.private_input());
  EXPECT_EQ(Reading(), "k");
  EXPECT_TRUE(server_->last_key_context.has_preceding_text());
  EXPECT_TRUE(server_->last_key_context.preceding_text().empty());
  EXPECT_FALSE(server_->last_key_context.has_zenz_preceding_text());
  EXPECT_FALSE(server_->last_key_context.has_following_text());
}

// Each control and interruption starts with its own empty learning profile.
INSTANTIATE_TEST_SUITE_P(
    LiveConversion, ClientReconnectTest,
    ::testing::Values(Scenario{false, false}, Scenario{false, true},
                      Scenario{true, false}, Scenario{true, true}),
    [](const auto& test) {
      return std::string(test.param.live ? "LiveOn" : "LiveOff") +
             (test.param.reconnect ? "Reconnect" : "Connected");
    });

}  // namespace
}  // namespace mozc
