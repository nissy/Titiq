// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_BASE_MAC_VERIFY_PARENT_H_
#define MOZC_BASE_MAC_VERIFY_PARENT_H_

#if defined(TITIQ_VERIFY_INSTANCE)
#include <dispatch/dispatch.h>
#include <unistd.h>

#include <atomic>

namespace mozc::mac {

// One watch for the lifetime of a checker child. The main thread may be
// waiting for a model, a socket or the UI, so it cannot deliver this event.
inline void WatchCheckerParent(void (*on_exit)()) {
  static const pid_t parent = ::getppid();
  static std::atomic<decltype(on_exit)> callback{on_exit};
  static const auto notify = [](void*) {
    if (const auto fn = callback.exchange(nullptr)) fn();
  };

  [[maybe_unused]] static dispatch_source_t const watch = []() -> dispatch_source_t {
    dispatch_source_t source = nullptr;
    if (parent > 1) {
      source = dispatch_source_create(
          DISPATCH_SOURCE_TYPE_PROC, parent, DISPATCH_PROC_EXIT,
          dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    }
    if (!source) {
      notify(nullptr);
      return nullptr;
    }
    dispatch_source_set_event_handler_f(source, notify);
    // Registration is asynchronous. If the parent died before the kernel
    // installed the watch, the PID may already refer to a different process.
    dispatch_source_set_registration_handler_f(source, [](void*) {
      if (::getppid() != parent) notify(nullptr);
    });
    dispatch_resume(source);
    return source;
  }();
}

}  // namespace mozc::mac
#endif  // TITIQ_VERIFY_INSTANCE

#endif  // MOZC_BASE_MAC_VERIFY_PARENT_H_
