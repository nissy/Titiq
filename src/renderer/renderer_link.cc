// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "renderer/renderer_link.h"

#include <cstdint>
#include <memory>
#include <optional>
#include <utility>

#include "absl/base/no_destructor.h"
#include "absl/functional/function_ref.h"
#include "absl/log/log.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/time.h"
#include "base/version.h"
#include "ipc/ipc.h"
#include "protocol/renderer_command.pb.h"

namespace mozc {
namespace renderer {
namespace {

using commands::RendererCommand;
using Seen = RendererProcess::Seen;

// Between two requests after a failure. A renderer that ends sooner than that
// counts as one.
constexpr absl::Duration kRetryInterval = absl::Seconds(30);
// After kFailuresBeforeLongInterval failures in a row.
constexpr absl::Duration kLongRetryInterval = absl::Minutes(5);
constexpr int kFailuresBeforeLongInterval = 5;
// How long a watch waits for a process to appear, or to end when terminated.
constexpr absl::Duration kAbsenceLimit = absl::Seconds(30);
// How long a process may take to write about itself before it is asked anyway.
// Until then it is not asked: a message left behind by a process that dies at
// start could make launchd start it again and again.
constexpr absl::Duration kInfoLimit = absl::Seconds(2);

RendererCommand HideCommand() {
  RendererCommand hide;
  hide.set_type(RendererCommand::UPDATE);
  hide.set_visible(false);
  return hide;
}

RendererCommand TypeOnly(RendererCommand::CommandType type) {
  RendererCommand command;
  command.set_type(type);
  return command;
}

// The start is requested on another thread. A process that ends right after
// Activate(), such as the prelauncher, must not take the request with it.
class RequestAtExit {
 public:
  explicit RequestAtExit(RendererLink& link) : link_(link) {}
  RequestAtExit(const RequestAtExit&) = delete;
  RequestAtExit& operator=(const RequestAtExit&) = delete;
  ~RequestAtExit() { link_.WaitForRequest(absl::Seconds(5)); }

