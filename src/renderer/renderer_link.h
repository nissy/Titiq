// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_RENDERER_RENDERER_LINK_H_
#define MOZC_RENDERER_RENDERER_LINK_H_

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>

#include "absl/base/thread_annotations.h"
#include "absl/functional/function_ref.h"
#include "absl/synchronization/mutex.h"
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
  // Waits between two looks. Ends early after Wake(), also one that came first.
  virtual void Pause(absl::Duration duration) = 0;
  virtual void Wake() = 0;

  // Time that never goes back and stands still while the system sleeps: a
  // renderer that slept as well has not used up the time it has to answer.
  virtual absl::Duration Uptime() = 0;
};

// The one connection from this process to the renderer (#487, #488). There is
// one renderer and one display, so all input fields share one link: it knows
// which field asked for the last display, and sends in one order.
//
// A field's thread sends directly only to `peer_`, a process that has already
// answered, and asks launchd one thing at most: which process runs. Anything
// else is done by the watch, on its own thread: it requests the start, looks
// until the renderer answers a NOOP, then sends the latest command only.
class RendererLink {
 public:
  using FieldId = uint64_t;

  // The one link of this process, made with `create` on the first call. When
  // the process exits, a start asked for by then is still requested.
  static std::shared_ptr<RendererLink> ForThisProcess(
      absl::FunctionRef<std::unique_ptr<RendererProcess>()> create);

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
  // Waits until the start asked for by then has been requested, for a process
  // that ends right after Activate(). False on timeout.
  bool WaitForRequest(absl::Duration timeout) ABSL_LOCKS_EXCLUDED(mutex_);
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
  // sent without an answer, or the answer may be from a later process than the
  // one we looked at. It may be there, or still be drawn.
  enum class Window { kNone, kShown, kUnknown };

  bool Show(const commands::RendererCommand& command)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  // `seen` is what the caller has just seen, if it looked.
  bool Hide(FieldId field,
            std::optional<RendererProcess::Seen> seen = std::nullopt)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool SendToPeer(const commands::RendererCommand& command)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);

  // Looks and updates what follows from the answer alone.
  RendererProcess::Seen Look() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void Observe(const RendererProcess::Seen& seen)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool Passed(absl::Duration since, absl::Duration interval) const
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  // When the last run started, as far as failures are concerned: at its answer,
  // or at the request if it has not answered.
  absl::Duration RunSince() const ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  // Between two requests, and between two terminations.
  absl::Duration RetryInterval() const ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  // Whether the interval since the last request, if it needs one, has passed.
  bool MayRequest() const ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  // Has the watch request a start.
  void RequestSoon() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool WantsHide() const ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);

  void StartWatch() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void Watch() ABSL_LOCKS_EXCLUDED(mutex_);
  // One look. False when the watch is over.
  bool WatchOnce() ABSL_LOCKS_EXCLUDED(mutex_);
  // What the watch does next, outside the lock.
  enum class Next { kWait, kEnd, kAsk, kReplace, kRequest, kTooNew };
  Next Step(RendererProcess::Seen& seen) ABSL_LOCKS_EXCLUDED(mutex_);
  Next Decide(const RendererProcess::Seen& seen,
              const std::optional<IPCServerInfo>& info)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  Next WaitForEnd(const RendererProcess::Seen& seen)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  Next Judge(uint32_t pid, const std::optional<IPCServerInfo>& info)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void Replace(uint32_t pid) ABSL_LOCKS_EXCLUDED(mutex_);
  Next Request() ABSL_LOCKS_EXCLUDED(mutex_);
  Next AskForAnswer(uint32_t pid) ABSL_LOCKS_EXCLUDED(mutex_);
  Next ReportTooNew() ABSL_LOCKS_EXCLUDED(mutex_);
  Next WaitForProcess() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  Next Confirm(uint32_t pid) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  // Always kEnd. The last thing the watch does.
  Next EndWatch() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  absl::Duration Interval() ABSL_LOCKS_EXCLUDED(mutex_);

  const std::unique_ptr<RendererProcess> process_;

  absl::Mutex mutex_;
  bool cancelled_ ABSL_GUARDED_BY(mutex_) = false;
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
  // A start is to be requested, or is being requested.
  bool request_due_ ABSL_GUARDED_BY(mutex_) = false;
  // A start was requested in this watch, and its process has not gone.
  bool asked_ ABSL_GUARDED_BY(mutex_) = false;
  absl::Duration watch_since_ ABSL_GUARDED_BY(mutex_);
  // Since when no process has been seen.
  absl::Duration absent_since_ ABSL_GUARDED_BY(mutex_);
  uint32_t watched_pid_ ABSL_GUARDED_BY(mutex_) = 0;
  absl::Duration watched_since_ ABSL_GUARDED_BY(mutex_);
  // A process we terminated and that has not gone yet.
  uint32_t ending_ ABSL_GUARDED_BY(mutex_) = 0;

  // Requests. A failure is counted at most once for each: the system refused
  // it, no process came, it ended early, or it was an old version again. An old
  // process that does not end on request counts as well.
  absl::Duration last_request_ ABSL_GUARDED_BY(mutex_) =
      -absl::InfiniteDuration();
  bool request_open_ ABSL_GUARDED_BY(mutex_) = false;
  bool request_appeared_ ABSL_GUARDED_BY(mutex_) = false;
  // The last process that answered since the last request, and since when. It
  // stays after that process has ended: the next request need not wait.
  uint32_t answered_pid_ ABSL_GUARDED_BY(mutex_) = 0;
  absl::Duration answered_since_ ABSL_GUARDED_BY(mutex_);
  int failures_ ABSL_GUARDED_BY(mutex_) = 0;
  absl::Duration last_termination_ ABSL_GUARDED_BY(mutex_) =
      -absl::InfiniteDuration();
  // The last termination has neither worked nor been counted as a failure.
  bool termination_open_ ABSL_GUARDED_BY(mutex_) = false;
  // A process newer than we can talk to.
  uint32_t too_new_ ABSL_GUARDED_BY(mutex_) = 0;
  bool mismatch_shown_ ABSL_GUARDED_BY(mutex_) = false;
};

}  // namespace renderer
}  // namespace mozc

#endif  // MOZC_RENDERER_RENDERER_LINK_H_
