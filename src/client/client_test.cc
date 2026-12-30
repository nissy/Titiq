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

#include "client/client.h"

#include <cstdint>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "absl/container/flat_hash_map.h"
#include "absl/functional/function_ref.h"
#include "absl/log/log.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_join.h"
#include "absl/strings/str_split.h"
#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "base/clock_mock.h"
#include "base/const.h"
#include "base/file_util.h"
#include "base/number_util.h"
#include "base/strings/assign.h"
#include "base/system_util.h"
#include "base/version.h"
#include "client/character_renderability.h"
#include "client/client_interface.h"
#include "composer/key_parser.h"
#include "config/config_handler.h"
#include "ipc/ipc.h"
#include "ipc/ipc_mock.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"
#include "testing/test_peer.h"

namespace mozc {
namespace client {

class ClientTestPeer : public testing::TestPeer<Client> {
 public:
  explicit ClientTestPeer(Client& client) : testing::TestPeer<Client>(client) {}

  PEER_METHOD(GetHistoryInputs);
  PEER_METHOD(CreateSession);

  static bool WaitForPendingConverter(
      const ClientInterface& client,
      absl::FunctionRef<void(absl::Duration)> wait) {
    return ServerLauncher::WaitForPendingConverter(client, wait);
  }
};

namespace {

constexpr char kPrecedingText[] = "preceding_text";
constexpr char kFollowingText[] = "following_text";
constexpr bool kSuppressSuggestion = true;

std::string UpdateVersion(int diff) {
  std::vector<std::string> tokens =
      absl::StrSplit(Version::GetMozcVersion(), '.', absl::SkipEmpty());
  EXPECT_EQ(tokens.size(), 4);
  tokens[3] = absl::StrCat(NumberUtil::SimpleAtoi(tokens[3]) + diff);
  return absl::StrJoin(tokens, ".");
}

}  // namespace

class TestServerLauncher : public ServerLauncherInterface {
 public:
  explicit TestServerLauncher(IPCClientFactoryMock* factory)
      : factory_(factory),
        start_server_result_(false),
        start_server_called_(false),
        force_terminate_server_result_(false),
        force_terminate_server_called_(false),
        server_protocol_version_(IPC_PROTOCOL_VERSION) {}

  virtual void Ready() {}
  virtual void Wait() {}
  virtual void Error() {}

  bool StartServer(ClientInterface* client) override {
    if (!response_.empty()) {
      factory_->SetMockResponse(response_);
    }
    if (!product_version_after_start_server_.empty()) {
      factory_->SetServerProductVersion(product_version_after_start_server_);
    }
    factory_->SetServerProtocolVersion(server_protocol_version_);
    start_server_called_ = true;
    return start_server_result_;
  }

  bool ForceTerminateServer(const absl::string_view name) override {
    force_terminate_server_called_ = true;
    return force_terminate_server_result_;
  }

  bool WaitServer(uint32_t pid) override { return true; }

  void OnFatal(ServerLauncherInterface::ServerErrorType type) override {
    LOG(ERROR) << static_cast<int>(type);
    error_map_[static_cast<int>(type)]++;
  }

  int error_count(ServerLauncherInterface::ServerErrorType type) {
    return error_map_[static_cast<int>(type)];
  }

  bool start_server_called() const { return start_server_called_; }

  void set_start_server_called(bool start_server_called) {
    start_server_called_ = start_server_called;
  }

  bool force_terminate_server_called() const {
    return force_terminate_server_called_;
  }

  void set_force_terminate_server_called(bool force_terminate_server_called) {
    force_terminate_server_called_ = force_terminate_server_called;
  }

  std::string server_program() const override {
    return placeholder_server_program_path_;
  }

  void set_suppress_error_dialog(bool suppress) override {}

  void set_start_server_result(const bool result) {
    start_server_result_ = result;
  }

  void set_force_terminate_server_result(const bool result) {
    force_terminate_server_result_ = result;
  }

  void set_server_protocol_version(uint32_t server_protocol_version) {
    server_protocol_version_ = server_protocol_version;
  }

  void set_mock_after_start_server(const commands::Output& mock_output) {
    mock_output.SerializeToString(&response_);
  }

  void set_product_version_after_start_server(const absl::string_view version) {
    strings::Assign(product_version_after_start_server_, version);
  }

 private:
  const std::string placeholder_server_program_path_;
  IPCClientFactoryMock* factory_;
  bool start_server_result_;
  bool start_server_called_;
  bool force_terminate_server_result_;
  bool force_terminate_server_called_;
  uint32_t server_protocol_version_;
  std::string response_;
  std::string product_version_after_start_server_;
  absl::flat_hash_map<int, int> error_map_;
};

class ClientTest : public testing::TestWithTempUserProfile {
 protected:
  class CountingFactory : public IPCClientFactoryMock {
   public:
    using IPCClientFactoryMock::NewClient;
    std::unique_ptr<IPCClientInterface> NewClient(
        absl::string_view name, absl::string_view path) override {
      ++calls;
      return IPCClientFactoryMock::NewClient(name, path);
    }
    int calls = 0;
  };

  ClientTest() : version_diff_(0) {}
  ClientTest(const ClientTest&) = delete;
  ClientTest& operator=(const ClientTest&) = delete;

  void SetUp() override {
    client_factory_ = std::make_unique<CountingFactory>();
    client_ = std::make_unique<Client>();
    client_->SetIPCClientFactory(client_factory_.get());

    auto server_launcher =
        std::make_unique<TestServerLauncher>(client_factory_.get());
    server_launcher_ = server_launcher.get();
    client_->SetServerLauncher(std::move(server_launcher));
  }

  void TearDown() override {
    client_.reset();
    client_factory_.reset();
  }

  void SetMockOutput(const commands::Output& mock_output) {
    std::string response;
    mock_output.SerializeToString(&response);
    client_factory_->SetMockResponse(response);
  }

  void GetGeneratedInput(commands::Input* input) {
    input->ParseFromString(client_factory_->GetGeneratedRequest());
    if (input->type() != commands::Input::CREATE_SESSION) {
      ASSERT_TRUE(input->has_id());
    }
  }

  void SetupProductVersion(int version_diff) { version_diff_ = version_diff; }

  bool SetupConnection(const int id) {
    client_factory_->SetConnection(true);
    client_factory_->SetResult(true);
    if (version_diff_ == 0) {
      client_factory_->SetServerProductVersion(Version::GetMozcVersion());
    } else {
      client_factory_->SetServerProductVersion(UpdateVersion(version_diff_));
    }
    server_launcher_->set_start_server_result(true);

    // TODO(komatsu): Due to the limitation of the testing mock,
    // EnsureConnection should be explicitly called before calling
    // SendKey.  Fix the testing mock.
    commands::Output mock_output;
    mock_output.set_id(id);
    SetMockOutput(mock_output);
    return client_->EnsureConnection();
  }

