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

// A class handling the IPC connection for the session b/w server and clients.

#ifndef MOZC_CLIENT_CLIENT_H_
#define MOZC_CLIENT_CLIENT_H_

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/functional/function_ref.h"
#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "base/run_level.h"
#include "base/strings/assign.h"
#include "client/client_interface.h"
#include "composer/key_event_util.h"
#include "ipc/ipc.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"

// The obsolete and unmaintained *main.cc files (server_launcher_main.cc and
// ping_server_main.cc, client_performance_test_main.cc,
// client_quality_test_main.cc, client_scenario_test_main.cc,
// client_stress_test_main.cc were removed to decrease maintenance costs and
// accelerate build times.

namespace mozc {
namespace client {

// The mode that survives the current edit. Shift can temporarily switch
// to ASCII. In DIRECT, the status instead describes the next activation.
inline commands::CompositionMode ModeAfterComposition(
    const commands::Output& output) {
  if (output.mode() == commands::DIRECT ||
      !output.status().has_comeback_mode()) {
    return output.mode();
  }
  return output.status().comeback_mode();
}

// default ServerLauncher implementation.
// This class uses fork&exec (linux/mac) and CreateProcess() (Windows)
// to launch server process
class ServerLauncher : public ServerLauncherInterface {
 public:
  ServerLauncher();
  ~ServerLauncher() override;

  bool StartServer(ClientInterface* client) override;

  bool ForceTerminateServer(absl::string_view name) override;

  bool WaitServer(uint32_t pid) override;

  void OnFatal(ServerLauncherInterface::ServerErrorType type) override;

  ConverterSeen LookAtConverter() override;
  std::optional<uint32_t> RequestStart() override;
  ConverterWait WaitUntilReady(
      const ClientInterface& client, uint32_t pid, absl::Duration limit,
      const std::function<bool()>& is_protected) override;

  // return server program
  std::string server_program() const override;

  // Sets the flag of error dialog suppression.
  void set_suppress_error_dialog(bool suppress) override {
    suppress_error_dialog_ = suppress;
  }

 private:
  friend class ClientTestPeer;
  static bool WaitForPendingConverter(
      const ClientInterface& client,
      absl::FunctionRef<void(absl::Duration)> wait);

  bool suppress_error_dialog_;
};

class Client : public ClientInterface {
 public:
  Client();
  ~Client() override;

  void NotifyInputOwnerChanged() override;

  void SetProtectionProbe(std::function<bool()> probe) override {
    protection_probe_ = std::move(probe);
  }
  void SetPatience(const Patience& patience) override { patience_ = patience; }
  bool MayAnswerLater() const override;
  void HeldEditShown() override;

  // Initializes `request_` with the flag.
  // This function should be called before EnsureSession.
  void InitRequestForSvsJapanese(bool use_svs);

  void SetIPCClientFactory(IPCClientFactoryInterface* client_factory) override {
    client_factory_ = client_factory;
  }

  // set ServerLauncher.
  // ServerLauncher is used as default
  // NOTE: Client class takes the owership of start_server_handler.
  void SetServerLauncher(
      std::unique_ptr<ServerLauncherInterface> server_launcher) override {
    server_launcher_ = std::move(server_launcher);
  }

  bool IsValidRunLevel() const override {
    return RunLevel::IsValidClientRunLevel();
  }

  bool EnsureConnection() override;

  bool EnsureSession() override;

  bool CheckVersionOrRestartServer() override;

  bool SendKeyWithContext(const commands::KeyEvent& key,
                          const commands::Context& context,
                          commands::Output* output) override;
  bool TestSendKeyWithContext(const commands::KeyEvent& key,
                              const commands::Context& context,
                              commands::Output* output) override;
  bool SendCommandWithContext(const commands::SessionCommand& command,
                              const commands::Context& context,
                              commands::Output* output) override;

  bool IsDirectModeCommand(const commands::KeyEvent& key) const override;

