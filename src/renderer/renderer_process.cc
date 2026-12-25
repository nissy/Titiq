// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "renderer/renderer_process.h"

#include <signal.h>
#include <time.h>

#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <utility>

#include "absl/base/nullability.h"
#include "absl/log/log.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/time.h"
#include "base/process.h"
#include "base/system_util.h"
#include "ipc/ipc.h"
#include "protocol/renderer_command.pb.h"

#ifdef __APPLE__
#include "base/mac/mac_util.h"
#endif  // __APPLE__

namespace mozc {
namespace renderer {
namespace {
constexpr absl::Duration kIpcTimeout = absl::Milliseconds(100);
}  // namespace

SystemRendererProcess::SystemRendererProcess(
    absl::string_view name, IPCClientFactoryInterface* absl_nonnull clients)
    : name_(name), clients_(clients) {}

#ifdef __APPLE__
bool SystemRendererProcess::Request() {
  return MacUtil::RequestLaunchdService("Renderer").status !=
         MacUtil::LaunchdStart::kFailed;
}

RendererProcess::Seen SystemRendererProcess::Look() {
  const MacUtil::LaunchdJob job = MacUtil::FindLaunchdJob("Renderer");
  switch (job.status) {
    case MacUtil::LaunchdJob::kUnknown:
      return {Seen::kUnknown};
    case MacUtil::LaunchdJob::kNotRunning:
      return {Seen::kNotRunning};
    case MacUtil::LaunchdJob::kRunning:
      return {Seen::kRunning, static_cast<uint32_t>(job.pid)};
  }
  return {Seen::kUnknown};
}
#else   // __APPLE__
bool SystemRendererProcess::Request() {
  size_t pid = 0;
  return Process::SpawnProcess(SystemUtil::GetRendererPath(), "", &pid);
}

RendererProcess::Seen SystemRendererProcess::Look() {
  const std::unique_ptr<IPCClientInterface> client = NewClient();
  if (!client->Connected()) return {Seen::kNotRunning};
  return {Seen::kRunning, client->GetServerProcessId()};
}
#endif  // __APPLE__

std::optional<IPCServerInfo> SystemRendererProcess::ReadInfo() {
  return IPCClient::ReadServerInfo(name_);
}

bool SystemRendererProcess::Send(const commands::RendererCommand& command) {
  std::string request;
  if (!command.SerializeToString(&request)) {
    LOG(ERROR) << "SerializeToString failed";
    return false;
  }
  std::string response;
  return NewClient()->Call(request, &response, kIpcTimeout);
}

// The link has just seen that this is the renderer. IPCClient's own
// TerminateServer trusts the file alone, which can name another process.
void SystemRendererProcess::Terminate(uint32_t pid) {
  if (::kill(static_cast<pid_t>(pid), SIGKILL) != 0) {
    LOG(ERROR) << "Cannot end the renderer";
  }
}

void SystemRendererProcess::ShowVersionMismatch() {
  Process::LaunchErrorMessageDialog("renderer_version_mismatch");
}

void SystemRendererProcess::StartWatch(std::function<void()> watch) {
  JoinWatch();
  watch_.emplace(std::move(watch));
}

void SystemRendererProcess::JoinWatch() { watch_.reset(); }

void SystemRendererProcess::Pause(absl::Duration duration) {
  absl::MutexLock lock(mutex_);
  mutex_.AwaitWithTimeout(absl::Condition(&woken_), duration);
  woken_ = false;
}

void SystemRendererProcess::Wake() {
  absl::MutexLock lock(mutex_);
  woken_ = true;
}

absl::Duration SystemRendererProcess::Uptime() {
#ifdef __APPLE__
  // CLOCK_MONOTONIC goes on while the system sleeps.
  constexpr clockid_t kClock = CLOCK_UPTIME_RAW;
#else   // __APPLE__
  constexpr clockid_t kClock = CLOCK_MONOTONIC;
#endif  // __APPLE__
  timespec now = {};
  clock_gettime(kClock, &now);
  return absl::DurationFromTimespec(now);
}

std::unique_ptr<IPCClientInterface> SystemRendererProcess::NewClient() const {
  return clients_->NewClient(name_, SystemUtil::GetRendererPath());
}

}  // namespace renderer
}  // namespace mozc