  std::unique_ptr<CountingFactory> client_factory_;
  std::unique_ptr<Client> client_;
  TestServerLauncher* server_launcher_;
  int version_diff_;
};

TEST_F(ClientTest, PendingConverterOnlyReceivesReadinessProbes) {
  ScopedClockMock clock(absl::UnixEpoch());
  client_factory_->SetConnection(true);
  for (const int ready_after : {0, 2, 19}) {
    SCOPED_TRACE(ready_after);
    client_factory_->SetResult(ready_after == 0);
    int waits = 0;
    const bool connected = ClientTestPeer::WaitForPendingConverter(
        *client_, [&](absl::Duration interval) {
          EXPECT_EQ(interval, absl::Seconds(1));
          commands::Input probe;
          GetGeneratedInput(&probe);
          EXPECT_EQ(probe.type(), commands::Input::NO_OPERATION);
          EXPECT_FALSE(probe.has_key());
          clock->Advance(interval);
          client_factory_->SetResult(++waits == ready_after);
        });
    EXPECT_TRUE(connected);
    EXPECT_EQ(waits, ready_after);
  }
}

TEST_F(ClientTest, PendingConverterUsesTheLastFractionOfASecond) {
  client_factory_->SetConnection(true);
  const absl::Time deadline = absl::UnixEpoch() + absl::Seconds(20);
  const absl::Time ready = absl::UnixEpoch() + absl::Milliseconds(19250);
  for (const bool notified : {false, true}) {
    SCOPED_TRACE(notified);
    ScopedClockMock clock(absl::UnixEpoch());
    client_factory_->SetResult(false);
    EXPECT_TRUE(ClientTestPeer::WaitForPendingConverter(
        *client_, [&](absl::Duration interval) {
          // Include scheduling overhead so the last wait is not a full second.
          if (clock->GetAbslTime() == absl::UnixEpoch()) {
            clock->Advance(absl::Milliseconds(50));
          }
          if (notified && clock->GetAbslTime() + interval >= ready) {
            interval = ready - clock->GetAbslTime();
          }
          clock->Advance(interval);
          client_factory_->SetResult(clock->GetAbslTime() >= ready);
        }));
    EXPECT_LT(clock->GetAbslTime(), deadline);
    if (notified) EXPECT_EQ(clock->GetAbslTime(), ready);
  }

  ScopedClockMock clock(absl::UnixEpoch());
  client_factory_->SetResult(false);
  EXPECT_FALSE(ClientTestPeer::WaitForPendingConverter(
      *client_, [&](absl::Duration interval) {
        clock->Advance(interval);
        client_factory_->SetResult(clock->GetAbslTime() >= deadline);
      }));
  EXPECT_LE(clock->GetAbslTime(), deadline);
}

TEST_F(ClientTest, ConverterProbeUsesOnlyTheRemainingStartupTime) {
  class ProbeFactory : public IPCClientFactoryMock {
   public:
    using IPCClientFactoryMock::NewClient;
    std::unique_ptr<IPCClientInterface> NewClient(
        absl::string_view, absl::string_view) override {
      clock->Advance(absl::Milliseconds(70));
      return std::make_unique<Channel>(this);
    }
    ScopedClockMock clock{absl::UnixEpoch()};
    absl::Duration call_time = absl::ZeroDuration();
    std::vector<absl::Duration> timeouts;

   private:
    class Channel : public IPCClientMock {
     public:
      explicit Channel(ProbeFactory* factory)
          : IPCClientMock(factory), factory_(factory) {}
      bool Connected() const override { return true; }
      bool Call(absl::string_view, std::string*, absl::Duration timeout) override {
        factory_->timeouts.push_back(timeout);
        factory_->clock->Advance(factory_->call_time);
        return true;
      }

     private:
      ProbeFactory* factory_;
    };
  } factory;
  client_->SetIPCClientFactory(&factory);
  const absl::Time deadline = absl::UnixEpoch() + absl::Milliseconds(100);
  EXPECT_TRUE(client_->PingServerUntil(deadline));
  EXPECT_FALSE(client_->PingServerUntil(deadline));  // Connection took too long.
  // A blocking port lookup inside Call can return too late even on success.
  factory.call_time = absl::Milliseconds(31);
  EXPECT_FALSE(client_->PingServerUntil(factory.clock->GetAbslTime() +
                                        absl::Milliseconds(100)));
  // Divided no further: a look has its whole length.
  EXPECT_TRUE(client_->PingServerFor(absl::Milliseconds(200)));
  EXPECT_EQ(factory.timeouts.back(), absl::Milliseconds(200));
  client_->set_timeout(absl::Seconds(5));
  EXPECT_TRUE(client_->PingServer());  // Other probes retain their timeout.
  client_->SetIPCClientFactory(client_factory_.get());
  ASSERT_EQ(factory.timeouts.size(), 4);
#ifdef __APPLE__
  EXPECT_EQ(factory.timeouts[0], absl::Milliseconds(10));
#else
  EXPECT_EQ(factory.timeouts[0], absl::Milliseconds(30));
#endif
  EXPECT_EQ(factory.timeouts.back(), absl::Seconds(5));
}

TEST_F(ClientTest, ConnectionError) {
  client_factory_->SetConnection(false);
  server_launcher_->set_start_server_result(false);
  EXPECT_FALSE(client_->EnsureConnection());

  commands::KeyEvent key;
  commands::Output output;
  EXPECT_FALSE(client_->SendKey(key, &output));

  key.Clear();
  output.Clear();
  EXPECT_FALSE(client_->TestSendKey(key, &output));

  commands::SessionCommand command;
  output.Clear();
  EXPECT_FALSE(client_->SendCommand(command, &output));
  EXPECT_EQ(server_launcher_->error_count(ServerLauncherInterface::SERVER_FATAL),
            1);
}

TEST_F(ClientTest, SendKey) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::KeyEvent key_event;
  key_event.set_special_key(commands::KeyEvent::ENTER);

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  SetMockOutput(mock_output);

  commands::Output output;
  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  commands::Input input;
  GetGeneratedInput(&input);
  EXPECT_EQ(input.id(), mock_id);
  EXPECT_EQ(input.type(), commands::Input::SEND_KEY);
}

TEST_F(ClientTest, SendKeyWithContext) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::KeyEvent key_event;
  key_event.set_special_key(commands::KeyEvent::ENTER);

  commands::Context context;
  context.set_preceding_text(kPrecedingText);
  context.set_following_text(kFollowingText);
  context.set_suppress_suggestion(kSuppressSuggestion);
  context.set_vertical_writing(true);

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  SetMockOutput(mock_output);

