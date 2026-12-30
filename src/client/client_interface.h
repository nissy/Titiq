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

// An abstract interface for the client class.

#ifndef MOZC_CLIENT_CLIENT_INTERFACE_H_
#define MOZC_CLIENT_CLIENT_INTERFACE_H_

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>

#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "client/wait_limits.h"
#include "ipc/ipc.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"

namespace mozc {

namespace client {
class ClientInterface;

// How long a request may wait for a converter that is not running or does not
// answer (#478). Whoever sends the request decides; the client never infers it.
struct Patience {
  enum Answer {
    kWait,   // Request a start, and wait for it.
    kAsk,    // Request a start, and go on without it.
    kLeave,  // Send only if the converter runs.
  };
  Answer answer = kLeave;
  // For all that belongs to one event: the start, restoring the edit, and
  // every send. By ConverterTime in start_record.h: the time the application
  // takes in between is not the converter's.
  absl::Time deadline = absl::InfinitePast();
  // Whether what the event interrupted left it less than its own time. That it
  // ran out then says nothing about the converter.
  bool cut_short = false;
  // Whether the event may take as long as a key (kKeyWait). One that ran out
  // of less says little about the converter.
  bool full = false;
  // A key the user typed, not one that stands for a command.
  bool typed = false;
  // Whether a lost session may be made again for this.
  bool new_session = true;
  // Whether a converter of an old version may be ended for this. The event
  // does not wait for the next one.
  bool replaces = true;
  // What all events together wait for one start.
  absl::Duration start_wait = kKeyWait;
};

// What the system says about the converter, without starting it.
struct ConverterSeen {
  enum State { kUnknown, kNotRunning, kRunning };
  State state = kUnknown;
  uint32_t pid = 0;
  // This process wrote its record, so it will soon answer.
  bool announced = false;
  bool other_protocol = false;
};

struct ConverterWait {
  enum End { kReady, kEnded, kTimeout, kProtected };
  End end = kTimeout;
  uint32_t pid = 0;
};

class ServerLauncherInterface {
 public:
  enum ServerErrorType {
    SERVER_TIMEOUT,
    SERVER_BROKEN_MESSAGE,
    SERVER_VERSION_MISMATCH,
    SERVER_SHUTDOWN,
    SERVER_FATAL,
  };

  virtual ~ServerLauncherInterface() = default;

  virtual bool StartServer(ClientInterface* client) = 0;

  // The three steps of a start for a client with a Patience.
  virtual ConverterSeen LookAtConverter() { return {}; }
  // The process ID, or 0 while there is none yet. Nothing if it was refused.
  virtual std::optional<uint32_t> RequestStart() { return std::nullopt; }
  // Asks |is_protected| at least once a second, and then waits no longer.
  virtual ConverterWait WaitUntilReady(
      const ClientInterface& client, uint32_t pid, absl::Duration limit,
      const std::function<bool()>& is_protected) {
    return {};
  }

  // terminate the server.
  // You should not call this method unless protocol version mismatch happens.
  virtual bool ForceTerminateServer(absl::string_view name) = 0;

  // Wait server until it terminates
  virtual bool WaitServer(uint32_t pid) = 0;

  // called when fatal error occurred.
  virtual void OnFatal(ServerErrorType type) = 0;

  // return the full path of server program
  // This is used for making IPC connection.
  virtual std::string server_program() const = 0;

  // Sets the flag of error dialog suppression.
  virtual void set_suppress_error_dialog(bool suppress) = 0;
};

class ClientInterface {
 public:
  virtual ~ClientInterface() = default;

  // An identified new input owner is not an ordinary composition reset.
  virtual void NotifyInputOwnerChanged() {}

  // Tells whether the input is protected (a password) now. The client asks
  // when a request arrives and again right before each send: starting the
  // converter in between can take seconds. Without a probe it never asks.
  virtual void SetProtectionProbe(std::function<bool()> probe) {}

  // Applies to everything from now on, until the next call. A client that was
  // never told keeps waiting as it always did.
  virtual void SetPatience(const Patience& patience) {}

  // Whether a converter that is not there now may still come: its start, or
  // its answer, is only late and has not failed.
  virtual bool MayAnswerLater() const { return false; }

  // Letters that were held for the converter are shown converted. Only this,
  // and not each answer on the way, ends a row of failures (#478).
  virtual void HeldEditShown() {}

  // NOTE: Client class does NOT take the ownership of client_factory
  virtual void SetIPCClientFactory(
      IPCClientFactoryInterface* client_factory) = 0;

  // set ServerLauncher.
  // ServerLauncher is used as default.
  // NOTE: Client class takes the ownership of start_server_handler.
  virtual void SetServerLauncher(
      std::unique_ptr<ServerLauncherInterface> server_launcher) = 0;

  // return true if the current thread is running
  // inside valid run level.
  virtual bool IsValidRunLevel() const = 0;

  // Returns true if connection is alive.
  // If connection is not available,  re-launch mozc_server internally.
  virtual bool EnsureConnection() = 0;

  // Returns true if session id is valid.
  // if session id is invalid, re-issue a valid sssion id.
  virtual bool EnsureSession() = 0;

