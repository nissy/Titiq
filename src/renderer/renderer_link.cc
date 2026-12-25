// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "renderer/renderer_link.h"

#include <cstdint>
#include <memory>
#include <optional>
#include <utility>

#include "absl/log/log.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/time.h"
#include "base/clock.h"
#include "base/version.h"
#include "ipc/ipc.h"
#include "protocol/renderer_command.pb.h"

namespace mozc {
namespace renderer {
namespace {

using commands::RendererCommand;
using Seen = RendererProcess::Seen;

// Between two requests, and between two terminations.
constexpr absl::Duration kRetryInterval = absl::Seconds(30);
// Between two requests after kFailuresBeforeLongInterval failures in a row.
constexpr absl::Duration kLongRetryInterval = absl::Minutes(5);
constexpr int kFailuresBeforeLongInterval = 5;
// How long a watch waits for a process to appear.
constexpr absl::Duration kAbsenceLimit = absl::Seconds(30);
// How long a process may take to write about itself before it is asked anyway.
// Until then it is not asked: a message left behind by a process that dies at
// start could make launchd start it again and again.
constexpr absl::Duration kInfoLimit = absl::Seconds(2);

// Whether `interval` has passed. A clock set back must not make us wait longer.
bool Passed(absl::Time since, absl::Duration interval) {
  const absl::Duration elapsed = Clock::GetAbslTime() - since;
  return elapsed < absl::ZeroDuration() || elapsed >= interval;
}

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

}  // namespace

RendererLink::RendererLink(std::unique_ptr<RendererProcess> process)
    : process_(std::move(process)) {}

RendererLink::~RendererLink() {
  cancel_.Notify();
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
  if (watching_ && (asked_ || ending_ != 0)) return;
  const Seen seen = Look();
  if (seen.state == Seen::kNotRunning) {
    if (MayRequest()) Request();
  } else if (seen.state == Seen::kRunning && !watching_ && seen.pid != peer_ &&
             seen.pid != too_new_) {
    StartWatch();
  }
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
  }
  return Hide(field);
}

bool RendererLink::Show(const RendererCommand& command) {
  // While watching, a start that is on its way needs no look.
  if (watching_ && (asked_ || ending_ != 0)) {
    want_ = command;
    return true;
  }
  const Seen seen = Look();
  if (seen.state == Seen::kNotRunning) {
    if (MayRequest()) {
      want_ = command;
      Request();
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

bool RendererLink::Hide(FieldId field) {
  // Another field has asked for a display since. Hiding would take it away,
  // and whatever this field left is that field's to hide.
  if (field != owner_) return true;
  if (!watching_) {
    if (window_ == Window::kNone) return true;
    const Seen seen = Look();
    // The window went with its process.
    if (window_ == Window::kNone) return true;
    if (seen.state == Seen::kRunning && seen.pid == peer_ &&
        SendToPeer(HideCommand())) {
      return true;
    }
    // It never answers us, so there is nothing to wait for.
    if (seen.state == Seen::kRunning && seen.pid == too_new_) return false;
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
    if (window_ == Window::kShown) window_ = Window::kNone;
  }
  if (running) {
    request_appeared_ = true;
    if (seen.pid == peer_ && Passed(last_request_, kRetryInterval)) {
      failures_ = 0;
    }
  } else if (request_open_ && request_appeared_) {
    request_open_ = false;
    // Seen gone later than that, it is not known when it ended.
    if (!Passed(last_request_, kRetryInterval)) {
      ++failures_;
      LOG(ERROR) << "The renderer ended soon after its start";
    }
  }
}

bool RendererLink::MayRequest() const {
  return Passed(last_request_, failures_ >= kFailuresBeforeLongInterval
                                   ? kLongRetryInterval
                                   : kRetryInterval);
}

void RendererLink::Request() { RecordRequest(process_->Request()); }

void RendererLink::RecordRequest(bool accepted) {
  const absl::Time now = Clock::GetAbslTime();
  ++requests_;
  last_request_ = now;
  request_appeared_ = false;
  request_open_ = accepted;
  if (!accepted) {
    ++failures_;
    LOG(ERROR) << "The renderer cannot be requested";
    if (!WantsHide()) want_.reset();
    return;
  }
  if (!watching_) StartWatch();
  asked_ = true;
  watch_since_ = now;
  absent_since_ = now;
}

bool RendererLink::WantsHide() const {
  return want_.has_value() && !want_->visible();
}

void RendererLink::StartWatch() {
  watching_ = true;
  asked_ = false;
  ending_ = 0;
  watched_pid_ = 0;
  watch_since_ = Clock::GetAbslTime();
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
  while (WatchOnce()) {
    if (!process_->Pause(Interval(), cancel_)) return;
  }
}

absl::Duration RendererLink::Interval() {
  absl::MutexLock lock(mutex_);
  if (!Passed(watch_since_, absl::Seconds(2))) return absl::Milliseconds(200);
  if (!Passed(watch_since_, absl::Seconds(30))) return absl::Seconds(1);
  return absl::Seconds(5);
}

// Everything asked of the process happens outside the lock, so that no field
// waits for it. What was seen counts only if no start was requested meanwhile.
bool RendererLink::WatchOnce() {
  uint64_t requests = 0;
  {
    absl::MutexLock lock(mutex_);
    requests = requests_;
  }
  const Seen seen = process_->Look();
  std::optional<IPCServerInfo> info;
  if (seen.state == Seen::kRunning) info = process_->ReadInfo();
  Next next = Next::kWait;
  bool show_mismatch = false;
  {
    absl::MutexLock lock(mutex_);
    if (requests != requests_) return true;
    next = Decide(seen, info);
    if (next == Next::kTooNew && !mismatch_shown_ && !suppress_error_dialog_) {
      show_mismatch = true;
      mismatch_shown_ = true;
    }
  }
  switch (next) {
    case Next::kWait:
      return true;
    case Next::kEnd:
      return false;
    case Next::kRequest:
      return RequestReplacement() != Next::kEnd;
    case Next::kReplace:
      Replace(seen.pid);
      return true;
    case Next::kTooNew: {
      if (show_mismatch) process_->ShowVersionMismatch();
      absl::MutexLock lock(mutex_);
      return EndWatch() != Next::kEnd;
    }
    case Next::kAsk:
      break;
  }
  // Only an answer shows that it receives.
  if (!process_->Send(TypeOnly(RendererCommand::NOOP))) return true;
  absl::MutexLock lock(mutex_);
  return requests != requests_ || Confirm(seen.pid) != Next::kEnd;
}

RendererLink::Next RendererLink::Decide(
    const Seen& seen, const std::optional<IPCServerInfo>& info) {
  Observe(seen);
  if (seen.state == Seen::kUnknown) {
    return Passed(absent_since_, kAbsenceLimit) ? EndWatch() : Next::kWait;
  }
  if (ending_ != 0) return WaitForEnd(seen);
  if (seen.state == Seen::kNotRunning) return WaitForProcess();
  absent_since_ = Clock::GetAbslTime();
  return Judge(seen.pid, info);
}

RendererLink::Next RendererLink::WaitForProcess() {
  watched_pid_ = 0;
  if (asked_ && request_appeared_) {
    // The requested process came and went.
    asked_ = false;
    if (!WantsHide()) return EndWatch();
  }
  if (!asked_ && !want_.has_value()) return EndWatch();
  if (!Passed(absent_since_, kAbsenceLimit)) return Next::kWait;
  if (asked_) {
    request_open_ = false;
    ++failures_;
    LOG(ERROR) << "The renderer was requested but did not start";
  }
  return EndWatch();
}

RendererLink::Next RendererLink::WaitForEnd(const Seen& seen) {
  absent_since_ = Clock::GetAbslTime();
  if (seen.state == Seen::kRunning) {
    if (seen.pid != ending_) ending_ = 0;
    return Next::kWait;
  }
  // Requested only now: launchd takes a request for a process that is still
  // ending as one for a running process.
  if (want_.has_value() && !WantsHide()) return Next::kRequest;
  ending_ = 0;
  return want_.has_value() ? Next::kWait : EndWatch();
}

// `ending_` stays until the request is recorded, so that no field makes
// another.
RendererLink::Next RendererLink::RequestReplacement() {
  const bool accepted = process_->Request();
  absl::MutexLock lock(mutex_);
  ending_ = 0;
  RecordRequest(accepted);
  return asked_ || want_.has_value() ? Next::kWait : EndWatch();
}

RendererLink::Next RendererLink::Judge(
    uint32_t pid, const std::optional<IPCServerInfo>& info) {
  if (pid != watched_pid_) {
    watched_pid_ = pid;
    watched_since_ = Clock::GetAbslTime();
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
    // At most so often, in case what starts next is old as well.
    return Passed(last_termination_, kRetryInterval) ? Next::kReplace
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
    LOG(WARNING) << "Ending an old renderer";
    last_termination_ = Clock::GetAbslTime();
    ending_ = pid;
    // Our doing, so neither a failure nor a reason to wait.
    asked_ = false;
    request_open_ = false;
    last_request_ = absl::InfinitePast();
  }
  process_->Terminate(pid);
}

RendererLink::Next RendererLink::Confirm(uint32_t pid) {
  peer_ = pid;
  if (!want_.has_value()) return EndWatch();
  const RendererCommand command = *std::move(want_);
  want_.reset();
  if (SendToPeer(command)) return EndWatch();
  want_ = command;
  return Next::kWait;
}

}  // namespace renderer
}  // namespace mozc
