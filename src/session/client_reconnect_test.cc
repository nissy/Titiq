// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/strings/match.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "base/version.h"
#include "client/client.h"
#include "client/client_interface.h"
#include "client/start_record.h"
#include "client/wait_limits.h"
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
#include "session/zenz_live_corrector.h"
#include "session/zenz_test_peer.h"
#include "testing/gunit.h"
#include "testing/test_peer.h"

namespace mozc {

// SessionHandler grants its test peers by name.
class KeyMapManagerAccessorTestPeer : public testing::TestPeer<SessionHandler> {
 public:
  explicit KeyMapManagerAccessorTestPeer(SessionHandler& handler)
      : testing::TestPeer<SessionHandler>(handler) {}

  PEER_VARIABLE(session_map_);
};

namespace {

using commands::Input;
using commands::Output;
using commands::SessionCommand;

// Prefers 転機 to 天気, and agrees with everything else.
class HomophoneScorer final : public session::ZenzClient {
 public:
  bool IsAvailable() const override { return true; }

  session::ZenzLiveResponse Convert(
      const session::ZenzLiveRequest& request) override {
    constexpr absl::string_view kShown = "天気";
    constexpr absl::string_view kFix = "転機";
    session::ZenzLiveResponse response;
    response.generation = request.generation;
    response.key = request.key;
    response.ok = request.verify;
    const std::string& target = request.verify_target;
    const size_t at = target.find(kShown);
    const auto agree = [&](absl::string_view text) {
      if (!text.empty()) Token(text, -0.1f, {{text, -0.1f}}, response);
    };
    if (at == std::string::npos) {
      agree(target);
    } else {
      agree(absl::string_view(target).substr(0, at));
      Token(kShown, -8.0f, {{kFix, -0.1f}, {kShown, -8.0f}}, response);
      agree(absl::string_view(target).substr(at + kShown.size()));
    }
    Token("", -0.01f, {{"", -0.01f}}, response);
    return response;
  }

 private:
  static void Token(absl::string_view bytes, float logprob,
                    std::vector<std::pair<absl::string_view, float>> top,
                    session::ZenzLiveResponse& response) {
    zenz::ZenzTokenInfo token;
    token.bytes = std::string(bytes);
    token.logprob = logprob;
    for (const auto& [text, score] : top) {
      token.top.push_back({std::string(text), score});
    }
    response.tokens.push_back(std::move(token));
  }
};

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
  prediction::UserHistoryStorage& history;
  SessionHandler handler;
  int commits = 0;
  std::string letters;
  char expire_on = '\0';
  // The converter's process. A new one knows none of the old sessions.
  bool stopped = false;
  uint32_t pid = 1;
  int starts = 0;
  void Stop(uint64_t session) {
    if (session != 0) session::testing::DeleteSession(&handler, session);
    stopped = true;
  }
  // Which input gets no answer in time, and whether it still has its effect.
  std::function<bool(const Input&)> late;
  bool acts_late = true;
  // Gives every session, also one made by a reconnect, a HomophoneScorer.
  bool corrects = false;
  commands::Context last_key_context;

 private:
  void SetScorer(uint64_t id) {
    if (!corrects || id == 0 || id == scored_) return;
    auto* session = KeyMapManagerAccessorTestPeer(handler)
                        .session_map_()
                        ->MutableLookupWithoutInsert(id);
    if (session == nullptr) return;
    session::SessionTestPeer::SetScorer(**session,
                                        std::make_unique<HomophoneScorer>());
    scored_ = id;
  }

  uint64_t scored_ = 0;

  class Connection final : public IPCClientInterface {
   public:
    explicit Connection(LocalServer& server) : server_(server) {}
    bool Connected() const override { return !server_.stopped; }
    uint32_t GetServerProtocolVersion() const override {
      return IPC_PROTOCOL_VERSION;
    }
    absl::string_view GetServerProductVersion() const override {
      return version_;
    }
    uint32_t GetServerProcessId() const override { return server_.pid; }
    IPCErrorType GetLastIPCError() const override { return error_; }