  // Checks protocol/product version.
  // If a  new version is available, restart the server.
  // return true the server is available.
  // return false some error happened during the server restart.
  // This method calls EnsureConnection automatically.
  virtual bool CheckVersionOrRestartServer() = 0;

  // SendKey/TestSendKey/SendCommand automatically
  // make a connection and issue an session id
  // if valid session id is not found.
  bool SendKey(const commands::KeyEvent& key, commands::Output* output) {
    return SendKeyWithContext(key, commands::Context::default_instance(),
                              output);
  }

  bool TestSendKey(const commands::KeyEvent& key, commands::Output* output) {
    return TestSendKeyWithContext(key, commands::Context::default_instance(),
                                  output);
  }

  bool SendCommand(const commands::SessionCommand& command,
                   commands::Output* output) {
    return SendCommandWithContext(
        command, commands::Context::default_instance(), output);
  }

  virtual bool SendKeyWithContext(const commands::KeyEvent& key,
                                  const commands::Context& context,
                                  commands::Output* output) = 0;
  virtual bool TestSendKeyWithContext(const commands::KeyEvent& key,
                                      const commands::Context& context,
                                      commands::Output* output) = 0;
  virtual bool SendCommandWithContext(const commands::SessionCommand& command,
                                      const commands::Context& context,
                                      commands::Output* output) = 0;

  // The methods below don't call
  // StartServer even if server is not available. This treatment
  // avoids unexceptional and continuous server restart trials.
  // If you really want to ensure the connection,
  // call EnsureConnection() in advance.

  // Return true if the key is consumed in the direct mode.
  virtual bool IsDirectModeCommand(const commands::KeyEvent& key) const = 0;

  // Get/Set config data
  virtual bool GetConfig(config::Config* config) = 0;
  virtual bool SetConfig(const config::Config& config) = 0;

  // No fallback to unconditional SET_CONFIG. Unsupported clients fail closed.
  // The output snapshot is only modified on an explicitly acknowledged success.
  virtual commands::Output::ConfigUpdateResult CompareAndSetConfig(
      const config::Config&, const config::Config&, config::Config*) {
    return commands::Output::CONFIG_UPDATE_FAILED;
  }

  // Confirmation-only actions require explicit support in the client.
  virtual commands::Output::ConfigUpdateResult CompareAndSetConfig(
      const config::Config&, const config::Config&, config::Config*,
      bool /*migrate_history*/, bool /*recover_config*/ = false) {
    return commands::Output::CONFIG_UPDATE_FAILED;
  }

  // Clear history data
  enum class ClearResult {
    kCleared,
    kFailed,    // The server answered that some of the data may be left.
    kNoAnswer,  // Whether anything was cleared is not known.
  };
  virtual ClearResult ClearUserHistory() = 0;
  virtual ClearResult ClearUserPrediction() = 0;
  virtual ClearResult ClearUnusedUserPrediction() = 0;

  // Shutdonw server
  virtual bool Shutdown() = 0;

  // Sync server data, e.g., (prediction data) into disk
  virtual bool SyncData() = 0;

  // Reload the user dictionary. What the server learned is not read again.
  virtual bool Reload() = 0;

  // Cleanup un-used sessions
  virtual bool Cleanup() = 0;

  // Resets internal state (changes the state to be SERVER_UNKNOWN)
  virtual void Reset() = 0;

  // Returns true if server is alive.
  // This method will never change the internal state.
  virtual bool PingServer() const = 0;

  // Limit a startup probe to the time left for the entire launch.
  virtual bool PingServerUntil(absl::Time deadline) const = 0;
  // The same, where the whole of |limit| is for this one question.
  virtual bool PingServerFor(absl::Duration limit) const = 0;

  // This method is similar to PingServer(), but the internal
  // state may change. In almost all cases, you don't need to
  // call this method.
  virtual bool NoOperation() = 0;

  // Enables or disables using cascading window.
  virtual void EnableCascadingWindow(bool enable) = 0;

  // Sets the time out in milli second used for the IPC connection.
  virtual void set_timeout(absl::Duration timeout) = 0;

  // Sets the flag of error dialog suppression.
  virtual void set_suppress_error_dialog(bool suppress) = 0;

  // Sets client capability.
  virtual void set_client_capability(
      const commands::Capability& capability) = 0;

  // Launches mozc tool. |mode| is the mode of MozcTool,
  // e,g,. "config_dialog", "dictionary_tool".
  virtual bool LaunchTool(absl::string_view mode,
                          absl::string_view extra_arg) = 0;
  // Launches mozc_tool with output message.
  // If launch_tool_mode has no value or is set as NO_TOOL, this function will
  // do nothing and return false.
  virtual bool LaunchToolWithProtoBuf(const commands::Output& output) = 0;

  // Launches browser and pass |url|
  virtual bool OpenBrowser(absl::string_view url) = 0;
};

class ClientFactoryInterface {
 public:
  virtual ~ClientFactoryInterface() = default;
  virtual std::unique_ptr<ClientInterface> NewClient() = 0;
};

class SendCommandInterface {
 public:
  virtual ~SendCommandInterface() = default;
  virtual bool SendCommand(const commands::SessionCommand& command,
                           commands::Output* output) = 0;
};
}  // namespace client
}  // namespace mozc
#endif  // MOZC_CLIENT_CLIENT_INTERFACE_H_