  commands::Output output;
  EXPECT_TRUE(client_->SendKeyWithContext(key_event, context, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  commands::Input input;
  GetGeneratedInput(&input);
  EXPECT_EQ(input.id(), mock_id);
  EXPECT_EQ(input.type(), commands::Input::SEND_KEY);
  EXPECT_EQ(input.context().preceding_text(), kPrecedingText);
  EXPECT_EQ(input.context().following_text(), kFollowingText);
  EXPECT_EQ(input.context().suppress_suggestion(), kSuppressSuggestion);
  EXPECT_TRUE(input.context().vertical_writing());
}

TEST_F(ClientTest, TestSendKey) {
  const int mock_id = 512;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::KeyEvent key_event;
  key_event.set_special_key(commands::KeyEvent::ENTER);

  commands::Output mock_output;
  mock_output.Clear();
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  SetMockOutput(mock_output);

  commands::Output output;
  EXPECT_TRUE(client_->TestSendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  commands::Input input;
  GetGeneratedInput(&input);
  EXPECT_EQ(input.id(), mock_id);
  EXPECT_EQ(input.type(), commands::Input::TEST_SEND_KEY);
}

TEST_F(ClientTest, TestSendKeyWithContext) {
  const int mock_id = 512;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::KeyEvent key_event;
  key_event.set_special_key(commands::KeyEvent::ENTER);

  commands::Context context;
  context.set_preceding_text(kPrecedingText);
  context.set_following_text(kFollowingText);
  context.set_suppress_suggestion(kSuppressSuggestion);
  context.set_vertical_writing(true);

  commands::Output mock_output;
  mock_output.Clear();
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  SetMockOutput(mock_output);

  commands::Output output;
  EXPECT_TRUE(client_->TestSendKeyWithContext(key_event, context, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  commands::Input input;
  GetGeneratedInput(&input);
  EXPECT_EQ(input.id(), mock_id);
  EXPECT_EQ(input.type(), commands::Input::TEST_SEND_KEY);
  EXPECT_EQ(input.context().preceding_text(), kPrecedingText);
  EXPECT_EQ(input.context().following_text(), kFollowingText);
  EXPECT_EQ(input.context().suppress_suggestion(), kSuppressSuggestion);
  EXPECT_TRUE(input.context().vertical_writing());
}

TEST_F(ClientTest, SendCommand) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::SessionCommand session_command;
  session_command.set_type(commands::SessionCommand::SUBMIT);

  commands::Output mock_output;
  mock_output.Clear();
  mock_output.set_id(mock_id);
  SetMockOutput(mock_output);

  commands::Output output;
  EXPECT_TRUE(client_->SendCommand(session_command, &output));

  commands::Input input;
  GetGeneratedInput(&input);
  EXPECT_EQ(input.id(), mock_id);
  EXPECT_EQ(input.type(), commands::Input::SEND_COMMAND);
}

TEST_F(ClientTest, SendCommandWithContext) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::SessionCommand session_command;
  session_command.set_type(commands::SessionCommand::SUBMIT);

  commands::Context context;
  context.set_preceding_text(kPrecedingText);
  context.set_following_text(kFollowingText);
  context.set_suppress_suggestion(kSuppressSuggestion);
  context.set_vertical_writing(true);

  commands::Output mock_output;
  mock_output.Clear();
  mock_output.set_id(mock_id);
  SetMockOutput(mock_output);

  commands::Output output;
  EXPECT_TRUE(
      client_->SendCommandWithContext(session_command, context, &output));

  commands::Input input;
  GetGeneratedInput(&input);
  EXPECT_EQ(input.id(), mock_id);
  EXPECT_EQ(input.type(), commands::Input::SEND_COMMAND);
  EXPECT_EQ(input.context().preceding_text(), kPrecedingText);
  EXPECT_EQ(input.context().following_text(), kFollowingText);
  EXPECT_EQ(input.context().suppress_suggestion(), kSuppressSuggestion);
  EXPECT_TRUE(input.context().vertical_writing());
}

TEST_F(ClientTest, IsDirectModeCommandPresetTest) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  SetMockOutput(mock_output);

  config::Config config = config::ConfigHandler::DefaultConfig();
  config.set_session_keymap(config::Config::ATOK);
  client_->SetConfig(config);
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("HENKAN", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("EISU", &key);
    EXPECT_FALSE(client_->IsDirectModeCommand(key));
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("ON", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }
  {
    // Reconcersion
    commands::KeyEvent key;
    KeyParser::ParseKey("Shift HENKAN", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }

  config.set_session_keymap(config::Config::MSIME);
  client_->SetConfig(config);
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("HENKAN", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("EISU", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("ON", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }

  config.set_session_keymap(config::Config::KOTOERI);
  client_->SetConfig(config);
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("HENKAN", &key);
    EXPECT_FALSE(client_->IsDirectModeCommand(key));
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("EISU", &key);
    EXPECT_FALSE(client_->IsDirectModeCommand(key));
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("ON", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }
  {
    // Reconcersion
    commands::KeyEvent key;
    KeyParser::ParseKey("Ctrl Shift r", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }
}

TEST_F(ClientTest, IsDirectModeCommandDefaultTest) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  SetMockOutput(mock_output);

  config::Config config = config::ConfigHandler::DefaultConfig();
  config.set_session_keymap(config::Config::NONE);
  client_->SetConfig(config);
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("HENKAN", &key);
    // HENKAN key in MSIME is TurnOn key while it's not in KOTOERI.
    if (config::ConfigHandler::GetDefaultKeyMap() == config::Config::MSIME) {
      EXPECT_TRUE(client_->IsDirectModeCommand(key));
    } else {
      EXPECT_FALSE(client_->IsDirectModeCommand(key));
    }
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("EISU", &key);
    if (config::ConfigHandler::GetDefaultKeyMap() == config::Config::MSIME) {
      EXPECT_TRUE(client_->IsDirectModeCommand(key));
    } else {
      EXPECT_FALSE(client_->IsDirectModeCommand(key));
    }
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("ON", &key);
    key.set_special_key(commands::KeyEvent::ON);
    if (config::ConfigHandler::GetDefaultKeyMap() == config::Config::CHROMEOS) {
      EXPECT_FALSE(client_->IsDirectModeCommand(key));
    } else {
      EXPECT_TRUE(client_->IsDirectModeCommand(key));
    }
  }
}

TEST_F(ClientTest, IsDirectModeCommandFailureTest) {
  // As SetupConnection is not called, SetConfig fails to update the config.

  config::Config config = config::ConfigHandler::DefaultConfig();
  const bool is_kotoeri = (config.session_keymap() == config::Config::KOTOERI);
  config.set_session_keymap(config::Config::ATOK);
  // SetConfig should be failed.
  EXPECT_FALSE(client_->SetConfig(config));
  {
    commands::KeyEvent key;
    KeyParser::ParseKey(is_kotoeri ? "Ctrl Shift r" : "HENKAN", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }
  {
    // Make sure that the keymap is not updated with no connections.
    // "Shift HENKAN" is not a direct mode command in the default keymap.
    commands::KeyEvent key;
    KeyParser::ParseKey("Shift HENKAN", &key);
    EXPECT_FALSE(client_->IsDirectModeCommand(key));
  }
}

TEST_F(ClientTest, IsDirectModeCommandCustomTest) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  SetMockOutput(mock_output);

  config::Config config = config::ConfigHandler::DefaultConfig();

  const std::string custom_keymap_table =
      "status\tkey\tcommand\n"
      "DirectInput\tHenkan\tIMEOn\n"
      "DirectInput\tCtrl j\tIMEOn\n"
      "DirectInput\tCtrl k\tIMEOff\n"
      "DirectInput\tCtrl l\tLaunchWordRegisterDialog\n"
      "Precomposition\tCtrl m\tIMEOn\n";

  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(custom_keymap_table);
  client_->SetConfig(config);
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("HENKAN", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("EISU", &key);
    EXPECT_FALSE(client_->IsDirectModeCommand(key));
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("ctrl j", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("ctrl k", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("ctrl l", &key);
    EXPECT_TRUE(client_->IsDirectModeCommand(key));
  }
  {
    commands::KeyEvent key;
    KeyParser::ParseKey("ctrl m", &key);
    EXPECT_FALSE(client_->IsDirectModeCommand(key));
  }
}

TEST_F(ClientTest, SyncDataReportsServerFailureWithoutReplayingInput) {
  constexpr int kId = 123;
  ASSERT_TRUE(SetupConnection(kId));
  commands::Output reply;
  reply.set_id(kId);
  reply.set_consumed(true);
  reply.mutable_preedit()->set_cursor(1);
  SetMockOutput(reply);
  commands::KeyEvent key;
  key.set_key_code('a');
  commands::Output output;
  ASSERT_TRUE(client_->SendKey(key, &output));

  const int before = client_factory_->calls;
  reply.Clear();
  reply.set_id(0);
  reply.set_error_code(commands::Output::SESSION_FAILURE);
  SetMockOutput(reply);
  EXPECT_FALSE(client_->SyncData());
  EXPECT_EQ(client_factory_->calls, before + 1);
  commands::Input input;
  GetGeneratedInput(&input);
  EXPECT_EQ(input.type(), commands::Input::SYNC_DATA);

  // Only a new, explicit request retries the save in the same session.
  reply.Clear();
  reply.set_id(kId);
  SetMockOutput(reply);
  EXPECT_TRUE(client_->SyncData());
  EXPECT_EQ(client_factory_->calls, before + 2);
  GetGeneratedInput(&input);
  EXPECT_EQ(input.type(), commands::Input::SYNC_DATA);
  EXPECT_EQ(input.id(), kId);
}

TEST_F(ClientTest, ClearTellsAFailureFromNoAnswer) {
  using ClearResult = ClientInterface::ClearResult;
  ASSERT_TRUE(SetupConnection(0));
  const auto clear = [&] {
    const ClearResult result = client_->ClearUserHistory();
    EXPECT_EQ(client_->ClearUserPrediction(), result);
    EXPECT_EQ(client_->ClearUnusedUserPrediction(), result);
    return result;
  };
  commands::Output reply;
  reply.set_id(0);
  SetMockOutput(reply);
  EXPECT_EQ(clear(), ClearResult::kCleared);
  reply.set_error_code(commands::Output::SESSION_FAILURE);
  SetMockOutput(reply);
  EXPECT_EQ(clear(), ClearResult::kFailed);
  SetMockOutput(commands::Output());  // The server could not handle it.
  EXPECT_EQ(clear(), ClearResult::kNoAnswer);
  client_factory_->SetConnection(false);
  EXPECT_EQ(clear(), ClearResult::kNoAnswer);
}

TEST_F(ClientTest, SetConfig) {
  const int mock_id = 0;
  EXPECT_TRUE(SetupConnection(mock_id));

  config::Config config;
  EXPECT_TRUE(client_->SetConfig(config));
}

TEST_F(ClientTest, SetConfigReportsPersistenceFailure) {
  ASSERT_TRUE(SetupConnection(0));
  config::Config config;
  config.set_incognito_mode(true);
  commands::Output reply;
  reply.set_id(0);
  *reply.mutable_config() = config;
  reply.set_config_update_result(commands::Output::CONFIG_UPDATE_FAILED);
  SetMockOutput(reply);
  EXPECT_FALSE(client_->SetConfig(config));
  reply.set_config_update_result(commands::Output::CONFIG_UPDATE_SUCCESS);
  SetMockOutput(reply);
  EXPECT_TRUE(client_->SetConfig(config));
  reply.set_error_code(commands::Output::SESSION_FAILURE);
  SetMockOutput(reply);
  EXPECT_FALSE(client_->SetConfig(config));
}

TEST_F(ClientTest, CompareAndSetConfigRequiresExplicitAcknowledgement) {
  ASSERT_TRUE(SetupConnection(0));
  config::Config expected;
  config::Config pending;
  pending.set_use_emoji_conversion(true);
  config::Config committed;
  committed.set_verbose_level(42);
  commands::Output reply;
  reply.set_id(0);
  *reply.mutable_config() = pending;
  reply.mutable_config()->mutable_general_config()->set_last_modified_time(123);
  SetMockOutput(reply);
  EXPECT_EQ(client_->CompareAndSetConfig(expected, pending, &committed),
            commands::Output::CONFIG_UPDATE_UNKNOWN);
  EXPECT_EQ(committed.verbose_level(), 42);
  reply.set_config_update_result(commands::Output::CONFIG_UPDATE_FAILED);
  SetMockOutput(reply);
  EXPECT_EQ(client_->CompareAndSetConfig(expected, pending, &committed),
            commands::Output::CONFIG_UPDATE_FAILED);
  EXPECT_EQ(committed.verbose_level(), 42);
  reply.set_config_update_result(commands::Output::CONFIG_UPDATE_CONFLICT);
  SetMockOutput(reply);
  EXPECT_EQ(client_->CompareAndSetConfig(expected, pending, &committed),
            commands::Output::CONFIG_UPDATE_CONFLICT);
  EXPECT_EQ(committed.verbose_level(), 42);
  reply.set_config_update_result(commands::Output::CONFIG_UPDATE_SUCCESS);
  SetMockOutput(reply);
  ASSERT_EQ(client_->CompareAndSetConfig(expected, pending, &committed),
            commands::Output::CONFIG_UPDATE_SUCCESS);
  EXPECT_EQ(committed.SerializeAsString(), reply.config().SerializeAsString());
  commands::Input generated;
  GetGeneratedInput(&generated);
  EXPECT_EQ(generated.type(), commands::Input::COMPARE_AND_SET_CONFIG);
  ASSERT_TRUE(generated.has_expected_config());
  EXPECT_EQ(generated.expected_config().SerializeAsString(),
            expected.SerializeAsString());
  EXPECT_EQ(generated.config().SerializeAsString(), pending.SerializeAsString());
  reply.clear_config();
  SetMockOutput(reply);
  EXPECT_EQ(client_->CompareAndSetConfig(expected, pending, &committed),
            commands::Output::CONFIG_UPDATE_UNKNOWN);
}

TEST_F(ClientTest, ConfirmedSettingsActionsUseDedicatedCommands) {
  ASSERT_TRUE(SetupConnection(0));
  config::Config expected, requested, committed;
  commands::Input generated;
  commands::Output missing_reply;
  missing_reply.set_id(0);
  SetMockOutput(missing_reply);
  EXPECT_EQ(client_->CompareAndSetConfig(expected, requested, &committed, true),
            commands::Output::CONFIG_UPDATE_UNKNOWN);
  GetGeneratedInput(&generated);
  EXPECT_EQ(generated.type(), commands::Input::MIGRATE_HISTORY_CONFIG);
  EXPECT_EQ(client_->CompareAndSetConfig(expected, requested, &committed,
                                         false, true),
            commands::Output::CONFIG_UPDATE_UNKNOWN);
  GetGeneratedInput(&generated);
  EXPECT_EQ(generated.type(), commands::Input::RECOVER_CONFIG);
}

TEST_F(ClientTest, GetConfig) {
  const int mock_id = 0;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.mutable_config()->set_verbose_level(2);
  mock_output.mutable_config()->set_incognito_mode(true);
  SetMockOutput(mock_output);

  config::Config config;
  EXPECT_TRUE(client_->GetConfig(&config));

  EXPECT_EQ(config.verbose_level(), 2);
  EXPECT_EQ(config.incognito_mode(), true);
}

TEST_F(ClientTest, DictionaryCostLookupFailureClearsOldResults) {
  commands::DictionaryCostLookupResult result;
  result.add_entries()->set_value("stale");
  EXPECT_FALSE(client_->LookupDictionaryCostEntries("", 1, &result));
  EXPECT_EQ(result.entries_size(), 0);

  result.add_entries()->set_value("stale");
  EXPECT_FALSE(client_->LookupDictionaryCostEntries(
      std::string("\xC0\xAF", 2), 1, &result));
  EXPECT_EQ(result.entries_size(), 0);

  result.add_entries()->set_value("stale");
  EXPECT_FALSE(client_->LookupDictionaryCostEntries(
      std::string(301, 'a'), 1, &result));
  EXPECT_EQ(result.entries_size(), 0);

  result.add_entries()->set_value("stale");
  EXPECT_FALSE(client_->LookupDictionaryCostEntries("きょうと", 0, &result));
  EXPECT_EQ(result.entries_size(), 0);
  EXPECT_FALSE(client_->LookupDictionaryCostEntries("きょうと", 1, nullptr));
}

TEST_F(ClientTest, DictionaryCostLookupAcceptsValidBoundedResponse) {
  const int mock_id = 123;
  ASSERT_TRUE(SetupConnection(mock_id));
  commands::Output mock_output;
  mock_output.set_id(mock_id);
  auto* entry = mock_output.mutable_dictionary_cost_lookup_result()
                    ->add_entries();
  entry->set_source(commands::DictionaryCostEntry::SYSTEM);
  entry->set_reading("きょうと");
  entry->set_value("京都");
  entry->set_cost(4000);
  SetMockOutput(mock_output);

  commands::DictionaryCostLookupResult result;
  ASSERT_TRUE(client_->LookupDictionaryCostEntries("きょうと", 1, &result));
  ASSERT_EQ(result.entries_size(), 1);
  EXPECT_EQ(result.entries(0).value(), "京都");
  EXPECT_EQ(result.entries(0).cost(), 4000);
  commands::Input generated;
  GetGeneratedInput(&generated);
  EXPECT_EQ(generated.type(), commands::Input::LOOKUP_DICTIONARY_COST_ENTRIES);
  EXPECT_EQ(generated.dictionary_cost_lookup_request().reading(), "きょうと");
  EXPECT_EQ(
      generated.dictionary_cost_lookup_request().max_entries_per_source(), 1);

  // Simulate a missing reply payload and verify stale results are discarded.
  mock_output.clear_dictionary_cost_lookup_result();
  SetMockOutput(mock_output);
  EXPECT_FALSE(client_->LookupDictionaryCostEntries("きょうと", 1, &result));
  EXPECT_EQ(result.entries_size(), 0);
}

TEST_F(ClientTest, DictionaryCostLookupRejectsOversizedResponse) {
  const int mock_id = 123;
  ASSERT_TRUE(SetupConnection(mock_id));
  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.mutable_dictionary_cost_lookup_result()
      ->add_entries()
      ->set_value(std::string(300 * 1024, 'x'));
  SetMockOutput(mock_output);

  commands::DictionaryCostLookupResult result;
  result.add_entries()->set_value("stale");
  EXPECT_FALSE(client_->LookupDictionaryCostEntries("きょうと", 1, &result));
  EXPECT_EQ(result.entries_size(), 0);
}

TEST_F(ClientTest, EnableCascadingWindow) {
  const int mock_id = 0;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  SetMockOutput(mock_output);
  EXPECT_TRUE(client_->EnsureConnection());

  client_->NoOperation();
  commands::Input input;
  GetGeneratedInput(&input);
  EXPECT_FALSE(input.has_config());

  client_->EnableCascadingWindow(false);
  client_->NoOperation();
  GetGeneratedInput(&input);
  ASSERT_TRUE(input.has_config());
  ASSERT_TRUE(input.config().has_use_cascading_window());
  EXPECT_FALSE(input.config().use_cascading_window());

  client_->EnableCascadingWindow(true);
  client_->NoOperation();
  GetGeneratedInput(&input);
  ASSERT_TRUE(input.has_config());
  ASSERT_TRUE(input.config().has_use_cascading_window());
  EXPECT_TRUE(input.config().use_cascading_window());

  client_->NoOperation();
  GetGeneratedInput(&input);
  ASSERT_TRUE(input.has_config());
  EXPECT_TRUE(input.config().has_use_cascading_window());
}

TEST_F(ClientTest, VersionMismatch) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::KeyEvent key_event;
  key_event.set_special_key(commands::KeyEvent::ENTER);

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  SetMockOutput(mock_output);

  // Suddenly, connects to a different server
  client_factory_->SetServerProtocolVersion(IPC_PROTOCOL_VERSION + 1);
  commands::Output output;
  EXPECT_FALSE(client_->SendKey(key_event, &output));
  EXPECT_FALSE(client_->EnsureConnection());
  EXPECT_EQ(1, server_launcher_->error_count(
                   ServerLauncherInterface::SERVER_VERSION_MISMATCH));
}

TEST_F(ClientTest, ProtocolUpdate) {
  server_launcher_->set_start_server_result(true);

  const int mock_id = 0;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  SetMockOutput(mock_output);
  EXPECT_TRUE(client_->EnsureConnection());

  server_launcher_->set_force_terminate_server_called(false);
  server_launcher_->set_force_terminate_server_result(true);
  server_launcher_->set_start_server_called(false);

  // Now connecting to an old server
  client_factory_->SetServerProtocolVersion(IPC_PROTOCOL_VERSION - 1);
  // after start server, protocol version becomes the same
  server_launcher_->set_server_protocol_version(IPC_PROTOCOL_VERSION);

  EXPECT_TRUE(client_->EnsureSession());
  EXPECT_TRUE(server_launcher_->start_server_called());
  EXPECT_TRUE(server_launcher_->force_terminate_server_called());
}

TEST_F(ClientTest, ProtocolUpdateFailSameBinary) {
  server_launcher_->set_start_server_result(true);

  const int mock_id = 0;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  SetMockOutput(mock_output);
  EXPECT_TRUE(client_->EnsureConnection());

  server_launcher_->set_force_terminate_server_called(false);
  server_launcher_->set_force_terminate_server_result(true);
  server_launcher_->set_start_server_called(false);

  EXPECT_FALSE(server_launcher_->start_server_called());

  // version is updated after restart the server
  client_factory_->SetServerProtocolVersion(IPC_PROTOCOL_VERSION - 1);
  // even after server reboot, protocol version is old
  server_launcher_->set_server_protocol_version(IPC_PROTOCOL_VERSION - 1);
  server_launcher_->set_mock_after_start_server(mock_output);
  EXPECT_FALSE(client_->EnsureSession());
  EXPECT_TRUE(server_launcher_->start_server_called());
  EXPECT_TRUE(server_launcher_->force_terminate_server_called());
  EXPECT_FALSE(client_->EnsureConnection());
  EXPECT_EQ(1, server_launcher_->error_count(
                   ServerLauncherInterface::SERVER_BROKEN_MESSAGE));
}

TEST_F(ClientTest, ProtocolUpdateFailOnTerminate) {
  server_launcher_->set_start_server_result(true);

  const int mock_id = 0;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  SetMockOutput(mock_output);
  EXPECT_TRUE(client_->EnsureConnection());

  server_launcher_->set_force_terminate_server_called(false);
  server_launcher_->set_force_terminate_server_result(false);
  server_launcher_->set_start_server_called(false);

  EXPECT_FALSE(server_launcher_->start_server_called());

  // version is updated after restart the server
  client_factory_->SetServerProtocolVersion(IPC_PROTOCOL_VERSION - 1);
  // even after server reboot, protocol version is old
  server_launcher_->set_server_protocol_version(IPC_PROTOCOL_VERSION);
  server_launcher_->set_mock_after_start_server(mock_output);
  EXPECT_FALSE(client_->EnsureSession());
  EXPECT_FALSE(server_launcher_->start_server_called());
  EXPECT_TRUE(server_launcher_->force_terminate_server_called());
  EXPECT_FALSE(client_->EnsureConnection());
  EXPECT_EQ(1, server_launcher_->error_count(
                   ServerLauncherInterface::SERVER_BROKEN_MESSAGE));
}

TEST_F(ClientTest, ServerUpdate) {
  SetupProductVersion(-1);  // old version
  server_launcher_->set_start_server_result(true);

  const int mock_id = 0;
  EXPECT_TRUE(SetupConnection(mock_id));

  LOG(ERROR) << Version::GetMozcVersion();

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  SetMockOutput(mock_output);
  EXPECT_TRUE(client_->EnsureConnection());

  server_launcher_->set_start_server_called(false);
  EXPECT_FALSE(server_launcher_->start_server_called());

  // version is updated after restart the server
  server_launcher_->set_product_version_after_start_server(
      Version::GetMozcVersion());
  EXPECT_TRUE(client_->EnsureSession());
  EXPECT_TRUE(server_launcher_->start_server_called());
}

TEST_F(ClientTest, ServerUpdateToNewer) {
  SetupProductVersion(1);  // new version
  server_launcher_->set_start_server_result(true);

  const int mock_id = 0;
  EXPECT_TRUE(SetupConnection(mock_id));

  LOG(ERROR) << Version::GetMozcVersion();

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  SetMockOutput(mock_output);
  EXPECT_TRUE(client_->EnsureConnection());
  server_launcher_->set_start_server_called(false);
  EXPECT_TRUE(client_->EnsureSession());
  EXPECT_FALSE(server_launcher_->start_server_called());
}

TEST_F(ClientTest, ServerUpdateFail) {
  SetupProductVersion(-1);  // old
  server_launcher_->set_start_server_result(true);

  const int mock_id = 0;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  SetMockOutput(mock_output);
  EXPECT_TRUE(client_->EnsureConnection());

  server_launcher_->set_start_server_called(false);
  EXPECT_FALSE(server_launcher_->start_server_called());

  // version is not updated after restart the server
  server_launcher_->set_mock_after_start_server(mock_output);
  EXPECT_FALSE(client_->EnsureSession());
  EXPECT_TRUE(server_launcher_->start_server_called());
  EXPECT_FALSE(client_->EnsureConnection());
  EXPECT_EQ(1, server_launcher_->error_count(
                   ServerLauncherInterface::SERVER_BROKEN_MESSAGE));
}

TEST_F(ClientTest, TranslateProtoBufToMozcToolArgTest) {
  commands::Output output;
  std::string mode = "";

  // If no value is set, we expect to return false
  EXPECT_FALSE(client::Client::TranslateProtoBufToMozcToolArg(output, &mode));
  EXPECT_EQ(mode, "");

  // If NO_TOOL is set, we  expect to return false
  output.set_launch_tool_mode(commands::Output::NO_TOOL);
  EXPECT_FALSE(client::Client::TranslateProtoBufToMozcToolArg(output, &mode));
  EXPECT_EQ(mode, "");

  output.set_launch_tool_mode(commands::Output::CONFIG_DIALOG);
  EXPECT_TRUE(client::Client::TranslateProtoBufToMozcToolArg(output, &mode));
  EXPECT_EQ(mode, "config_dialog");

  output.set_launch_tool_mode(commands::Output::DICTIONARY_TOOL);
  EXPECT_TRUE(client::Client::TranslateProtoBufToMozcToolArg(output, &mode));
  EXPECT_EQ(mode, "dictionary_tool");

  output.set_launch_tool_mode(commands::Output::WORD_REGISTER_DIALOG);
  EXPECT_TRUE(client::Client::TranslateProtoBufToMozcToolArg(output, &mode));
  EXPECT_EQ(mode, "word_register_dialog");
}

TEST_F(ClientTest, DefaultRequestHasRenderableCharacterGroupsTest) {
  const int mock_id = 1;
  EXPECT_TRUE(SetupConnection(mock_id));
  EXPECT_TRUE(client_->EnsureSession());

  commands::Input input;
  GetGeneratedInput(&input);
  EXPECT_TRUE(input.has_request());
  EXPECT_EQ(input.request().additional_renderable_character_groups_size(),
            CharacterRenderability::GetSupportedGroups().size());
}

TEST_F(ClientTest, InitRequestForSvsJapaneseTest) {
  const int mock_id = 1;
  EXPECT_TRUE(SetupConnection(mock_id));

  client_->InitRequestForSvsJapanese(true);
  EXPECT_TRUE(client_->EnsureSession());

  commands::Input input;
  GetGeneratedInput(&input);
  EXPECT_TRUE(input.has_request());
  EXPECT_TRUE(
      input.request().decoder_experiment_params().variation_character_types() &
      commands::DecoderExperimentParams::SVS_JAPANESE);
}

TEST_F(ClientTest, NoInitRequestForSvsJapaneseTest) {
  const int mock_id = 1;
  EXPECT_TRUE(SetupConnection(mock_id));

  client_->InitRequestForSvsJapanese(false);
  EXPECT_TRUE(client_->EnsureSession());

  commands::Input input;
  GetGeneratedInput(&input);
  EXPECT_TRUE(input.has_request());
  EXPECT_FALSE(
      input.request().decoder_experiment_params().variation_character_types() &
      commands::DecoderExperimentParams::SVS_JAPANESE);
}

class SessionPlaybackTestServerLauncher : public ServerLauncherInterface {
 public:
  explicit SessionPlaybackTestServerLauncher(IPCClientFactoryMock* factory)
      : factory_(factory),
        start_server_result_(false),
        start_server_called_(false),
        force_terminate_server_result_(false),
        force_terminate_server_called_(false),
        server_protocol_version_(IPC_PROTOCOL_VERSION) {}

  virtual void Ready() {}
  virtual void Wait() {}
  virtual void Error() {}

  bool StartServer(ClientInterface* client) override {
    if (!response_.empty()) {
      factory_->SetMockResponse(response_);
    }
    if (!product_version_after_start_server_.empty()) {
      factory_->SetServerProductVersion(product_version_after_start_server_);
    }
    factory_->SetServerProtocolVersion(server_protocol_version_);
    start_server_called_ = true;
    return start_server_result_;
  }

  bool ForceTerminateServer(const absl::string_view name) override {
    force_terminate_server_called_ = true;
    return force_terminate_server_result_;
  }

  bool WaitServer(uint32_t pid) override { return true; }

  void OnFatal(ServerLauncherInterface::ServerErrorType type) override {}

  void set_suppress_error_dialog(bool suppress) override {}

  void set_start_server_result(const bool result) {
    start_server_result_ = result;
  }

  std::string server_program() const override { return ""; }

 private:
  IPCClientFactoryMock* factory_;
  bool start_server_result_;
  bool start_server_called_;
  bool force_terminate_server_result_;
  bool force_terminate_server_called_;
  uint32_t server_protocol_version_;
  std::string response_;
  std::string product_version_after_start_server_;
  absl::flat_hash_map<int, int> error_map_;
};

class SessionPlaybackTest : public testing::TestWithTempUserProfile {
 protected:
  void SetUp() override {
    ipc_client_factory_ = std::make_unique<IPCClientFactoryMock>();
    ipc_client_ = ipc_client_factory_->NewClient("");
    client_ = std::make_unique<Client>();
    client_->SetIPCClientFactory(ipc_client_factory_.get());
    auto server_launcher = std::make_unique<SessionPlaybackTestServerLauncher>(
        ipc_client_factory_.get());
    server_launcher_ = server_launcher.get();
    client_->SetServerLauncher(std::move(server_launcher));
  }

  void TearDown() override {
    client_.reset();
    ipc_client_factory_.reset();
  }

  bool SetupConnection(const int id) {
    ipc_client_factory_->SetConnection(true);
    ipc_client_factory_->SetResult(true);
    ipc_client_factory_->SetServerProductVersion(Version::GetMozcVersion());
    server_launcher_->set_start_server_result(true);

    // TODO(komatsu): Due to the limitation of the testing mock,
    // EnsureConnection should be explicitly called before calling
    // SendKey.  Fix the testing mock.
    commands::Output mock_output;
    mock_output.set_id(id);
    SetMockOutput(mock_output);
    return client_->EnsureConnection();
  }

  void SetMockOutput(const commands::Output& mock_output) {
    std::string response;
    mock_output.SerializeToString(&response);
    ipc_client_factory_->SetMockResponse(response);
  }

  ClientTestPeer client_peer() { return ClientTestPeer(*client_); }

  static commands::Output Reading(uint64_t id) {
    commands::Output output;
    output.set_id(id);
    output.set_consumed(true);
    auto* preedit = output.mutable_preedit();
    preedit->set_cursor(1);
    auto* segment = preedit->add_segment();
    segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
    segment->set_value_length(1);
    segment->set_key("い");
    segment->set_value("い");
    return output;
  }

  std::unique_ptr<IPCClientFactoryMock> ipc_client_factory_;
  std::unique_ptr<IPCClientInterface> ipc_client_;
  std::unique_ptr<Client> client_;
  SessionPlaybackTestServerLauncher* server_launcher_;
};

TEST_F(SessionPlaybackTest, UndoPreviewAndDeclinedUndoAreNotReplayed) {
  ASSERT_TRUE(SetupConnection(123));
  commands::Output reply;
  reply.set_id(123);
  reply.set_consumed(true);
  commands::SessionCommand command;
  command.set_undo_id(42);
  commands::Output output;
  for (auto type : {commands::SessionCommand::PREPARE_UNDO,
                    commands::SessionCommand::UNDO}) {
    command.set_type(type);
    SetMockOutput(reply);
    ASSERT_TRUE(client_->SendCommand(command, &output));
  }
  std::vector<commands::Input> history;
  client_peer().GetHistoryInputs(&history);
  EXPECT_TRUE(history.empty());
}

TEST_F(SessionPlaybackTest, ReplayOnlyTheKeyThatStartedTheNewComposition) {
  ASSERT_TRUE(SetupConnection(123));
  commands::KeyEvent key;
  key.set_key_code('i');
  commands::Output output;
  for (const bool starts_new : {false, true}) {
    auto reply = Reading(123);
    reply.set_replay_settings(73);
    reply.mutable_result()->set_type(commands::Result::STRING);
    reply.mutable_result()->set_value("きょうは");
    if (starts_new) reply.set_replay_key_after_commit(true);
    SetMockOutput(reply);
    ASSERT_TRUE(client_->SendKey(key, &output));
    std::vector<commands::Input> history;
    client_peer().GetHistoryInputs(&history);
    if (starts_new) {
      ASSERT_EQ(history.size(), 1);
      EXPECT_EQ(history.front().key().key_code(), 'i');
      EXPECT_EQ(history.front().expected_replay_settings(), 73);
    } else {
      // The remaining text after a partial commit predates this key.
      EXPECT_TRUE(history.empty());
    }
  }
}

TEST_F(SessionPlaybackTest, UndoRestoresTheInputsBeforeACandidateCommit) {
  ASSERT_TRUE(SetupConnection(123));
  commands::KeyEvent key;
  key.set_key_code('i');
  commands::Output output;
  auto original = Reading(123);
  original.set_replay_settings(41);
  SetMockOutput(original);
  ASSERT_TRUE(client_->SendKey(key, &output));
  key.set_special_key(commands::KeyEvent::SPACE);
  key.clear_key_code();
  ASSERT_TRUE(client_->SendKey(key, &output));

  commands::Output commit;
  commit.set_id(123);
  commit.set_consumed(true);
  commit.mutable_result()->set_type(commands::Result::STRING);
  commit.mutable_result()->set_value("胃");
  commit.mutable_result()->set_undo_id(42);
  SetMockOutput(commit);
  commands::SessionCommand command;
  command.set_type(commands::SessionCommand::SUBMIT_CANDIDATE);
  ASSERT_TRUE(client_->SendCommand(command, &output));
  std::vector<commands::Input> history;
  client_peer().GetHistoryInputs(&history);
  EXPECT_TRUE(history.empty());

  auto undo = Reading(123);
  undo.mutable_deletion_range()->set_offset(-1);
  undo.mutable_deletion_range()->set_length(1);
  undo.set_undo_restored_reading(true);
  SetMockOutput(undo);
  command.set_undo_id(42);
  command.set_type(commands::SessionCommand::PREPARE_UNDO);
  ASSERT_TRUE(client_->SendCommand(command, &output));
  client_peer().GetHistoryInputs(&history);
  EXPECT_TRUE(history.empty());
  command.set_type(commands::SessionCommand::UNDO);
  ASSERT_TRUE(client_->SendCommand(command, &output));
  client_peer().GetHistoryInputs(&history);
  ASSERT_EQ(history.size(), 3);
  EXPECT_EQ(history[0].key().key_code(), 'i');
  EXPECT_EQ(history[1].key().special_key(), commands::KeyEvent::SPACE);
  // A step of its own ends the replay as Undo left the edit.
  EXPECT_EQ(history[2].command().type(),
            commands::SessionCommand::RESTORE_UNDONE_EDIT);
  std::string reading;
  for (const auto& segment : undo.preedit().segment()) {
    reading += segment.value();
  }
  EXPECT_FALSE(reading.empty());
  EXPECT_EQ(history[2].command().restore_reading(), reading);
  EXPECT_EQ(history[2].expected_replay_settings(), 41);
}

// Only the last commit's keys are kept. Undo of the one before it, or of one
// typed with too many keys to replay, still shows its reading, and a lost
// connection then ends the edit instead of restoring another text.
TEST_F(SessionPlaybackTest, UndoWithoutItsWholeHistoryIsNeverReplayed) {
  uint64_t id = 200;
  commands::KeyEvent key;
  key.set_key_code('i');
  commands::Output output;
  struct Case {
    int keys;
    bool of_last_commit;
    bool replayed;
  };
  // The step Undo adds counts too: 510 keys are the most.
  for (const Case& c : {Case{1, true, true}, Case{1, false, false},
                        Case{510, true, true}, Case{511, true, false},
                        Case{512, true, false}, Case{600, true, false}}) {
    SCOPED_TRACE(::testing::Message() << c.keys << "/" << c.of_last_commit);
    ASSERT_TRUE(SetupConnection(++id));
    auto typed = Reading(id);
    typed.set_replay_settings(41);
    SetMockOutput(typed);
    for (int i = 0; i < c.keys; ++i) ASSERT_TRUE(client_->SendKey(key, &output));

    commands::Output commit;
    commit.set_id(id);
    commit.set_consumed(true);
    commit.mutable_result()->set_type(commands::Result::STRING);
    commit.mutable_result()->set_value("胃");
    commit.mutable_result()->set_undo_id(42);
    SetMockOutput(commit);
    commands::KeyEvent enter;
    enter.set_special_key(commands::KeyEvent::ENTER);
    ASSERT_TRUE(client_->SendKey(enter, &output));

    auto undone = Reading(id);
    undone.set_replay_settings(41);
    undone.mutable_deletion_range()->set_offset(-1);
    undone.mutable_deletion_range()->set_length(1);
    undone.set_undo_restored_reading(true);
    SetMockOutput(undone);
    commands::SessionCommand undo;
    undo.set_type(commands::SessionCommand::UNDO);
    undo.set_undo_id(c.of_last_commit ? 42 : 41);
    ASSERT_TRUE(client_->SendCommand(undo, &output));
    ASSERT_TRUE(output.has_preedit());

    // The mock answers every replayed input as the session would.
    auto restored = Reading(++id);
    restored.set_replay_settings(41);
    SetMockOutput(restored);
    EXPECT_EQ(client_->SendKey(key, &output), c.replayed);
    if (!c.replayed) {
      EXPECT_EQ(output.error_code(), commands::Output::RESTORE_FAILED);
    }
    EXPECT_FALSE(output.has_result());
    client_ = nullptr;
    SetUp();
  }
}

TEST_F(SessionPlaybackTest, ReplayMismatchProtectsTheMarkAndAllowsNewInput) {
  ASSERT_TRUE(SetupConnection(123));
  commands::KeyEvent key;
  key.set_key_code('i');
  commands::Output output;
  uint64_t id = 123;
  enum Difference { kText, kReading, kCursor, kMissing, kSettings };
  for (const auto difference : {kText, kReading, kCursor, kMissing, kSettings}) {
    SCOPED_TRACE(difference);
    auto original = Reading(id);
    original.set_replay_settings(41);
    SetMockOutput(original);
    ASSERT_TRUE(client_->SendKey(key, &output));
    ASSERT_EQ(output.preedit().segment(0).value(), "い");
    auto changed = Reading(++id);
    changed.set_replay_settings(41);
    auto* preedit = changed.mutable_preedit();
    switch (difference) {
      case kText:
        preedit->mutable_segment(0)->set_value("胃");
        break;
      case kReading:
        preedit->mutable_segment(0)->set_key("いち");
        break;
      case kCursor:
        preedit->set_cursor(0);
        break;
      case kMissing:
        changed.clear_preedit();
        break;
      case kSettings:
        changed.set_replay_settings(42);
        break;
    }
    SetMockOutput(changed);
    EXPECT_FALSE(client_->SendKey(key, &output));
    EXPECT_EQ(output.error_code(), commands::Output::RESTORE_FAILED);
    EXPECT_FALSE(output.has_preedit());
    EXPECT_FALSE(output.has_result());
    commands::Input last;
    ASSERT_TRUE(last.ParseFromString(ipc_client_factory_->GetGeneratedRequest()));
    EXPECT_EQ(last.type(), commands::Input::DELETE_SESSION);
  }
}

TEST_F(SessionPlaybackTest, PassThroughCommitEndsPasswordPlayback) {
  ASSERT_TRUE(SetupConnection(123));
  commands::Context password;
  password.set_input_field_type(commands::Context::PASSWORD);
  commands::KeyEvent key;
  key.set_key_code('i');
  commands::Output output;
  SetMockOutput(Reading(123));
  ASSERT_TRUE(client_->SendKeyWithContext(key, password, &output));

  commands::Output commit;
  commit.set_id(123);
  commit.set_consumed(false);
  commit.mutable_result()->set_type(commands::Result::STRING);
  commit.mutable_result()->set_value("い");
  SetMockOutput(commit);
  commands::KeyEvent escape;
  escape.set_special_key(commands::KeyEvent::ESCAPE);
  ASSERT_TRUE(client_->SendKeyWithContext(escape, password, &output));
  std::vector<commands::Input> history;
  client_peer().GetHistoryInputs(&history);
  EXPECT_TRUE(history.empty());

  // A new session no longer needs to reproduce the password's preedit.
  SetMockOutput(Reading(124));
  ASSERT_TRUE(client_->SendKey(key, &output));
  EXPECT_EQ(output.id(), 124);
}

TEST_F(SessionPlaybackTest, ProtectedInputIsNotKeptAfterCommit) {
  ASSERT_TRUE(SetupConnection(123));
  commands::KeyEvent key;
  key.set_key_code('i');
  commands::Output output;
  commands::Output commit;
  commit.set_id(123);
  commit.set_consumed(true);
  commit.mutable_result()->set_type(commands::Result::STRING);
  commit.mutable_result()->set_value("い");
  commit.mutable_result()->set_undo_id(42);
  auto undo = Reading(123);
  undo.mutable_deletion_range()->set_offset(-1);
  undo.mutable_deletion_range()->set_length(1);
  for (const bool incognito : {false, true}) {
    SCOPED_TRACE(incognito);
    auto original = Reading(123);
    commands::Context context;
    if (incognito) {
      original.set_private_input(true);
    } else {
      context.set_input_field_type(commands::Context::PASSWORD);
    }
    SetMockOutput(original);
    ASSERT_TRUE(client_->SendKeyWithContext(key, context, &output));
    // The setting can change or the context be omitted before commit.
    SetMockOutput(commit);
    commands::SessionCommand command;
    command.set_type(commands::SessionCommand::SUBMIT_CANDIDATE);
    ASSERT_TRUE(client_->SendCommand(command, &output));
    SetMockOutput(undo);
    command.set_type(commands::SessionCommand::UNDO);
    command.set_undo_id(42);
    ASSERT_TRUE(client_->SendCommand(command, &output));
    std::vector<commands::Input> history;
    client_peer().GetHistoryInputs(&history);
    EXPECT_TRUE(history.empty());
  }
}

TEST_F(SessionPlaybackTest,
       ReconnectRestoresTheHostDeclarationWithoutReplayingACommit) {
  ASSERT_TRUE(SetupConnection(123));
  commands::KeyEvent key;
  key.set_key_code('i');
  commands::SessionCommand submit;
  submit.set_type(commands::SessionCommand::SUBMIT);
  commands::Output output;
  commands::Output committed;
  committed.set_consumed(true);
  committed.mutable_result()->set_type(commands::Result::STRING);
  committed.mutable_result()->set_value("い");
  commands::Context no_learning;
  no_learning.set_is_private_input(true);
  commands::Context allow_learning;
  allow_learning.set_is_private_input(false);
  commands::Input sent;
  uint64_t id = 123;

  const auto check_after_commit = [&](const commands::Context& declaration,
                                      bool private_reply, bool owner_changed,
                                      bool expect_private) {
    committed.set_id(id);
    committed.set_private_input(private_reply);
    SetMockOutput(committed);
    ASSERT_TRUE(client_->SendCommandWithContext(submit, declaration, &output));
    std::vector<commands::Input> history;
    client_peer().GetHistoryInputs(&history);
    ASSERT_TRUE(history.empty());
    if (owner_changed) {
      client_->NotifyInputOwnerChanged();
      commands::SessionCommand reset;
      reset.set_type(commands::SessionCommand::RESET_CONTEXT);
      commands::Output reset_reply;
      reset_reply.set_id(id);
      SetMockOutput(reset_reply);
      ASSERT_TRUE(client_->SendCommand(reset, &output));
    }
    SetMockOutput(Reading(++id));
    ASSERT_TRUE(client_->SendKey(key, &output));
    ASSERT_EQ(output.id(), id);
    ASSERT_TRUE(
        sent.ParseFromString(ipc_client_factory_->GetGeneratedRequest()));
    EXPECT_EQ(sent.type(), commands::Input::SEND_KEY);
    EXPECT_EQ(sent.context().has_is_private_input(), expect_private);
    EXPECT_EQ(sent.context().is_private_input(), expect_private);
  };

  // No raw records survive this commit. An incognito output by itself
  // cannot create the host declaration; an explicit true can.
  check_after_commit(commands::Context::default_instance(), true, false, false);
  check_after_commit(no_learning, true, false, true);
  check_after_commit(allow_learning, true, false, false);
  check_after_commit(no_learning, true, true, false);
}

// b/2797557
TEST_F(SessionPlaybackTest, PushAndResetHistoryWithNoModeTest) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::KeyEvent key_event;
  key_event.set_special_key(commands::KeyEvent::ENTER);

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  SetMockOutput(mock_output);

  commands::Output output;
  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  std::vector<commands::Input> history;
  client_peer().GetHistoryInputs(&history);
  EXPECT_EQ(history.size(), 1);

  mock_output.Clear();
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  mock_output.mutable_result()->set_type(commands::Result::STRING);
  mock_output.mutable_result()->set_value("output");
  EXPECT_FALSE(mock_output.has_mode());
  SetMockOutput(mock_output);
  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  // history should be reset.
  client_peer().GetHistoryInputs(&history);
  EXPECT_EQ(history.size(), 0);
}

// b/2797557
TEST_F(SessionPlaybackTest, PushAndResetHistoryWithModeTest) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::KeyEvent key_event;
  key_event.set_special_key(commands::KeyEvent::ENTER);
  key_event.set_mode(commands::HIRAGANA);
  key_event.set_activated(true);

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  mock_output.set_mode(commands::HIRAGANA);
  SetMockOutput(mock_output);

  commands::Output output;
  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());
  EXPECT_TRUE(output.has_mode());
  EXPECT_EQ(output.mode(), commands::HIRAGANA);

  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());
  EXPECT_TRUE(output.has_mode());
  EXPECT_EQ(output.mode(), commands::HIRAGANA);

  std::vector<commands::Input> history;
  client_peer().GetHistoryInputs(&history);
  EXPECT_EQ(history.size(), 2);

  mock_output.Clear();
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  mock_output.mutable_result()->set_type(commands::Result::STRING);
  mock_output.mutable_result()->set_value("output");
  SetMockOutput(mock_output);
  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());
  client_peer().GetHistoryInputs(&history);
#ifdef __APPLE__
  // Restore the mode without interpreting a key using the new keymap.
  ASSERT_EQ(history.size(), 1);
  EXPECT_EQ(history[0].type(), commands::Input::SEND_COMMAND);
  EXPECT_EQ(history[0].command().type(), commands::SessionCommand::TURN_ON_IME);
  EXPECT_EQ(history[0].command().composition_mode(), commands::HIRAGANA);
#else   // __APPLE__
  // history is reset, but initializer is not required.
  EXPECT_EQ(history.size(), 0);
#endif  // __APPLE__
}

// b/2797557
TEST_F(SessionPlaybackTest, PushAndResetHistoryWithDirectTest) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::KeyEvent key_event;
  key_event.set_special_key(commands::KeyEvent::ENTER);

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  mock_output.set_mode(commands::DIRECT);
  SetMockOutput(mock_output);

