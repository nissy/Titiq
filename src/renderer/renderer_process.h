// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_RENDERER_RENDERER_PROCESS_H_
#define MOZC_RENDERER_RENDERER_PROCESS_H_

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>

#include "absl/base/nullability.h"
#include "absl/base/thread_annotations.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/time.h"
#include "base/thread.h"
#include "ipc/ipc.h"
#include "protocol/renderer_command.pb.h"
#include "renderer/renderer_link.h"

namespace mozc {
namespace renderer {

// The installed renderer: launchd starts it, and it receives over IPC.
class SystemRendererProcess final : public RendererProcess {
 public:
  // `name` is the name of the IPC service.
  explicit SystemRendererProcess(
      absl::string_view name, IPCClientFactoryInterface* absl_nonnull clients =
                                  IPCClientFactory::GetIPCClientFactory());

  bool Request() override;
  Seen Look() override;
  std::optional<IPCServerInfo> ReadInfo() override;
  bool Send(const commands::RendererCommand& command) override;
  void Terminate(uint32_t pid) override;
  void ShowVersionMismatch() override;

  void StartWatch(std::function<void()> watch) override;
  void JoinWatch() override;
  void Pause(absl::Duration duration) override ABSL_LOCKS_EXCLUDED(mutex_);
  void Wake() override ABSL_LOCKS_EXCLUDED(mutex_);
  absl::Duration Uptime() override;

 private:
  std::unique_ptr<IPCClientInterface> NewClient() const;

  const std::string name_;
  IPCClientFactoryInterface* const absl_nonnull clients_;
  std::optional<Thread> watch_;
  absl::Mutex mutex_;
  bool woken_ ABSL_GUARDED_BY(mutex_) = false;
};

}  // namespace renderer
}  // namespace mozc

#endif  // MOZC_RENDERER_RENDERER_PROCESS_H_