  bool GetConfig(config::Config* config) override;
  bool SetConfig(const config::Config& config) override;
  commands::Output::ConfigUpdateResult CompareAndSetConfig(
      const config::Config& expected, const config::Config& config,
      config::Config* committed) override;
  commands::Output::ConfigUpdateResult CompareAndSetConfig(
      const config::Config& expected, const config::Config& config,
      config::Config* committed, bool migrate_history,
      bool recover_config = false) override;
  bool LookupDictionaryCostEntries(
      absl::string_view reading, uint32_t max_entries_per_source,
      commands::DictionaryCostLookupResult* result);

  ClearResult ClearUserHistory() override;
  ClearResult ClearUserPrediction() override;
  ClearResult ClearUnusedUserPrediction() override;
  bool Shutdown() override;
  bool SyncData() override;
  bool Reload() override;
  bool Cleanup() override;

  bool NoOperation() override;
  bool PingServer() const override;
  bool PingServerUntil(absl::Time deadline) const override;
  bool PingServerFor(absl::Duration limit) const override;

  void Reset() override;

  void EnableCascadingWindow(bool enable) override;

  void set_timeout(absl::Duration timeout) override;
  void set_suppress_error_dialog(bool suppress) override;
  void set_client_capability(const commands::Capability& capability) override;

  bool LaunchTool(absl::string_view mode, absl::string_view arg) override;
  bool LaunchToolWithProtoBuf(const commands::Output& output) override;
  // Converts Output message from server to corresponding mozc_tool arguments
  // If launch_tool_mode is not set or NO_TOOL is set or an invalid value is
  // set, this function will return false and do nothing.
  static bool TranslateProtoBufToMozcToolArg(const commands::Output& output,
                                             std::string* mode);

  bool OpenBrowser(absl::string_view url) override;

 private:
  friend class ClientTestPeer;

  enum ServerStatus {
    SERVER_UNKNOWN,           // initial status
    SERVER_SHUTDOWN,          // server is currently not working
    SERVER_INVALID_SESSION,   // current session is not available
    SERVER_OK,                // both server and session are health
    SERVER_TIMEOUT,           // server is blocked
    SERVER_VERSION_MISMATCH,  // server version is different
    SERVER_BROKEN_MESSAGE,    // server's message is broken
    SERVER_FATAL              // cannot start server (binary is broken/missing)
  };

  // Start server:
  // * Return true if server is launched successfully or server is already
  //   running.
  // * Return false if server cannot be launched.
  // If server_program is empty, which is default setting, the path to
  // GoogleJapaneseInputConverter is determined automatically.
  // Windows: "C:\Program Files\Google\Google Japanese Input\"
  // Linux/Mac: searching from default path
  bool StartServer();

  // Displays a message box to notify the user of fatal error.
  void OnFatal(ServerLauncherInterface::ServerErrorType type);

  // Initialize input filling id and preferences.
  void InitInput(commands::Input* input) const;

  bool CreateSession();
  bool DeleteSession();
  ClearResult Clear(commands::Input::CommandType type);
  bool CallCommand(commands::Input::CommandType type);

  // Asks the converter for nothing but an answer. |call| sends the request.
  bool Ping(absl::FunctionRef<bool(IPCClientInterface&, absl::string_view)>
                call) const;

  // This method automatically re-launch mozc_server and
  // re-issue session id if it is not available.
  bool EnsureCallCommand(commands::Input* input, commands::Output* output);

  // The same as above for a client with a Patience. A failure can leave the
  // edit as it is, and only a wrong version or answer is permanent.
  bool ConnectWithin();
  enum class Failed { kConnecting, kRestoring, kWithheld, kDiffers, kSending };
  bool FailWithin(const commands::Input& input, Failed failed,
                  commands::Output* output);
  bool IsModeSwitch(const commands::Input& input) const;

  // The steps of EnsureCallCommand. |failed| tells how far it came.
  bool PrepareSession(Failed* failed);
  bool PrepareFirst(Failed* failed);
  // Protection began after the request was made. False: it must not be sent.
  bool ProtectMidway(commands::Input* input, bool cut_history_link);
  bool SendPrepared(commands::Input* input, bool declaration,
                    commands::Output* output);