  commands::Output output;
  // Send key twice
  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());
  EXPECT_TRUE(output.has_mode());
  EXPECT_EQ(output.mode(), commands::DIRECT);

  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());
  EXPECT_TRUE(output.has_mode());
  EXPECT_EQ(output.mode(), commands::DIRECT);

  std::vector<commands::Input> history;
  client_peer().GetHistoryInputs(&history);
  EXPECT_EQ(history.size(), 2);

  mock_output.Clear();
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  mock_output.mutable_result()->set_type(commands::Result::STRING);
  mock_output.mutable_result()->set_value("output");
  SetMockOutput(mock_output);
  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  // history is reset, and initializer should not be added.
  client_peer().GetHistoryInputs(&history);
  EXPECT_EQ(history.size(), 0);
}

TEST_F(SessionPlaybackTest, PlaybackHistoryTest) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::KeyEvent key_event;
  key_event.set_special_key(commands::KeyEvent::ENTER);

  // On Windows, mode initializer should be added if the output contains mode.
  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  SetMockOutput(mock_output);

  commands::Output output;
  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  std::vector<commands::Input> history;
  client_peer().GetHistoryInputs(&history);
  EXPECT_EQ(history.size(), 2);

  // Invalid id
  const int new_id = 456;
  mock_output.set_id(new_id);
  SetMockOutput(mock_output);
  EXPECT_TRUE(client_->SendKey(key_event, &output));

  // Diagnostics in debug builds must also leave a second recovery possible.
  client_peer().GetHistoryInputs(&history);
  EXPECT_EQ(history.size(), 3);
}

