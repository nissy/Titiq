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

#include "renderer/renderer_client.h"

#include <signal.h>

#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <utility>

#include "absl/base/no_destructor.h"
#include "absl/base/nullability.h"
#include "absl/log/log.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/notification.h"
#include "absl/time/time.h"
#include "base/process.h"
#include "base/system_util.h"
#include "base/thread.h"
#include "ipc/ipc.h"
#include "protocol/renderer_command.pb.h"
#include "renderer/renderer_link.h"

#ifdef __APPLE__
#include "base/mac/mac_util.h"
#endif  // __APPLE__

namespace mozc {
namespace renderer {
namespace {

constexpr absl::Duration kIpcTimeout = absl::Milliseconds(100);
constexpr char kServiceName[] = "renderer";

class SystemRendererProcess final : public RendererProcess {
 public:
  explicit SystemRendererProcess(absl::string_view name) : name_(name) {}

#ifdef __APPLE__
  bool Request() override {
    return MacUtil::RequestLaunchdService("Renderer").status !=
           MacUtil::LaunchdStart::kFailed;
  }

  Seen Look() override {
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
  bool Request() override {
    size_t pid = 0;
    return Process::SpawnProcess(SystemUtil::GetRendererPath(), "", &pid);
  }

  Seen Look() override {
    const std::unique_ptr<IPCClientInterface> client = NewClient();
    if (!client->Connected()) return {Seen::kNotRunning};
    return {Seen::kRunning, client->GetServerProcessId()};
  }
#endif  // __APPLE__

  std::optional<IPCServerInfo> ReadInfo() override {
    return IPCClient::ReadServerInfo(name_);
  }

  bool Send(const commands::RendererCommand& command) override {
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
  void Terminate(uint32_t pid) override {
    if (::kill(static_cast<pid_t>(pid), SIGKILL) != 0) {
      LOG(ERROR) << "Cannot end the renderer";
    }
  }

  void ShowVersionMismatch() override {
    Process::LaunchErrorMessageDialog("renderer_version_mismatch");
  }

  void StartWatch(std::function<void()> watch) override {
    JoinWatch();
    watch_.emplace(std::move(watch));
  }

  void JoinWatch() override { watch_.reset(); }

  bool Pause(absl::Duration duration,
             const absl::Notification& cancel) override {
    return !cancel.WaitForNotificationWithTimeout(duration);
  }

 private:
  std::unique_ptr<IPCClientInterface> NewClient() const {
    return IPCClientFactory::GetIPCClientFactory()->NewClient(
        name_, SystemUtil::GetRendererPath());
  }

  const std::string name_;
  std::optional<Thread> watch_;
};

std::string ServiceName() {
  std::string name = kServiceName;
  const std::string desktop_name = SystemUtil::GetDesktopNameAsString();
  if (!desktop_name.empty()) {
    absl::StrAppend(&name, ".", desktop_name);
  }
  return name;
}

}  // namespace

RendererClient::RendererClient(std::shared_ptr<RendererLink> absl_nonnull link)
    : link_(std::move(link)), field_(link_->NewField()) {}

RendererClient::~RendererClient() { link_->Leave(field_); }

bool RendererClient::Activate() {
  link_->Activate();
  return true;
}

bool RendererClient::IsAvailable() const { return link_->IsAvailable(); }

bool RendererClient::Shutdown(bool force) { return link_->Shutdown(force); }

void RendererClient::set_suppress_error_dialog(bool suppress) {
  link_->set_suppress_error_dialog(suppress);
}

bool RendererClient::ExecCommand(const commands::RendererCommand& command) {
  switch (command.type()) {
    case commands::RendererCommand::NOOP:
      return Activate();
    case commands::RendererCommand::UPDATE:
      return link_->Update(field_, command);
    case commands::RendererCommand::SHUTDOWN:
      return Shutdown(/*force=*/false);
  }
  return false;
}

std::unique_ptr<RendererClient> RendererClient::Create() {
  // Lives until the process ends, so that a field that closes never waits for
  // the watch.
  static const absl::NoDestructor<std::shared_ptr<RendererLink>> link(
      std::make_shared<RendererLink>(
          std::make_unique<SystemRendererProcess>(ServiceName())));
  return CreateForTesting(*link);
}

std::unique_ptr<RendererClient> RendererClient::CreateForTesting(
    std::shared_ptr<RendererLink> absl_nonnull link) {
  return std::unique_ptr<RendererClient>(new RendererClient(std::move(link)));
}

}  // namespace renderer
}  // namespace mozc