  // The one exchange of Call, and what its end says about the server.
  bool Exchange(IPCClientInterface& client, const std::string& request);
  // Within the time that is left.
  bool SendWithin(IPCClientInterface& client, const std::string& request);
  bool AcceptReset(commands::Output* output);
  // Tells the user once that the converter cannot be reached.
  void ReportFailure();

  bool IsProtected() const { return protection_probe_ && protection_probe_(); }

  // The most primitive Call method
  // This method won't change the server_status_ even
  // when version mismatch happens. In this case,
  // just return false.
  bool Call(const commands::Input& input, commands::Output* output);

  // first invoke Call() command and check the
  // protocol_version. When protocol version mismatch,
  // client goes to FATAL state
  bool CallAndCheckVersion(const commands::Input& input,
                           commands::Output* output);

  // Keep request contents in memory only, to recover after a server restart.
  // |withheld| tells that the field was protected before all of it was sent.
  bool PlaybackHistory(bool* withheld);
  void DiscardSession();
  bool RestoreFailed(commands::Output* output);
  void PushHistory(const commands::Input& input,
                   const commands::Output& output);
  // Ends the replay of an edit that Undo restored as Undo left it.
  void AddUndoneEditToHistory(const commands::Output& undone);
  void ResetHistory();

  // Ends the running server. |answers| tells whether it can still be asked to.
  bool EndOldServer(bool answers);
  bool EndOldWithin(bool answers);

  // Execute |input| and check the version by seeing the
  // initial response. If a new version is available, automatically
  // restart the server and execute the same input command again.
  // If any errors happen inside the version up, shows an error dialog
  // and returns false.
  bool CheckVersionOrRestartServerInternal(const commands::Input& input,
                                           commands::Output* output);

  // for unittest
  // copy the history inputs to |result|.
  void GetHistoryInputs(std::vector<commands::Input>* result) const;

  // Initializes `request_` with platform default settings like emoji support.
  void InitDefaultRequest();

  uint64_t id_;
  IPCClientFactoryInterface* client_factory_;
  std::unique_ptr<ServerLauncherInterface> server_launcher_;
  std::unique_ptr<config::Config> preferences_;
  std::unique_ptr<commands::Request> request_;
  std::string response_;
  absl::Duration timeout_;
  ServerStatus server_status_;
  uint32_t server_protocol_version_;
  uint32_t server_process_id_;
  std::string server_product_version_;
  std::vector<commands::Input> history_inputs_;
  // While the same input owner is using this Client, repeat its last
  // explicit restriction on omitted contexts after IPC session loss.
  bool host_private_input_ = false;
  bool restore_host_privacy_ = false;
  // Not a host declaration: the last result must not seed a history link
  // when the same owner next reports its left context after reconnecting.
  bool private_preceding_context_ = false;
  // The field or incognito setting may change before the commit arrives.
  bool history_private_ = false;
  // A commit may start a new composition on the same key. Keep its
  // predecessor separately, only for a successful Undo of that exact ID.
  struct UndoHistory {
    uint64_t id;
    std::vector<commands::Input> inputs;
  };
  std::optional<UndoHistory> undo_history_;
  commands::Preedit expected_preedit_;
  // List of key combinations used in the direct input mode.
  std::vector<KeyInformation> direct_mode_keys_;
  // A fresh edit starts in this mode. Replaying its actual keys restores
  // any temporary mode that belongs to the in-progress composition.
  commands::CompositionMode mode_after_composition_;
  commands::Capability client_capability_;
  std::function<bool()> protection_probe_;
  std::optional<Patience> patience_;
  // The last call had no time left, so nothing was sent.
  bool out_of_time_ = false;
};

class ClientFactory {
 public:
  ClientFactory() = delete;
  ~ClientFactory() = delete;

  // Return a new client.
  static std::unique_ptr<ClientInterface> NewClient();

  // Set a ClientFactoryInterface for unit testing.
  static void SetClientFactory(ClientFactoryInterface* client_factory);
};

}  // namespace client
}  // namespace mozc
#endif  // MOZC_CLIENT_CLIENT_H_