namespace {

// The first send gets a different session ID. Accept session creation and all
// replayed inputs, failing only the original key retried on the new session.
class RetryFailureFactory : public IPCClientFactoryMock {
 public:
  static constexpr uint64_t kNewId = 456;
  static constexpr char kRetryKey[] = "RetryKeyMarker";

  using IPCClientFactoryMock::NewClient;
  std::unique_ptr<IPCClientInterface> NewClient(absl::string_view,
                                                absl::string_view) override {
    return std::make_unique<Connection>(this);
  }

  std::vector<commands::Input> received;

 private:
  class Connection : public IPCClientMock {
   public:
    explicit Connection(RetryFailureFactory* factory)
        : IPCClientMock(factory), factory_(factory) {
      set_connection(true);
      set_server_protocol_version(IPC_PROTOCOL_VERSION);
    }

    bool Call(absl::string_view request, std::string* response,
              absl::Duration) override {
      commands::Input& input = factory_->received.emplace_back();
      if (!input.ParseFromString(request)) {
        return false;
      }
      if (input.id() == kNewId && input.key().key_string() == kRetryKey) {
        return false;
      }
      commands::Output output;
      output.set_id(kNewId);
      output.set_consumed(true);
      return output.SerializeToString(response);
    }

   private:
    RetryFailureFactory* factory_;
  };
};

}  // namespace

