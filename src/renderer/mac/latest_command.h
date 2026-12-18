// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_RENDERER_MAC_LATEST_COMMAND_H_
#define MOZC_RENDERER_MAC_LATEST_COMMAND_H_

#include <CoreFoundation/CoreFoundation.h>

#include <functional>
#include <string>

#include "absl/base/thread_annotations.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"

namespace mozc::renderer::mac {

// Hands the latest renderer command from any thread to one run loop (#282).
// Only the latest command is kept: one not yet run is replaced by the next,
// as the renderer only ever draws the newest state. Posting many times wakes
// the run loop once. A command posted while one runs is kept and runs after
// it, even when drawing runs the run loop again.
// A run loop source replaces the Carbon event posted for every command.
class LatestCommand {
 public:
  // `run` receives each command on `run_loop`, outside the lock. It is
  // registered in the common modes, so it also runs while a menu tracks.
  LatestCommand(CFRunLoopRef run_loop, std::function<void(std::string)> run);
  LatestCommand(const LatestCommand &) = delete;
  LatestCommand &operator=(const LatestCommand &) = delete;
  // Must run on `run_loop`'s thread. After it, nothing is run.
  ~LatestCommand();

  // False once closed: the command is dropped.
  bool Post(absl::string_view command);
  // Drops what is pending and refuses later posts. Idempotent.
  void Close();

 private:
  static void Perform(void *info);
  void RunPending();

  const std::function<void(std::string)> run_;
  CFRunLoopRef run_loop_;
  CFRunLoopSourceRef source_;
  absl::Mutex mutex_;
  std::string pending_ ABSL_GUARDED_BY(mutex_);
  bool has_pending_ ABSL_GUARDED_BY(mutex_) = false;
  bool closed_ ABSL_GUARDED_BY(mutex_) = false;
  // Only on the run loop's thread.
  bool running_ = false;
};

}  // namespace mozc::renderer::mac

#endif  // MOZC_RENDERER_MAC_LATEST_COMMAND_H_