    bool Call(absl::string_view request, std::string* response,
              absl::Duration) override {
      commands::Command command;
      if (!command.mutable_input()->ParseFromString(request)) return false;
      const auto& input = command.input();
      if (server_.late && server_.late(input)) {
        if (server_.acts_late) server_.handler.EvalCommand(&command);
        error_ = IPC_TIMEOUT_ERROR;
        return false;
      }
      if (input.type() == Input::SEND_KEY)
        server_.last_key_context = input.context();
      if (input.type() == Input::SEND_KEY && input.key().has_key_code()) {
        const auto letter = static_cast<char>(input.key().key_code());
        server_.letters += letter;
        if (letter == server_.expire_on) {
          session::testing::DeleteSession(&server_.handler, input.id());
        }
      }
      server_.SetScorer(input.id());
      if (!server_.handler.EvalCommand(&command)) return false;
      if (command.output().has_result()) ++server_.commits;
      return command.output().SerializeToString(response);
    }

   private:
    LocalServer& server_;
    const std::string version_ = Version::GetMozcVersion();
    IPCErrorType error_ = IPC_NO_ERROR;
  };
};

// Starts the local converter again when it is waited for.
class RestartingLauncher final : public client::ServerLauncherInterface {
 public:
  explicit RestartingLauncher(LocalServer& server) : server_(server) {}
  client::ConverterSeen LookAtConverter() override {
    client::ConverterSeen seen;
    seen.state = server_.stopped ? client::ConverterSeen::kNotRunning
                                 : client::ConverterSeen::kRunning;
    seen.pid = server_.stopped ? 0 : server_.pid;
    seen.announced = !server_.stopped;
    return seen;
  }
  std::optional<uint32_t> RequestStart() override {
    ++server_.starts;
    return ++server_.pid;
  }
  client::ConverterWait WaitUntilReady(const client::ClientInterface&, uint32_t,
                                       absl::Duration,
                                       const std::function<bool()>&) override {
    server_.stopped = false;
    return {client::ConverterWait::kReady, server_.pid};
  }
  bool StartServer(client::ClientInterface*) override { return false; }
  bool ForceTerminateServer(absl::string_view) override { return false; }
  bool WaitServer(uint32_t) override { return false; }
  void OnFatal(ServerErrorType) override { ADD_FAILURE() << "IPC failure"; }
  std::string server_program() const override { return {}; }
  void set_suppress_error_dialog(bool) override {}

 private:
  LocalServer& server_;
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
    // Suggestion clicks require a visible list. Replay must use the same
    // settings from the first ON key through Undo and reconnection.
    config.set_use_dictionary_suggest(true);
    ASSERT_TRUE(config::ConfigHandler::SetConfig(config));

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

// Text held while deleting is committed as it is shown, and Undo restores its
// reading. Replaying the keys alone would show a conversion again.
TEST_P(ClientReconnectTest, UndoThatRestoredAReadingSurvivesAReconnect) {
  if (!live()) return;  // Without live conversion, the keys show the reading.
  const std::string reading = "きょうはいいてん";
  // What is pressed between Undo and the lost connection.
  enum class After { kNothing, kLetter, kCommitAndUndo, kReconnect };
  for (const After after : {After::kNothing, After::kLetter,
                            After::kCommitAndUndo, After::kReconnect}) {
    SCOPED_TRACE(static_cast<int>(after));
    for (const char letter : std::string("kyouhaiitenki")) {
      Key(std::string(1, letter));
    }
    Key("Backspace");
    ASSERT_NE(Marked(), reading);
    const auto commit_and_undo = [&] {
      Key("Enter");
      ASSERT_TRUE(out_.result().has_undo_id());
      SessionCommand undo;
      undo.set_type(SessionCommand::UNDO);
      undo.set_undo_id(out_.result().undo_id());
      ASSERT_TRUE(client_->SendCommand(undo, &out_));
      ASSERT_TRUE(out_.has_deletion_range());
      ASSERT_TRUE(out_.undo_restored_reading());
      ASSERT_EQ(Marked(), reading);
      committed_.clear();
    };
    ASSERT_NO_FATAL_FAILURE(commit_and_undo());

    std::string expected = reading;
    if (after == After::kLetter) {
      Key("i");
      expected += "い";
    } else if (after == After::kCommitAndUndo) {
      ASSERT_NO_FATAL_FAILURE(commit_and_undo());
    } else if (after == After::kReconnect) {
      ReconnectOn("i");
      expected += "い";
    }
    EXPECT_EQ(Reading(), expected);
    if (after == After::kNothing) {
      ReconnectOn("Enter");
      EXPECT_EQ(committed_, reading);
    } else {
      ReconnectOn("u");
      EXPECT_EQ(Reading(), expected + "う");
      EXPECT_TRUE(committed_.empty());
      Key("Enter");
    }
    EXPECT_FALSE(out_.has_preedit());
    committed_.clear();
  }
}

// Commits 今日はいい転機, which Zenz corrected, with the real converter.
class CorrectionReconnectTest : public ClientReconnectTest {
 protected:
  static constexpr absl::string_view kReading = "きょうはいいてんき";