TEST_F(SessionPlaybackTest, FailedRetryLogsDiagnosticsWithoutInputHistory) {
  constexpr uint64_t kOldId = 123;
  ASSERT_TRUE(SetupConnection(kOldId));
  commands::Output success;
  success.set_id(kOldId);
  success.set_consumed(true);
  SetMockOutput(success);

  commands::Output output;
  commands::Context context;
  context.set_preceding_text("BeforeMarker");
  context.set_following_text("AfterMarker");
  context.set_zenz_preceding_text("LongContextMarker");
  commands::KeyEvent key;
  key.set_key_string("OrdinaryKeyMarker");
  ASSERT_TRUE(client_->SendKeyWithContext(key, context, &output));
  commands::Context secure;
  secure.set_input_field_type(commands::Context::PASSWORD);
  key.set_key_string("ProtectedKeyMarker");
  ASSERT_TRUE(client_->SendKeyWithContext(key, secure, &output));
  commands::SessionCommand candidate;
  candidate.set_type(commands::SessionCommand::SELECT_CANDIDATE);
  candidate.set_text("CandidateMarker");
  candidate.set_pin_reading("ReadingMarker");
  ASSERT_TRUE(client_->SendCommand(candidate, &output));
  commands::SessionCommand composition;
  composition.set_type(commands::SessionCommand::UPDATE_COMPOSITION);
  composition.add_composition_events()->set_composition_string("CompositionMarker");
  ASSERT_TRUE(client_->SendCommand(composition, &output));

  std::vector<commands::Input> history;
  client_peer().GetHistoryInputs(&history);
  ASSERT_EQ(history.size(), 4);
  EXPECT_EQ(history[0].key().key_string(), "OrdinaryKeyMarker");
  EXPECT_EQ(history[0].context().SerializeAsString(), context.SerializeAsString());
  EXPECT_EQ(history[1].key().key_string(), "ProtectedKeyMarker");
  EXPECT_EQ(history[1].context().input_field_type(), commands::Context::PASSWORD);
  EXPECT_EQ(history[2].command().SerializeAsString(), candidate.SerializeAsString());
  EXPECT_EQ(history[3].command().SerializeAsString(), composition.SerializeAsString());
  RetryFailureFactory retry;
  key.set_key_string(RetryFailureFactory::kRetryKey);
  client_->SetIPCClientFactory(&retry);
  const bool sent = client_->SendKey(key, &output);
  client_->SetIPCClientFactory(ipc_client_factory_.get());
  ASSERT_FALSE(sent);

  // The original request, session creation, request setup, replay, then retry.
  const auto& calls = retry.received;
  ASSERT_EQ(calls.size(), history.size() + 4);
  EXPECT_EQ(calls.front().id(), kOldId);
  EXPECT_EQ(calls.front().key().key_string(), RetryFailureFactory::kRetryKey);
  EXPECT_EQ(calls[1].type(), commands::Input::CREATE_SESSION);
  EXPECT_EQ(calls[2].type(), commands::Input::SET_REQUEST);
  for (size_t i = 0; i < history.size(); ++i) {
    history[i].set_id(RetryFailureFactory::kNewId);
    EXPECT_EQ(calls[i + 3].SerializeAsString(), history[i].SerializeAsString());
  }
  EXPECT_EQ(calls.back().id(), RetryFailureFactory::kNewId);
  EXPECT_EQ(calls.back().key().key_string(), RetryFailureFactory::kRetryKey);
  client_peer().GetHistoryInputs(&history);
  EXPECT_TRUE(history.empty());

  const auto log = FileUtil::GetContents(FileUtil::JoinPath(
      SystemUtil::GetUserProfileDirectory(), "query_of_death.log"));
  ASSERT_TRUE(log.ok()) << log.status();
  EXPECT_NE(log->find(absl::StrCat("Version: ", Version::GetMozcVersion())),
            std::string::npos);
  EXPECT_NE(log->find("History count: 4"), std::string::npos);
  EXPECT_NE(log->find("Command type: SEND_KEY"), std::string::npos);
  for (const char* marker : {"OrdinaryKeyMarker", "ProtectedKeyMarker",
                             "BeforeMarker", "AfterMarker", "LongContextMarker",
                             "CandidateMarker", "ReadingMarker", "CompositionMarker",
                             RetryFailureFactory::kRetryKey}) {
    EXPECT_EQ(log->find(marker), std::string::npos) << marker;
  }
}

