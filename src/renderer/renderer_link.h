// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_RENDERER_RENDERER_LINK_H_
#define MOZC_RENDERER_RENDERER_LINK_H_

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>

#include "absl/base/thread_annotations.h"
#include "absl/synchronization/mutex.h"
#include "absl/synchronization/notification.h"
#include "absl/time/time.h"
#include "ipc/ipc.h"
#include "protocol/renderer_command.pb.h"

namespace mozc {
namespace renderer {

// What the link can see of the renderer process and ask of it. Replaced as a
// whole in tests.
class RendererProcess {
 public:
  // The answer of the system, not of the renderer. kUnknown means the system
  // gave none, which is not the same as no process.
  struct Seen {
    enum State { kUnknown, kNotRunning, kRunning };
    State state = kUnknown;
    uint32_t pid = 0;
  };

  virtual ~RendererProcess() = default;

  // Asks the system to start the renderer. False when it refuses. The process
  // may appear later, or never.
  virtual bool Request() = 0;
  virtual Seen Look() = 0;
  // What a renderer wrote about itself when it started. It may be from an
  // earlier process, so compare the process ID.
  virtual std::optional<IPCServerInfo> ReadInfo() = 0;
  // True when the renderer answered. Without an answer, the command may still
  // arrive later.
  virtual bool Send(const commands::RendererCommand& command) = 0;
  virtual void Terminate(uint32_t pid) = 0;
  virtual void ShowVersionMismatch() = 0;

  // Runs `watch` on another thread, after the previous one has ended.
  virtual void StartWatch(std::function<void()> watch) = 0;
  // Waits for the last watch to end.
  virtual void JoinWatch() = 0;
  // Waits between two looks. False once `cancel` is notified.
  virtual bool Pause(absl::Duration duration,
                     const absl::Notification& cancel) = 0;
};

// The one connection from this process to the renderer (#487, #488). There is
// one renderer and one display, so all input fields share one link: it knows
// which field asked for the last display, and sends in one order.
//
// A field's thread sends directly only to `peer_`, a process that has already
// answered. Anything else is settled by the watch, on its own thread: it looks
// until the renderer answers a NOOP, then sends the latest command only.
class RendererLink {
 public:
  using FieldId = uint64_t;

  explicit RendererLink(std::unique_ptr<RendererProcess> process);
  RendererLink(const RendererLink&) = delete;
  RendererLink& operator=(const RendererLink&) = delete;
  // The product never destroys its link.
  ~RendererLink();

  FieldId NewField() ABSL_LOCKS_EXCLUDED(mutex_);
  // The field is gone. Hides its display; does not wait.
  void Leave(FieldId field) ABSL_LOCKS_EXCLUDED(mutex_);

  // Starts the renderer if it is not running. Nothing is displayed.
  void Activate() ABSL_LOCKS_EXCLUDED(mutex_);
  // Whether a renderer that has answered is still running.
  bool IsAvailable() ABSL_LOCKS_EXCLUDED(mutex_);
  // False only for a hide that is not known to have taken effect. The link
  // keeps trying to deliver it all the same.
  bool Update(FieldId field, const commands::RendererCommand& command)
      ABSL_LOCKS_EXCLUDED(mutex_);
  // Never starts a renderer.
  bool Shutdown(bool force) ABSL_LOCKS_EXCLUDED(mutex_);

  void set_suppress_error_dialog(bool suppress) ABSL_LOCKS_EXCLUDED(mutex_);

 private:
  // Whether a window drawn for us can be on screen. kUnknown: a display was
  // sent without an answer, and may still be drawn, even by a later process.
  enum class Window { kNone, kShown, kUnknown };

  bool Show(const commands::RendererCommand& command)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool Hide(FieldId field) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool SendToPeer(const commands::RendererCommand& command)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);

  // Looks and updates what follows from the answer alone.
  RendererProcess::Seen Look() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void Observe(const RendererProcess::Seen& seen)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool MayRequest() const ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void Request() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void RecordRequest(bool accepted) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool WantsHide() const ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);

  void StartWatch() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void Watch() ABSL_LOCKS_EXCLUDED(mutex_);
  // One look. False when the watch is over.
  bool WatchOnce() ABSL_LOCKS_EXCLUDED(mutex_);
  // What the watch does next, outside the lock.
  enum class Next { kWait, kEnd, kAsk, kReplace, kRequest, kTooNew };
  Next Decide(const RendererProcess::Seen& seen,
              const std::optional<IPCServerInfo>& info)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  Next WaitForEnd(const RendererProcess::Seen& seen)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  Next Judge(uint32_t pid, const std::optional<IPCServerInfo>& info)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void Replace(uint32_t pid) ABSL_LOCKS_EXCLUDED(mutex_);
  Next RequestReplacement() ABSL_LOCKS_EXCLUDED(mutex_);
  Next WaitForProcess() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  Next Confirm(uint32_t pid) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  // Always kEnd. The last thing the watch does.
  Next EndWatch() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  absl::Duration Interval() ABSL_LOCKS_EXCLUDED(mutex_);

  const std::unique_ptr<RendererProcess> process_;
  absl::Notification cancel_;

  absl::Mutex mutex_;
  FieldId last_field_ ABSL_GUARDED_BY(mutex_) = 0;
  bool suppress_error_dialog_ ABSL_GUARDED_BY(mutex_) = false;

  // The process that answered and whose version we can use; 0 for none.
  uint32_t peer_ ABSL_GUARDED_BY(mutex_) = 0;
  // The field that last asked for a display, even one that was dropped. Only
  // its hide counts.
  FieldId owner_ ABSL_GUARDED_BY(mutex_) = 0;
  Window window_ ABSL_GUARDED_BY(mutex_) = Window::kNone;

  // The watch. The rest of this group means something only while it runs.
  bool watching_ ABSL_GUARDED_BY(mutex_) = false;
  // The latest command, sent once the renderer answers.
  std::optional<commands::RendererCommand> want_ ABSL_GUARDED_BY(mutex_);
  // A start was requested in this watch, and its process has not gone.
  bool asked_ ABSL_GUARDED_BY(mutex_) = false;
  absl::Time watch_since_ ABSL_GUARDED_BY(mutex_);
  // Since when no process has been seen.
  absl::Time absent_since_ ABSL_GUARDED_BY(mutex_);
  uint32_t watched_pid_ ABSL_GUARDED_BY(mutex_) = 0;
  absl::Time watched_since_ ABSL_GUARDED_BY(mutex_);
  // A process we terminated and that has not gone yet.
  uint32_t ending_ ABSL_GUARDED_BY(mutex_) = 0;

  // How many starts were requested, to tell what was seen before the last one.
  uint64_t requests_ ABSL_GUARDED_BY(mutex_) = 0;
  // Requests. A failure is counted at most once for each, and only from what
  // the system says.
  absl::Time last_request_ ABSL_GUARDED_BY(mutex_) = absl::InfinitePast();
  bool request_open_ ABSL_GUARDED_BY(mutex_) = false;
  bool request_appeared_ ABSL_GUARDED_BY(mutex_) = false;
  int failures_ ABSL_GUARDED_BY(mutex_) = 0;
  absl::Time last_termination_ ABSL_GUARDED_BY(mutex_) = absl::InfinitePast();
  // A process newer than we can talk to.
  uint32_t too_new_ ABSL_GUARDED_BY(mutex_) = 0;
  bool mismatch_shown_ ABSL_GUARDED_BY(mutex_) = false;
};

}  // namespace renderer
}  // namespace mozc

#endif  // MOZC_RENDERER_RENDERER_LINK_H_
