// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "renderer/mac/latest_command.h"

#include <string>
#include <utility>

namespace mozc::renderer::mac {

LatestCommand::LatestCommand(CFRunLoopRef run_loop, std::function<void(std::string)> run)
    : run_(std::move(run)), run_loop_((CFRetain(run_loop), run_loop)) {
  CFRunLoopSourceContext context = {};
  context.info = this;
  context.perform = &LatestCommand::Perform;
  source_ = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
  CFRunLoopAddSource(run_loop_, source_, kCFRunLoopCommonModes);
}

LatestCommand::~LatestCommand() {
  Close();
  // Removes the source from every mode. Perform runs on this thread only, so
  // none is running now and none runs later.
  CFRunLoopSourceInvalidate(source_);
  CFRelease(source_);
  CFRelease(run_loop_);
}

bool LatestCommand::Post(absl::string_view command) {
  absl::MutexLock lock(mutex_);
  if (closed_) return false;
  pending_.assign(command.data(), command.size());
  has_pending_ = true;
  // Signalled under the lock, so Close cannot end in between.
  CFRunLoopSourceSignal(source_);
  CFRunLoopWakeUp(run_loop_);
  return true;
}

void LatestCommand::Close() {
  absl::MutexLock lock(mutex_);
  closed_ = true;
  has_pending_ = false;
  pending_.clear();
}

void LatestCommand::Perform(void *info) { static_cast<LatestCommand *>(info)->RunPending(); }

void LatestCommand::RunPending() {
  // Drawing can run the run loop again, and the source is still signalled
  // by a post meanwhile. Leave that command for after this one: an older
  // command must never finish after a newer one.
  if (running_) return;
  std::string command;
  {
    absl::MutexLock lock(mutex_);
    if (!has_pending_) return;  // Close dropped it.
    command.swap(pending_);
    has_pending_ = false;
  }
  running_ = true;
  run_(std::move(command));
  running_ = false;
  absl::MutexLock lock(mutex_);
  if (has_pending_) {
    CFRunLoopSourceSignal(source_);
    CFRunLoopWakeUp(run_loop_);
  }
}

}  // namespace mozc::renderer::mac