  void SetUp() override {
    ClientReconnectTest::SetUp();
    config::Config config = config::ConfigHandler::GetCopiedConfig();
    config.set_use_zenz_live_correction(true);
    ASSERT_TRUE(client_->SetConfig(config));
    server_->corrects = true;
    // Keys pressed under other settings are never replayed: start afresh.
    Key("a");
    Key("Enter");
    committed_.clear();
  }

  void CommitCorrection() {
    for (const char letter : std::string("kyouhaiitenki")) {
      Key(std::string(1, letter));
    }
    // As the application does: ask again for as long as it is told to.
    for (int i = 0;
         i < 200 && out_.has_callback() && !absl::StrContains(Marked(), "転機");
         ++i) {
      absl::SleepFor(absl::Milliseconds(5));
      last_callback_ = out_.callback().session_command();
      const SessionCommand next = last_callback_;
      ASSERT_TRUE(client_->SendCommand(next, &out_));
    }
    ASSERT_TRUE(absl::StrContains(Marked(), "転機")) << Marked();
    const std::string before = committed_;
    Key("Enter");
    text_ = committed_.substr(before.size());
    ASSERT_TRUE(absl::StrContains(text_, "転機")) << text_;
    ASSERT_TRUE(out_.result().has_undo_id());
    undo_id_ = out_.result().undo_id();
  }

  bool Send(SessionCommand::CommandType type) {
    SessionCommand command;
    command.set_type(type);
    command.set_undo_id(undo_id_);
    return client_->SendCommand(command, &out_);
  }

  void Undo() {
    ASSERT_TRUE(Send(SessionCommand::UNDO));
    ASSERT_TRUE(out_.has_deletion_range());
    ASSERT_TRUE(out_.undo_restored_reading());
    ASSERT_EQ(Marked(), kReading);
    committed_.clear();
  }

  void ExpectNotLearned() {
    EXPECT_FALSE(server_->history.Lookup(kReading, text_));
    EXPECT_EQ(Frequency("てんき", "転機"), 0);
  }