 private:
  RendererLink& link_;
};

}  // namespace

std::shared_ptr<RendererLink> RendererLink::ForThisProcess(
    absl::FunctionRef<std::unique_ptr<RendererProcess>()> create) {
  // Never destroyed, so that a field that closes never waits for the watch.
  static const absl::NoDestructor<std::shared_ptr<RendererLink>> link(
      std::make_shared<RendererLink>(create()));
  static const RequestAtExit at_exit(**link);
  return *link;
}

RendererLink::RendererLink(std::unique_ptr<RendererProcess> process)
    : process_(std::move(process)) {}

RendererLink::~RendererLink() {
  {
    absl::MutexLock lock(mutex_);
    cancelled_ = true;
  }
  process_->Wake();
  process_->JoinWatch();
}

RendererLink::FieldId RendererLink::NewField() {
  absl::MutexLock lock(mutex_);
  return ++last_field_;
}

void RendererLink::Leave(FieldId field) {
  absl::MutexLock lock(mutex_);
  Hide(field);
}

void RendererLink::set_suppress_error_dialog(bool suppress) {
  absl::MutexLock lock(mutex_);
  suppress_error_dialog_ = suppress;
}

void RendererLink::Activate() {
  absl::MutexLock lock(mutex_);
  if (watching_ && (request_due_ || asked_ || ending_ != 0)) return;
  const Seen seen = Look();
  if (seen.state == Seen::kNotRunning) {
    if (MayRequest()) RequestSoon();
  } else if (seen.state == Seen::kRunning && !watching_ && seen.pid != peer_ &&
             seen.pid != too_new_) {
    StartWatch();
  }
}

bool RendererLink::WaitForRequest(absl::Duration timeout) {
  absl::MutexLock lock(mutex_);
  return mutex_.AwaitWithTimeout(
      absl::Condition(
          +[](bool* due) { return !*due; }, &request_due_),
      timeout);
}

bool RendererLink::IsAvailable() {
  absl::MutexLock lock(mutex_);
  if (peer_ == 0) return false;
  const Seen seen = Look();
  return seen.state == Seen::kRunning && seen.pid == peer_;
}

bool RendererLink::Update(FieldId field, const RendererCommand& command) {
  absl::MutexLock lock(mutex_);
  if (!command.visible()) return Hide(field);
  if (command.has_output()) {
    owner_ = field;
    return Show(command);
  }
  // Visible with nothing to draw: only a running renderer can tell what that
  // leaves on screen. It is never worth a start.
  if (!watching_ && peer_ != 0) {
    const Seen seen = Look();
    if (seen.state == Seen::kRunning && seen.pid == peer_) {
      owner_ = field;
      if (!SendToPeer(command)) {
        want_ = command;
        StartWatch();
      }
      return true;
    }
    return Hide(field, seen);
  }
  return Hide(field);
}

bool RendererLink::Show(const RendererCommand& command) {
  // While watching, a start that is on its way needs no look. Once it has
  // answered, it is not on its way any more, and may have ended since.
  const bool starting = asked_ && answered_pid_ == 0;
  if (watching_ && (request_due_ || starting || ending_ != 0)) {
    want_ = command;
    return true;
  }
  const Seen seen = Look();
  if (seen.state == Seen::kNotRunning) {
    if (MayRequest()) {
      want_ = command;
      RequestSoon();
    } else if (!WantsHide()) {
      want_.reset();
    }
    return true;
  }
  if (watching_) {
    want_ = command;
    return true;
  }
  if (seen.state == Seen::kRunning) {
    if (seen.pid == too_new_) return true;
    if (seen.pid == peer_ && SendToPeer(command)) return true;
  }
  want_ = command;
  StartWatch();
  return true;
}

bool RendererLink::Hide(FieldId field, std::optional<Seen> seen) {
  // Another field has asked for a display since. Hiding would take it away,
  // and whatever this field left is that field's to hide.
  if (field != owner_) return true;
  if (!watching_) {
    if (window_ == Window::kNone) return true;
    if (!seen) seen = Look();
    // The window went with its process.
    if (window_ == Window::kNone) return true;
    if (seen->state == Seen::kRunning && seen->pid == peer_ &&
        SendToPeer(HideCommand())) {
      return true;
    }
    // It never answers us, so there is nothing to wait for.
    if (seen->state == Seen::kRunning && seen->pid == too_new_) return false;
    want_ = HideCommand();
    // No start only to hide. If a display is still on its way, launchd starts
    // the renderer for it.
    StartWatch();
    return false;
  }
  if (window_ == Window::kNone) {
    want_.reset();
    return true;
  }
  want_ = HideCommand();
  return false;
}

bool RendererLink::Shutdown(bool force) {
  absl::MutexLock lock(mutex_);
  const Seen seen = Look();
  if (seen.state != Seen::kRunning) return true;
  if (!force) {
    return watching_ || seen.pid != peer_ ||
           process_->Send(TypeOnly(RendererCommand::SHUTDOWN));
  }
  const std::optional<IPCServerInfo> info = process_->ReadInfo();
  if (!info || info->process_id != seen.pid) return false;
  process_->Terminate(seen.pid);
  return true;
}

// Sends to `peer_` and records what can be on screen afterwards. Without an
// answer the process is no longer the peer.
bool RendererLink::SendToPeer(const RendererCommand& command) {
  const bool answered = process_->Send(command);
  if (!answered) {
    peer_ = 0;
    // A hide that got no answer leaves the window as uncertain as a display.
    window_ = Window::kUnknown;
    return false;
  }
  window_ = command.visible() ? Window::kShown : Window::kNone;
  return true;
}

Seen RendererLink::Look() {
  const Seen seen = process_->Look();
  Observe(seen);
  return seen;
}

void RendererLink::Observe(const Seen& seen) {
  if (seen.state == Seen::kUnknown) return;
  const bool running = seen.state == Seen::kRunning;
  if (peer_ != 0 && (!running || seen.pid != peer_)) {
    peer_ = 0;
    // The window goes with its process. But another process may have started
    // before the display was sent, and have drawn it.
    if (window_ == Window::kShown) {
      window_ = running ? Window::kUnknown : Window::kNone;
    }
  }
  if (running) {
    request_appeared_ = true;
    if (seen.pid == peer_ && Passed(RunSince(), kRetryInterval)) {
      failures_ = 0;
    }
  } else if (request_open_ && request_appeared_) {
    request_open_ = false;
    // Seen gone later than that, it is not known when it ended.
    if (!Passed(RunSince(), kRetryInterval)) {
      ++failures_;
      LOG(ERROR) << "The renderer ended soon after its start";
    }
  }
}

bool RendererLink::Passed(absl::Duration since, absl::Duration interval) const {
  return process_->Uptime() - since >= interval;
}

absl::Duration RendererLink::RunSince() const {
  return answered_pid_ != 0 ? answered_since_ : last_request_;
}

absl::Duration RendererLink::RetryInterval() const {
  return failures_ >= kFailuresBeforeLongInterval ? kLongRetryInterval
                                                  : kRetryInterval;
}

bool RendererLink::MayRequest() const {
  // It started and answered, so there is no reason to wait. Once for each
  // answer: a request forgets it. RetryInterval() stays as it is, because an
  // old renderer is ended at that interval too.
  if (answered_pid_ != 0 && failures_ < kFailuresBeforeLongInterval) {
    return true;
  }
  return Passed(last_request_, RetryInterval());
}

void RendererLink::RequestSoon() {
  if (!watching_) StartWatch();
  request_due_ = true;
  process_->Wake();
}

bool RendererLink::WantsHide() const {
  return want_.has_value() && !want_->visible();
}

void RendererLink::StartWatch() {
  watching_ = true;
  request_due_ = false;
  asked_ = false;
  ending_ = 0;
  watched_pid_ = 0;
  watch_since_ = process_->Uptime();
  absent_since_ = watch_since_;
  process_->StartWatch([this] { Watch(); });
}

RendererLink::Next RendererLink::EndWatch() {
  want_.reset();
  asked_ = false;
  watching_ = false;
  return Next::kEnd;
}

void RendererLink::Watch() {
  while (WatchOnce()) process_->Pause(Interval());
}

absl::Duration RendererLink::Interval() {
  absl::MutexLock lock(mutex_);
  if (!Passed(watch_since_, absl::Seconds(2))) return absl::Milliseconds(200);
  if (!Passed(watch_since_, absl::Seconds(30))) return absl::Seconds(1);
  return absl::Seconds(5);
}

// Everything asked of the process happens outside the lock, so that no field
// waits for it. What was seen before a field asked for a start is out of date.
bool RendererLink::WatchOnce() {
  Seen seen;
  Next next = Step(seen);
  switch (next) {
    case Next::kWait:
    case Next::kEnd:
      break;
    case Next::kRequest:
      next = Request();
      break;
    case Next::kReplace:
      Replace(seen.pid);
      next = Next::kWait;
      break;
    case Next::kTooNew:
      next = ReportTooNew();
      break;
    case Next::kAsk:
      next = AskForAnswer(seen.pid);
      break;
  }
  return next != Next::kEnd;
}

RendererLink::Next RendererLink::Step(Seen& seen) {
  {
    absl::MutexLock lock(mutex_);
    if (cancelled_) return Next::kEnd;
    if (request_due_) return Next::kRequest;
  }
  seen = process_->Look();
  std::optional<IPCServerInfo> info;
  if (seen.state == Seen::kRunning) info = process_->ReadInfo();
  absl::MutexLock lock(mutex_);
  return request_due_ ? Next::kRequest : Decide(seen, info);
}

// Only an answer shows that it receives.
RendererLink::Next RendererLink::AskForAnswer(uint32_t pid) {
  if (!process_->Send(TypeOnly(RendererCommand::NOOP))) return Next::kWait;
  absl::MutexLock lock(mutex_);
  return request_due_ ? Next::kWait : Confirm(pid);
}

RendererLink::Next RendererLink::ReportTooNew() {
  bool show = false;
  {
    absl::MutexLock lock(mutex_);
    show = !mismatch_shown_ && !suppress_error_dialog_;
    if (show) mismatch_shown_ = true;
  }
  if (show) process_->ShowVersionMismatch();
  absl::MutexLock lock(mutex_);
  return request_due_ ? Next::kWait : EndWatch();
}

RendererLink::Next RendererLink::Decide(
    const Seen& seen, const std::optional<IPCServerInfo>& info) {
  Observe(seen);
  if (seen.state == Seen::kUnknown) {
    return Passed(absent_since_, kAbsenceLimit) ? EndWatch() : Next::kWait;
  }
  if (ending_ != 0) return WaitForEnd(seen);
  if (seen.state == Seen::kNotRunning) return WaitForProcess();
  absent_since_ = process_->Uptime();
  return Judge(seen.pid, info);
}

RendererLink::Next RendererLink::WaitForProcess() {
  watched_pid_ = 0;
  if (asked_ && request_appeared_) {
    // The requested process came and went.
    asked_ = false;
    if (!WantsHide()) return EndWatch();
  }
  if (!asked_) {
    if (!want_.has_value()) return EndWatch();
    if (!WantsHide() && want_->has_output() && MayRequest()) {
      // The field that wants this display could not tell that nothing runs.
      request_due_ = true;
      return Next::kRequest;
    }
  }
  if (!Passed(absent_since_, kAbsenceLimit)) return Next::kWait;
  if (asked_) {
    request_open_ = false;
    ++failures_;
    LOG(ERROR) << "The renderer was requested but did not start";
  }
  return EndWatch();
}

RendererLink::Next RendererLink::WaitForEnd(const Seen& seen) {
  absent_since_ = process_->Uptime();
  if (seen.state == Seen::kRunning) {
    if (seen.pid != ending_) {
      ending_ = 0;
      return Next::kWait;
    }
    if (termination_open_ && Passed(last_termination_, kAbsenceLimit)) {
      termination_open_ = false;
      ++failures_;
      LOG(ERROR) << "The old renderer does not end";
    }
    return Passed(last_termination_, RetryInterval()) ? Next::kReplace
                                                      : Next::kWait;
  }
  ending_ = 0;
  if (!want_.has_value()) return EndWatch();
  if (WantsHide()) return Next::kWait;
  // What we requested was old again: the next display may try later.
  if (!MayRequest()) return EndWatch();
  // Requested only now: launchd takes a request for a process that is still
  // ending as one for a running process.
  request_due_ = true;
  return Next::kRequest;
}

// `request_due_` stays until the request is recorded, so that nobody makes
// another.
RendererLink::Next RendererLink::Request() {
  const bool accepted = process_->Request();
  absl::MutexLock lock(mutex_);
  request_due_ = false;
  last_request_ = process_->Uptime();
  request_appeared_ = false;
  request_open_ = accepted;
  answered_pid_ = 0;
  if (!accepted) {
    ++failures_;
    LOG(ERROR) << "The renderer cannot be requested";
    return WantsHide() ? Next::kWait : EndWatch();
  }
  asked_ = true;
  watch_since_ = last_request_;
  absent_since_ = last_request_;
  return Next::kWait;
}

RendererLink::Next RendererLink::Judge(
    uint32_t pid, const std::optional<IPCServerInfo>& info) {
  if (pid != watched_pid_) {
    watched_pid_ = pid;
    watched_since_ = process_->Uptime();
  }
  if (!info || info->process_id != pid) {
    // Not written yet, or it could not be. In the latter case the version stays
    // unknown and an answer is enough.
    return Passed(watched_since_, kInfoLimit) ? Next::kAsk : Next::kWait;
  }
  if (info->protocol_version > IPC_PROTOCOL_VERSION) {
    LOG(ERROR) << "The renderer is too new: " << info->protocol_version;
    too_new_ = pid;
    return Next::kTooNew;
  }
  if (info->protocol_version < IPC_PROTOCOL_VERSION ||
      Version::CompareVersion(info->product_version,
                              Version::GetMozcVersion())) {
    // At intervals, in case it does not end or what starts next is old as well.
    return Passed(last_termination_, RetryInterval()) ? Next::kReplace
                                                      : Next::kWait;
  }
  return Next::kAsk;
}

// Ends a renderer from an older version, so that the installed one can start.
void RendererLink::Replace(uint32_t pid) {
  const Seen seen = process_->Look();
  if (seen.state != Seen::kRunning || seen.pid != pid) return;
  {
    absl::MutexLock lock(mutex_);
    if (request_due_) return;
    LOG(WARNING) << "Ending an old renderer";
    last_termination_ = process_->Uptime();
    termination_open_ = true;
    asked_ = false;
    if (ending_ == pid) {
      // Again: it does not end.
    } else if (request_open_) {
      // The installed renderer itself is old, so another start fails as well.
      request_open_ = false;
      ++failures_;
    } else {
      // Left from before an update: no reason to wait.
      last_request_ = -absl::InfiniteDuration();
    }
    ending_ = pid;
  }
  process_->Terminate(pid);
}

RendererLink::Next RendererLink::Confirm(uint32_t pid) {
  peer_ = pid;
  if (pid != answered_pid_) {
    answered_pid_ = pid;
    answered_since_ = process_->Uptime();
  }
  if (!want_.has_value()) return EndWatch();
  const RendererCommand command = *std::move(want_);
  want_.reset();
  if (SendToPeer(command)) return EndWatch();
  want_ = command;
  return Next::kWait;
}

}  // namespace renderer
}  // namespace mozc