// b/2797557
TEST_F(SessionPlaybackTest, SetModeInitializerTest) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::KeyEvent key_event;
  key_event.set_special_key(commands::KeyEvent::ENTER);

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  mock_output.set_mode(commands::HIRAGANA);
  SetMockOutput(mock_output);

  commands::Output output;
  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  mock_output.set_mode(commands::DIRECT);
  SetMockOutput(mock_output);

  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());
  EXPECT_TRUE(output.has_mode());
  EXPECT_EQ(output.mode(), commands::DIRECT);

  mock_output.set_mode(commands::FULL_KATAKANA);
  SetMockOutput(mock_output);

  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());
  EXPECT_TRUE(output.has_mode());
  EXPECT_EQ(output.mode(), commands::FULL_KATAKANA);

  std::vector<commands::Input> history;
  client_peer().GetHistoryInputs(&history);
  EXPECT_EQ(history.size(), 3);

  mock_output.Clear();
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  mock_output.mutable_result()->set_type(commands::Result::STRING);
  mock_output.mutable_result()->set_value("output");
  SetMockOutput(mock_output);
  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());
  client_peer().GetHistoryInputs(&history);
#ifdef __APPLE__
  ASSERT_EQ(history.size(), 1);
  EXPECT_EQ(history[0].type(), commands::Input::SEND_COMMAND);
  EXPECT_EQ(history[0].command().type(), commands::SessionCommand::TURN_ON_IME);
  EXPECT_EQ(history[0].command().composition_mode(), commands::FULL_KATAKANA);
#else   // __APPLE__
  // history is reset, but initializer is not required.
  EXPECT_EQ(history.size(), 0);
#endif  // __APPLE__
}

TEST_F(SessionPlaybackTest, ConsumedTest) {
  const int mock_id = 123;
  EXPECT_TRUE(SetupConnection(mock_id));

  commands::KeyEvent key_event;
  key_event.set_special_key(commands::KeyEvent::ENTER);

  commands::Output mock_output;
  mock_output.set_id(mock_id);
  mock_output.set_consumed(true);
  SetMockOutput(mock_output);

  commands::Output output;
  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  std::vector<commands::Input> history;
  client_peer().GetHistoryInputs(&history);
  EXPECT_EQ(history.size(), 2);

  mock_output.set_consumed(false);
  SetMockOutput(mock_output);

  EXPECT_TRUE(client_->SendKey(key_event, &output));
  EXPECT_EQ(output.consumed(), mock_output.consumed());

  // Do not push unconsumed input
  client_peer().GetHistoryInputs(&history);
  EXPECT_EQ(history.size(), 2);
}
}  // namespace client
}  // namespace mozc