  SessionCommand last_callback_;
  std::string text_;
  uint64_t undo_id_ = 0;
};

// The replayed keys and answers may show another text than the first time
// (#489). What Undo restored does not depend on it.
TEST_P(CorrectionReconnectTest, UndoSurvivesAReconnect) {
  for (const bool type_on : {false, true}) {
    SCOPED_TRACE(type_on);
    ASSERT_NO_FATAL_FAILURE(CommitCorrection());
    ASSERT_NO_FATAL_FAILURE(Undo());
    if (type_on) {
      ReconnectOn("u");
      EXPECT_EQ(Reading(), absl::StrCat(kReading, "う"));
      EXPECT_TRUE(committed_.empty());
      Key("Enter");
    } else {
      ReconnectOn("Enter");
      EXPECT_EQ(committed_, kReading);
    }
    EXPECT_FALSE(out_.has_preedit());
    committed_.clear();
  }
}

TEST_P(CorrectionReconnectTest, RestoredReadingConvertsAfterAReconnect) {
  ASSERT_NO_FATAL_FAILURE(CommitCorrection());
  ASSERT_NO_FATAL_FAILURE(Undo());
  ReconnectOn("Space");
  EXPECT_EQ(Reading(), kReading);
  EXPECT_NE(Marked(), kReading);
  EXPECT_TRUE(committed_.empty());
  Key("Enter");
  EXPECT_FALSE(committed_.empty());
  EXPECT_FALSE(out_.has_preedit());
}

// The candidate chosen is committed once, or the edit ends uncommitted.
TEST_P(CorrectionReconnectTest, CandidateChosenAfterUndoIsCommittedAtMostOnce) {
  ASSERT_NO_FATAL_FAILURE(CommitCorrection());
  ASSERT_NO_FATAL_FAILURE(Undo());
  Key("Space");
  Key("Space");
  const std::string chosen = Marked();
  if (GetParam().reconnect) {
    ASSERT_TRUE(session::testing::DeleteSession(&server_->handler, out_.id()));
  }
  commands::KeyEvent enter;
  enter.set_mode(commands::HIRAGANA);
  enter.set_special_key(commands::KeyEvent::ENTER);
  if (client_->SendKey(enter, &out_)) {
    EXPECT_EQ(out_.result().value(), chosen);
    EXPECT_EQ(server_->commits, visible_commits_ + 1);
  } else {
    EXPECT_TRUE(GetParam().reconnect);
    EXPECT_EQ(out_.error_code(), Output::RESTORE_FAILED);
    EXPECT_FALSE(out_.has_result());
    EXPECT_EQ(server_->commits, visible_commits_);
  }
}

// A new session knows nothing of the commit: the text stays as it is.
TEST_P(CorrectionReconnectTest, ConnectionLostBeforeUndoKeepsTheCommit) {
  if (!GetParam().reconnect) return;
  for (const bool prepared : {false, true}) {
    SCOPED_TRACE(prepared);
    ASSERT_NO_FATAL_FAILURE(CommitCorrection());
    if (prepared) {
      ASSERT_TRUE(Send(SessionCommand::PREPARE_UNDO));
      ASSERT_TRUE(out_.has_deletion_range());
    }
    ASSERT_TRUE(session::testing::DeleteSession(&server_->handler, out_.id()));
    Send(SessionCommand::UNDO);
    EXPECT_FALSE(out_.has_deletion_range());
    EXPECT_FALSE(out_.has_preedit());
    EXPECT_FALSE(out_.has_result());
    EXPECT_EQ(server_->commits, visible_commits_);
  }
}

TEST_P(CorrectionReconnectTest, LateAnswerAfterUndoChangesNothing) {
  ASSERT_NO_FATAL_FAILURE(CommitCorrection());
  ASSERT_EQ(last_callback_.type(), SessionCommand::APPLY_ZENZ_LIVE_CORRECTION);
  ASSERT_NO_FATAL_FAILURE(Undo());
  const SessionCommand late = last_callback_;
  ASSERT_TRUE(client_->SendCommand(late, &out_));
  EXPECT_FALSE(out_.has_result());
  EXPECT_FALSE(out_.has_deletion_range());
  // Neither the edit nor what the client expects of it changed.
  ReconnectOn("u");
  EXPECT_EQ(Reading(), absl::StrCat(kReading, "う"));
}

// The fix itself is never learned, whatever follows its commit. The commit
// before keeps what it learned: the fix is the one Backspace speaks of.
TEST_P(CorrectionReconnectTest, CorrectionIsNeverLearned) {
  if (GetParam().reconnect) return;
  enum class After { kBackspace, kRevert, kUndoAndKatakana, kUndoAndNextWord };
  for (const After after : {After::kBackspace, After::kRevert,
                            After::kUndoAndKatakana, After::kUndoAndNextWord}) {
    SCOPED_TRACE(static_cast<int>(after));
    for (const char letter : std::string("asa")) Key(std::string(1, letter));
    Key("F7");
    Key("Enter");
    ASSERT_EQ(committed_, "アサ");
    const int learned = Frequency("あさ", "アサ");
    ASSERT_GT(learned, 0);
    ASSERT_NO_FATAL_FAILURE(CommitCorrection());
    if (after == After::kBackspace || after == After::kRevert) {
      if (after == After::kBackspace) {
        Key("Backspace");
      } else {
        SessionCommand revert;
        revert.set_type(SessionCommand::REVERT);
        client_->SendCommand(revert, &out_);
      }
      EXPECT_FALSE(out_.has_deletion_range());
      Send(SessionCommand::UNDO);
      EXPECT_FALSE(out_.has_deletion_range());
    } else {
      ASSERT_NO_FATAL_FAILURE(Undo());
      if (after == After::kUndoAndKatakana) {
        Key("F7");
        Key("Enter");
        EXPECT_EQ(committed_, "キョウハイイテンキ");
      } else {
        Key("Escape");
        EXPECT_FALSE(out_.has_preedit());
        for (const char letter : std::string("yoru")) {
          Key(std::string(1, letter));
        }
        Key("Enter");
        EXPECT_FALSE(committed_.empty());
      }
    }
    EXPECT_EQ(Frequency("あさ", "アサ"), learned);
    ExpectNotLearned();
    committed_.clear();
  }
}

INSTANTIATE_TEST_SUITE_P(LiveConversion, CorrectionReconnectTest,
                         ::testing::Values(Scenario{true, false},
                                           Scenario{true, true}),
                         [](const auto& info) {
                           return info.param.reconnect ? "Reconnect"
                                                       : "Connected";
                         });

// A suggestion submitted by a click is committed directly too.
TEST_P(ClientReconnectTest, UndoOfASubmittedSuggestionSurvivesAReconnect) {
  if (!live()) return;
  for (const char letter : std::string("kaigi")) Key(std::string(1, letter));
  ASSERT_EQ(out_.candidate_window().category(), commands::SUGGESTION);
  ASSERT_GT(out_.candidate_window().candidate_size(), 0);
  const auto row = out_.candidate_window().candidate(0);
  SessionCommand submit;
  submit.set_type(SessionCommand::SUBMIT_CANDIDATE);
  submit.set_candidate_category(commands::SUGGESTION);
  submit.set_id(row.id());
  submit.set_text(row.value());
  ASSERT_TRUE(client_->SendCommand(submit, &out_));
  ASSERT_EQ(out_.result().value(), row.value());
  ++visible_commits_;
  SessionCommand undo;
  undo.set_type(SessionCommand::UNDO);
  undo.set_undo_id(out_.result().undo_id());
  ASSERT_TRUE(client_->SendCommand(undo, &out_));
  ASSERT_TRUE(out_.undo_restored_reading());
  ASSERT_EQ(Marked(), "かいぎ");

  ReconnectOn("Enter");
  EXPECT_EQ(committed_, "かいぎ");
}

// A setting changed after Undo may end the edit on a reconnect, but never
// commits it.
TEST_P(ClientReconnectTest, UndoThatCannotBeReplayedCommitsNothing) {
  for (const char letter : std::string("kaigisitu"))
    Key(std::string(1, letter));
  Key("Enter");
  ASSERT_TRUE(out_.result().has_undo_id());
  SessionCommand undo;
  undo.set_type(SessionCommand::UNDO);
  undo.set_undo_id(out_.result().undo_id());
  ASSERT_TRUE(client_->SendCommand(undo, &out_));
  ASSERT_TRUE(out_.has_preedit());
  config::Config config = config::ConfigHandler::GetCopiedConfig();
  config.set_use_live_conversion(!live());
  config::ConfigHandler::SetConfig(config);
  MoveAfterChange();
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

// The converter itself ends and is started again, for a client that says how
// long it may wait (#478). Connected: it never ends.
class ConverterStopTest : public ClientReconnectTest {
 protected:
  void SetUp() override {
    client::StartRecord::Get().ResetForTesting();
    ClientReconnectTest::SetUp();
    client_->SetServerLauncher(std::make_unique<RestartingLauncher>(*server_));
    Allow(client::Patience::kWait);
  }
  void TearDown() override {
    ClientReconnectTest::TearDown();
    client::StartRecord::Get().ResetForTesting();
  }

  void Allow(client::Patience::Answer answer) {
    client_->SetPatience(
        {.answer = answer,
         .deadline = client::ConverterTime::Now() +
                     (answer == client::Patience::kWait ? client::kKeyWait
                                                        : client::kBriefWait),
         .full = answer == client::Patience::kWait,
         .typed = answer == client::Patience::kWait});
  }
  void Stop() {
    if (GetParam().reconnect) server_->Stop(out_.id());
  }
  bool Switch(commands::CompositionMode mode) {
    SessionCommand command;
    command.set_type(SessionCommand::SWITCH_COMPOSITION_MODE);
    command.set_composition_mode(mode);
    Output output;
    const bool sent = client_->SendCommand(command, &output);
    if (sent) out_ = output;
    error_ = output.error_code();
    return sent;
  }
  // The user chose a mode: at once, or owed to the converter until a key.
  void Choose(commands::CompositionMode mode) {
    Allow(client::Patience::kLeave);
    if (!Switch(mode)) {
      EXPECT_TRUE(GetParam().reconnect);
      EXPECT_NE(error_, Output::RESTORE_FAILED);
      EXPECT_EQ(server_->starts, 0);
      Allow(client::Patience::kWait);
      ASSERT_TRUE(Switch(mode));
      EXPECT_EQ(server_->starts, 1);
    }
    Allow(client::Patience::kWait);
  }

  Output::ErrorCode error_ = Output::SESSION_SUCCESS;
};

TEST_P(ConverterStopTest, ACommitIsLearnedOnce) {
  ChooseHiragana();
  Key("Enter");
  ASSERT_EQ(committed_, "きょうは");
  ASSERT_EQ(Frequency("きょうは", "きょうは"), 1);
  Stop();
  // The settings are read first, as a key does.
  config::Config config;
  Allow(client::Patience::kLeave);
  EXPECT_EQ(client_->GetConfig(&config), !GetParam().reconnect);
  Allow(client::Patience::kWait);
  EXPECT_TRUE(client_->EnsureConnection() && client_->GetConfig(&config));
  Key("i");
  EXPECT_EQ(Marked(), "い");
  EXPECT_EQ(Frequency("きょうは", "きょうは"), 1);
  EXPECT_EQ(server_->starts, GetParam().reconnect ? 1 : 0);
}

TEST_P(ConverterStopTest, TheModeOutlivesTheConverter) {
  const std::pair<commands::CompositionMode, absl::string_view> modes[] = {
      {commands::HIRAGANA, "あ"},
      {commands::FULL_KATAKANA, "ア"},
      {commands::HALF_KATAKANA, "ｱ"},
      {commands::FULL_ASCII, "ａ"}};
  for (const auto& [mode, letter] : modes) {
    SCOPED_TRACE(mode);
    ASSERT_TRUE(Switch(mode));
    Stop();
    Key("a", mode);
    EXPECT_EQ(Marked(), letter);
    EXPECT_EQ(out_.mode(), mode);
    Key("Enter", mode);
    EXPECT_EQ(committed_, letter);
    EXPECT_EQ(out_.mode(), mode);
    committed_.clear();
  }
}

TEST_P(ConverterStopTest, AModeChosenOverAWordGoesOnWithIt) {
  const std::pair<commands::CompositionMode, absl::string_view> modes[] = {
      {commands::FULL_KATAKANA, "かキ"}, {commands::HALF_ASCII, "かki"}};
  for (const auto& [mode, text] : modes) {
    SCOPED_TRACE(mode);
    server_->starts = 0;
    ASSERT_TRUE(Switch(commands::HIRAGANA));
    Key("k");
    Key("a");
    const std::string shown = Marked();
    Stop();
    ASSERT_NO_FATAL_FAILURE(Choose(mode));
    EXPECT_EQ(Marked(), shown);
    EXPECT_FALSE(out_.has_result());
    Key("k", mode);
    Key("i", mode);
    EXPECT_EQ(out_.mode(), mode);
    if (!live()) EXPECT_EQ(Marked(), text);
    EXPECT_TRUE(committed_.empty());
    Key("Enter", mode);
    if (!live()) EXPECT_EQ(committed_, text);
    EXPECT_FALSE(out_.has_preedit());
    committed_.clear();
  }
}

// The list was made again and is in another order: the row that now has the
// number is not the one that was clicked.
TEST_P(ConverterStopTest, AClickNeverChoosesAnotherCandidate) {
  for (const char* key : {"k", "a", "n", "j", "i", "Space", "Space"}) Key(key);
  const auto& window = out_.candidate_window();
  ASSERT_GT(window.candidate_size(), 2);
  const int focus = window.focused_index() == 2 ? 1 : 2;
  const auto row = window.candidate(focus);
  const std::string shown = Marked();
  for (const bool same : {false, true}) {
    SCOPED_TRACE(same);
    Stop();
    SessionCommand click;
    click.set_type(SessionCommand::SELECT_CANDIDATE);
    click.set_candidate_category(commands::CONVERSION);
    click.set_id(row.id());
    click.set_text(same ? row.value() : "別の語");
    Allow(client::Patience::kWait);
    ASSERT_TRUE(client_->SendCommand(click, &out_));
    EXPECT_FALSE(out_.has_result());
    if (same) {
      EXPECT_EQ(Marked(), row.value());
    } else if (out_.has_preedit()) {
      EXPECT_EQ(Marked(), shown);
    }
  }
}

// Only the switch gets no answer in time, and the converter takes it or not.
TEST_P(ConverterStopTest, ASwitchAnsweredLateKeepsTheSession) {
  if (GetParam().reconnect) return;
  for (const bool acts : {false, true}) {
    for (const bool again : {false, true}) {
      SCOPED_TRACE(::testing::Message() << acts << again);
      Allow(client::Patience::kWait);
      ASSERT_TRUE(Switch(commands::HIRAGANA));
      Key("k");
      Key("a");
      const uint64_t session = out_.id();
      server_->acts_late = acts;
      server_->late = [](const Input& input) {
        return input.type() == Input::SEND_COMMAND;
      };
      Allow(client::Patience::kLeave);
      EXPECT_FALSE(Switch(commands::FULL_KATAKANA));
      EXPECT_NE(error_, Output::RESTORE_FAILED);
      server_->late = nullptr;
      const auto mode =
          again ? commands::HALF_KATAKANA : commands::FULL_KATAKANA;
      Allow(client::Patience::kWait);
      ASSERT_TRUE(Switch(mode));  // What is owed, before the key.
      Key("k", mode);
      Key("i", mode);
      EXPECT_EQ(out_.id(), session);
      EXPECT_EQ(out_.mode(), mode);
      if (!live()) EXPECT_EQ(Marked(), again ? "かｷ" : "かキ");
      EXPECT_TRUE(committed_.empty());
      Key("Enter", mode);
      committed_.clear();
    }
  }
}

// The time ran out in the middle of the replay. Half of the word is no word:
// the next key begins it again, also with a switch among what is replayed.
TEST_P(ConverterStopTest, AReplayCutShortStartsOver) {
  if (!GetParam().reconnect) return;
  for (const bool switched : {false, true}) {
    for (int cut = 1; cut <= 4; ++cut) {
      SCOPED_TRACE(::testing::Message() << switched << cut);
      const auto mode = switched ? commands::FULL_KATAKANA : commands::HIRAGANA;
      Allow(client::Patience::kWait);
      ASSERT_TRUE(Switch(commands::HIRAGANA));
      Key("k");
      Key("a");
      if (switched) ASSERT_TRUE(Switch(mode));
      Key("k", mode);
      Key("i", mode);
      const std::string shown = Marked(), reading = Reading();
      Stop();
      // It runs again before the user goes on.
      server_->stopped = false;
      ++server_->pid;
      int sent = 0;
      server_->late = [&](const Input& input) {
        return input.type() == Input::SEND_KEY && ++sent == cut;
      };
      Allow(client::Patience::kLeave);
      EXPECT_FALSE(Switch(mode));
      EXPECT_NE(error_, Output::RESTORE_FAILED);
      server_->late = nullptr;
      Allow(client::Patience::kWait);
      ASSERT_TRUE(Switch(mode));
      EXPECT_EQ(Marked(), shown);
      Key("u", mode);
      EXPECT_EQ(out_.mode(), mode);
      EXPECT_TRUE(Reading().starts_with(reading)) << Reading();
      EXPECT_TRUE(committed_.empty());
      Key("Enter", mode);
      EXPECT_FALSE(out_.has_preedit());
      committed_.clear();
    }
  }
}

INSTANTIATE_TEST_SUITE_P(
    LiveConversion, ConverterStopTest,
    ::testing::Values(Scenario{false, false}, Scenario{false, true},
                      Scenario{true, false}, Scenario{true, true}),
    [](const auto& test) {
      return std::string(test.param.live ? "LiveOn" : "LiveOff") +
             (test.param.reconnect ? "Stopped" : "Connected");
    });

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
