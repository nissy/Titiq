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

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <functional>
#include <optional>
#include <string>

#include "absl/functional/function_ref.h"
#include "absl/log/log.h"
#include "absl/strings/string_view.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "base/clock.h"
#include "base/const.h"
#include "base/file_stream.h"  // IWYU pragma: keep, for debug build
#include "base/file_util.h"  // IWYU pragma: keep, for debug build
#include "base/process.h"
#include "base/system_util.h"
#include "base/vlog.h"
#include "client/client.h"
#include "client/client_interface.h"
#include "client/start_record.h"
#include "client/wait_limits.h"
#include "ipc/ipc.h"
#include "ipc/named_event.h"

#ifdef __APPLE__
#include "base/mac/mac_util.h"
#endif  // __APPLE__

#include <unistd.h>

namespace mozc {
namespace client {
namespace {
constexpr char kServerName[] = "session";
#if defined(__APPLE__)
constexpr char kLaunchdJob[] = "Converter";
#endif  // defined(__APPLE__)

// Wait at most kServerWaitTimeout msec until server gets ready
constexpr absl::Duration kServerWaitTimeout = absl::Seconds(20);

// for every 1000m sec, check server
constexpr absl::Duration kRetryIntervalForServer = absl::Milliseconds(1000);

// Try 20 times to check mozc_server is running
constexpr uint32_t kTrial = 20;

#ifdef DEBUG
// Load special flags for server.
// This should be enabled on debug build
const std::string LoadServerFlags() {
  constexpr char kServerFlagsFile[] = "mozc_server_flags.txt";
  const std::string filename = FileUtil::JoinPath(
      SystemUtil::GetUserProfileDirectory(), kServerFlagsFile);
  std::string flags;
  InputFileStream ifs(filename);
  if (ifs) {
    getline(ifs, flags);
  }
  MOZC_VLOG(1) << "New server flag: " << flags;
  return flags;
}
#endif  // DEBUG
}  // namespace

// initialize default path
ServerLauncher::ServerLauncher()
    : suppress_error_dialog_(false) {}

ServerLauncher::~ServerLauncher() = default;

bool ServerLauncher::WaitForPendingConverter(
    const ClientInterface& client,
    absl::FunctionRef<void(absl::Duration)> wait) {
  // A launchd job without a PID cannot be monitored for process exit.
  // All probes and waits share the same deadline.
  const absl::Time deadline = Clock::GetAbslTime() + kServerWaitTimeout;
  // Allow extra probes in the last interval. Retain a hard bound in case
  // the wall clock moves backwards.
  for (uint32_t trial = 0; trial < 2 * kTrial; ++trial) {
    if (client.PingServerUntil(deadline)) return true;
    const absl::Duration remaining = deadline - Clock::GetAbslTime();
    if (remaining < absl::Milliseconds(1)) return false;
    // Leave time for another probe even when the event is unavailable.
    wait(remaining > kRetryIntervalForServer ? kRetryIntervalForServer
                                            : remaining / 2);
  }
  return false;
}

bool ServerLauncher::StartServer(ClientInterface *client) {
  if (server_program().empty()) {
    LOG(ERROR) << "Server path is empty";
    return false;
  }

  // ping first
  if (client->PingServer()) {
    return true;
  }

  std::string arg;

#ifdef DEBUG
  // In order to test the Session treatment (timeout/size constraints),
  // Server flags can be configurable on DEBUG build
  if (!arg.empty()) {
    arg += " ";
  }
  arg += LoadServerFlags();
#endif  // DEBUG

  NamedEventListener listener(kServerName);
  const bool listener_is_available = listener.IsAvailable();

  size_t pid = 0;
#if defined(__APPLE__)
  // Use launchd API instead of spawning process.  It doesn't use
  // server_program() at all.
  const auto start = MacUtil::RequestLaunchdService("Converter");
  if (start.status == MacUtil::LaunchdStart::kFailed) {
    LOG(ERROR) << "Can't start process";
    return false;
  }
  if (start.status == MacUtil::LaunchdStart::kPending) {
    bool notified = false;
    return WaitForPendingConverter(*client, [&](absl::Duration interval) {
      if (listener_is_available && !notified) {
        notified = listener.Wait(interval);
      } else {
        absl::SleepFor(interval);
      }
    });
  }
  pid = start.pid;
#else                     // defined(__APPLE__)
  const bool result = mozc::Process::SpawnProcess(server_program(), arg, &pid);
  if (!result) {
    LOG(ERROR) << "Can't start process: " << strerror(result);
    return false;
  }
#endif                    // defined(__APPLE__)

  // maybe another process will launch mozc_server at the same time.
  if (client->PingServer()) {
    MOZC_VLOG(1) << "Another process has launched the server";
    return true;
  }

  // Common part:
  // Wait until mozc_server becomes ready to process requests
  if (listener_is_available) {
    const int ret = listener.WaitEventOrProcess(kServerWaitTimeout, pid);
    switch (ret) {
      case NamedEventListener::TIMEOUT:
        LOG(WARNING) << "seems that " << kProductNameInEnglish << " is not "
                     << "ready within " << kServerWaitTimeout << " msec";
        break;
      case NamedEventListener::EVENT_SIGNALED:
        MOZC_VLOG(1) << kProductNameInEnglish << " is launched successfully "
                     << "within " << kServerWaitTimeout << " msec";
        break;
      case NamedEventListener::PROCESS_SIGNALED:
        LOG(ERROR) << "Mozc server is terminated";
        // Mozc may be terminated because another client launches mozc_server
        if (client->PingServer()) {
          return true;
        }
        return false;
    }
  } else {
    // maybe another process is trying to launch mozc_server.
    LOG(ERROR) << "cannot make NamedEventListener ";
    absl::SleepFor(kRetryIntervalForServer);
  }

  // Try to connect mozc_server just in case.
  for (int trial = 0; trial < kTrial; ++trial) {
    if (client->PingServer()) {
      return true;
    }
    absl::SleepFor(kRetryIntervalForServer);
  }

  LOG(ERROR) << kProductNameInEnglish << " cannot be launched";

  return false;
}

ConverterSeen ServerLauncher::LookAtConverter() {
  ConverterSeen seen;
#if defined(__APPLE__)
  const auto job = MacUtil::FindLaunchdJob(kLaunchdJob);
  if (job.status == MacUtil::LaunchdJob::kNotRunning) {
    seen.state = ConverterSeen::kNotRunning;
  }
  if (job.status != MacUtil::LaunchdJob::kRunning) return seen;
  seen.state = ConverterSeen::kRunning;
  seen.pid = static_cast<uint32_t>(job.pid);
  // The record may be from an earlier process.
  const auto info = IPCClient::ReadServerInfo(kServerName);
  seen.announced = info && info->process_id == seen.pid;
  seen.other_protocol =
      seen.announced && info->protocol_version != IPC_PROTOCOL_VERSION;
#endif  // defined(__APPLE__)
  return seen;
}

std::optional<uint32_t> ServerLauncher::RequestStart() {
#if defined(__APPLE__)
  const auto start = MacUtil::RequestLaunchdService(kLaunchdJob);
  if (start.status != MacUtil::LaunchdStart::kFailed) {
    return static_cast<uint32_t>(start.pid);
  }
#endif  // defined(__APPLE__)
  LOG(ERROR) << "Can't start process";
  return std::nullopt;
}

ConverterWait ServerLauncher::WaitUntilReady(
    const ClientInterface& client, uint32_t pid, absl::Duration limit,
    const std::function<bool()>& is_protected) {
  const absl::Time deadline = UptimeNow() + limit;
  // A probe and a pause together stay below one look at protection.
  const absl::Duration kSlice = kLookInterval / 2;
  // Before the first look, so that no notification falls in between.
  NamedEventListener listener(kServerName);
  while (true) {
    const absl::Duration left = std::min(deadline - UptimeNow(), kSlice);
    if (left < absl::Milliseconds(1)) return {ConverterWait::kTimeout};
    // PingServerUntil reads the wall clock.
    if (client.PingServerUntil(Clock::GetAbslTime() + left)) {
      return {ConverterWait::kReady, pid != 0 ? pid : LookAtConverter().pid};
    }
    if (is_protected()) return {ConverterWait::kProtected};
    const ConverterSeen seen = LookAtConverter();
    if (seen.state == ConverterSeen::kRunning) pid = seen.pid;
    if (seen.state == ConverterSeen::kNotRunning && pid != 0) {
      return {ConverterWait::kEnded};
    }
    // Leave time for another probe even when the event is unavailable.
    const absl::Duration pause = std::min((deadline - UptimeNow()) / 2, kSlice);
    if (pause < absl::Milliseconds(1)) return {ConverterWait::kTimeout};
    if (!listener.IsAvailable()) {
      absl::SleepFor(pause);
    } else if (pid == 0) {
      listener.Wait(pause);
    } else {
      listener.WaitEventOrProcess(pause, pid);
    }
  }
}

bool ServerLauncher::ForceTerminateServer(const absl::string_view name) {
  return IPCClient::TerminateServer(name);
}

bool ServerLauncher::WaitServer(uint32_t pid) {
  constexpr int kTimeout = 10000;
  return Process::WaitProcess(static_cast<size_t>(pid), kTimeout);
}

void ServerLauncher::OnFatal(ServerLauncherInterface::ServerErrorType type) {
  LOG(ERROR) << "OnFatal is called: " << static_cast<int>(type);

  std::string error_type;
  switch (type) {
    case ServerLauncherInterface::SERVER_TIMEOUT:
      error_type = "server_timeout";
      break;
    case ServerLauncherInterface::SERVER_BROKEN_MESSAGE:
      error_type = "server_broken_message";
      break;
    case ServerLauncherInterface::SERVER_VERSION_MISMATCH:
      error_type = "server_version_mismatch";
      break;
    case ServerLauncherInterface::SERVER_SHUTDOWN:
      error_type = "server_shutdown";
      break;
    case ServerLauncherInterface::SERVER_FATAL:
      error_type = "server_fatal";
      break;
    default:
      LOG(ERROR) << "Unknown error: " << type;
      return;
  }

  if (!suppress_error_dialog_) {
    Process::LaunchErrorMessageDialog(error_type);
  }
}

std::string ServerLauncher::server_program() const {
  // Until the migration from  from "Program Files (x86)" to "Program Files" on
  // Windows is fully completed, we cannot treat the server program path as a
  // constant value that does not change during the execution of the client
  // process.
  // https://github.com/google/mozc/issues/1086
  return SystemUtil::GetServerPath();
}

}  // namespace client
}  // namespace mozc
