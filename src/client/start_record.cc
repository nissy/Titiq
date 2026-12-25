// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "client/start_record.h"

#include <time.h>

#include <algorithm>
#include <cstdint>
#include <functional>
#include <optional>
#include <utility>

#include "absl/base/no_destructor.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/time.h"
#include "client/client_interface.h"
#include "client/wait_limits.h"

namespace mozc::client {
namespace {

// IPC counts in milliseconds. Less than one is no time at all.
constexpr absl::Duration kLeast = absl::Milliseconds(1);

std::function<absl::Time()>& TestClock() {
  static absl::NoDestructor<std::function<absl::Time()>> clock;
  return *clock;
}

}  // namespace

absl::Time UptimeNow() {
  if (TestClock()) return TestClock()();
#ifdef __APPLE__
  constexpr clockid_t kClock = CLOCK_UPTIME_RAW;
#else   // __APPLE__
  constexpr clockid_t kClock = CLOCK_MONOTONIC;
#endif  // __APPLE__
  timespec now = {};
  clock_gettime(kClock, &now);
  return absl::UnixEpoch() + absl::DurationFromTimespec(now);
}

void SetUptimeForTesting(std::function<absl::Time()> clock) {
  TestClock() = std::move(clock);
}

namespace {
struct Spent {
  absl::Mutex mutex;
  absl::Time until ABSL_GUARDED_BY(mutex) = absl::UnixEpoch();
  // When the clock last began to run, while it does.
  std::optional<absl::Time> since ABSL_GUARDED_BY(mutex);
};
Spent& GetSpent() {
  static absl::NoDestructor<Spent> spent;
  return *spent;
}
}  // namespace

absl::Time ConverterTime::Now() {
  Spent& spent = GetSpent();
  absl::MutexLock lock(spent.mutex);
  return spent.since ? spent.until + (UptimeNow() - *spent.since) : spent.until;
}

ConverterTime::Running::Running() {
  Spent& spent = GetSpent();
  absl::MutexLock lock(spent.mutex);
  spent.since = UptimeNow();
}

ConverterTime::Running::~Running() {
  Spent& spent = GetSpent();
  absl::MutexLock lock(spent.mutex);
  spent.until += UptimeNow() - *std::exchange(spent.since, std::nullopt);
}

StartRecord& StartRecord::Get() {
  static absl::NoDestructor<StartRecord> record;
  return *record;
}

bool StartRecord::Connect(const Request& request) {
  const ConverterTime::Running running;
  Patience patience = request.patience;
  // Both clocks run from here on.
  patience.deadline = UptimeNow() + (patience.deadline - ConverterTime::Now());
  const ConverterSeen seen = Look(request.launcher);
  Step step;
  {
    absl::MutexLock lock(mutex_);
    step = Decide(seen, patience, UptimeNow());
  }
  if (step.kind == Step::kAsk) {
    const std::optional<uint32_t> pid = request.launcher.RequestStart();
    absl::MutexLock lock(mutex_);
    step = Asked(pid, patience, UptimeNow());
  }
  if (step.kind != Step::kWait && step.kind != Step::kTry) {
    return step.kind == Step::kConnected;
  }
  const absl::Time from = UptimeNow();
  const ConverterWait result = request.launcher.WaitUntilReady(
      request.client, step.pid, step.limit, request.is_protected);
  absl::MutexLock lock(mutex_);
  return Finish(step, result, from, UptimeNow());
}

ConverterSeen StartRecord::Look(ServerLauncherInterface& launcher) {
  const absl::Time now = UptimeNow();
  {
    absl::MutexLock lock(mutex_);
    const bool failed =
        state_.phase == Phase::kPausing || state_.phase == Phase::kStuck;
    if (failed && now - state_.looked_at < kLookInterval) return state_.seen;
  }
  const ConverterSeen seen = launcher.LookAtConverter();
  absl::MutexLock lock(mutex_);
  state_.seen = seen;
  state_.looked_at = now;
  return seen;
}

StartRecord::Step StartRecord::Decide(const ConverterSeen& seen,
                                      const Patience& patience,
                                      absl::Time now) {
  switch (seen.state) {
    case ConverterSeen::kUnknown:
      return {};
    case ConverterSeen::kRunning:
      return MeetRunning(seen, patience, now);
    case ConverterSeen::kNotRunning:
      return MeetGone(patience, now);
  }
}

StartRecord::Step StartRecord::MeetRunning(const ConverterSeen& seen,
                                           const Patience& patience,
                                           absl::Time now) {
  if (seen.pid == state_.old_pid && seen.pid != 0) return MeetEnding(now);
  // It never answers this client. The version check ends or refuses it.
  if (seen.other_protocol) return {Step::kConnected};
  if (seen.pid == state_.ready_pid && Looks(patience)) {
    return Try(seen.pid, kLookWait, patience, now);
  }
  if (state_.phase == Phase::kStuck) state_.phase = Phase::kIdle;
  if (seen.pid == state_.ready_pid) {
    NoteSteadyRun(now);
    return {Step::kConnected};
  }
  if (state_.phase == Phase::kPausing) {
    if (PauseIsOver(now) && patience.answer != Patience::kLeave) {
      return {Step::kAsk};
    }
    // A start that took too long can still succeed.
    return seen.announced ? Try(seen.pid, kGlance, patience, now) : Step{};
  }
  if (state_.phase != Phase::kStarting) Begin(seen.pid, /*ours=*/false, now);
  state_.start_pid = seen.pid;
  return Wait(patience, now);
}

// One that was told to end. It may have to be told once more.
StartRecord::Step StartRecord::MeetEnding(absl::Time now) {
  if (now - state_.ended_at < kStartWait) return {};
  if (state_.phase != Phase::kPausing) {
    Fail(now);
    return {};
  }
  return PauseIsOver(now) ? Step{Step::kConnected} : Step{};
}

StartRecord::Step StartRecord::MeetGone(const Patience& patience,
                                        absl::Time now) {
  switch (state_.phase) {
    case Phase::kStuck:
      state_.phase = Phase::kIdle;
      state_.ready_pid = 0;
      break;
    case Phase::kStarting:
      // Accepted by launchd, and no process yet.
      if (state_.start_pid == 0) return Wait(patience, now);
      if (state_.ours) {
        if (!FirstEarlyEnd()) {
          Fail(now);
          return {};
        }
      }
      state_.phase = Phase::kIdle;
      break;
    case Phase::kPausing:
      if (!PauseIsOver(now)) return {};
      break;
    case Phase::kIdle:
      if (EndedEarly(now)) {
        Fail(now);
        return {};
      }
      break;
  }
  if (patience.answer == Patience::kLeave) return {};
  return {Step::kAsk};
}

bool StartRecord::PauseIsOver(absl::Time now) const {
  return now - state_.failed_at >=
         (state_.failures >= kFailuresBeforeLongInterval ? kLongRetryInterval
                                                         : kRetryInterval);
}

// The first time in a row that a start of ours came to nothing, another one
// is requested at once.
bool StartRecord::FirstEarlyEnd() {
  return state_.failures == 0 && !std::exchange(state_.early_end, true);
}

// Whether a start of ours ended soon again, before it answered a key.
bool StartRecord::EndedEarly(absl::Time now) {
  if (state_.ready_pid == 0) return false;
  NoteSteadyRun(now);
  const bool early =
      state_.ready_ours && !state_.typed && Ran(now) < kSteadyRun;
  state_.ready_pid = 0;
  return early && !FirstEarlyEnd();
}

StartRecord::Step StartRecord::Wait(const Patience& patience, absl::Time now) {
  const absl::Time end = state_.asked_at + kStartWait;
  absl::Duration limit = absl::ZeroDuration();
  if (patience.answer == Patience::kWait) {
    limit = std::min({patience.start_wait - state_.waited, end - now,
                      patience.deadline - now});
  }
  if (limit >= kLeast) return {Step::kWait, state_.start_pid, limit};
  // Nobody waits, but one that is ready now is used.
  if (state_.start_pid != 0 && state_.seen.announced) {
    const Step step = Try(state_.start_pid, kGlance, patience, now);
    if (step.kind == Step::kTry) return step;
  }
  if (now >= end) Fail(now);
  return {};
}

StartRecord::Step StartRecord::Try(uint32_t pid, absl::Duration at_most,
                                   const Patience& patience, absl::Time now) {
  const absl::Duration limit = std::min(at_most, patience.deadline - now);
  if (now - state_.tried_at < kLookInterval || limit < kLeast) return {};
  state_.tried_at = now;
  return {Step::kTry, pid, limit};
}

StartRecord::Step StartRecord::Asked(std::optional<uint32_t> pid,
                                     const Patience& patience, absl::Time now) {
  Begin(pid.value_or(0), /*ours=*/true, now);
  if (!pid.has_value()) {
    Fail(now);
    return {};
  }
  if (patience.answer != Patience::kWait) return {};
  return Wait(patience, now);
}

bool StartRecord::Finish(const Step& step, ConverterWait result,
                         absl::Time from, absl::Time now) {
  if (step.kind == Step::kWait) state_.waited += now - from;
  switch (result.end) {
    case ConverterWait::kReady:
      Ready(result.pid, now);
      return true;
    case ConverterWait::kEnded:
      state_.seen = {ConverterSeen::kNotRunning};
      if (state_.phase == Phase::kStarting) {
        if (state_.ours && !FirstEarlyEnd()) {
          Fail(now);
        } else {
          state_.phase = Phase::kIdle;
        }
      }
      return false;
    case ConverterWait::kProtected:
      return false;
    case ConverterWait::kTimeout:
      if (state_.phase == Phase::kStarting) {
        if (now >= state_.asked_at + kStartWait) Fail(now);
      } else if (state_.silent && state_.phase == Phase::kIdle &&
                 now - state_.silent_since.value_or(now) >= kStartWait) {
        state_.phase = Phase::kStuck;
      }
      return false;
  }
}

void StartRecord::Begin(uint32_t pid, bool ours, absl::Time now) {
  state_.phase = Phase::kStarting;
  state_.start_pid = pid;
  state_.ours = ours;
  state_.asked_at = now;
  state_.waited = absl::ZeroDuration();
  state_.counted = false;
  state_.tried_at = absl::InfinitePast();
}

void StartRecord::Ready(uint32_t pid, absl::Time now) {
  Heard(now);
  if (pid != state_.ready_pid) {
    // A request without a process ID yet can only have become this one.
    state_.ready_ours =
        state_.ours && (state_.start_pid == 0 || state_.start_pid == pid);
    state_.ready_pid = pid;
    state_.ready_at = now;
    state_.typed = false;
  }
  state_.phase = Phase::kIdle;
}

void StartRecord::Fail(absl::Time now) {
  if (!std::exchange(state_.counted, true)) ++state_.failures;
  state_.phase = Phase::kPausing;
  state_.failed_at = now;
}

bool StartRecord::Looks(const Patience& patience) const {
  return state_.phase == Phase::kStuck || state_.silent ||
         (state_.slow && !patience.full);
}

void StartRecord::Heard(absl::Time now) {
  state_.slow = false;
  state_.silent = false;
  if (!state_.silent_since) return;
  state_.ready_at += now - *state_.silent_since;
  state_.silent_since.reset();
}

absl::Duration StartRecord::Ran(absl::Time now) const {
  return state_.silent_since.value_or(now) - state_.ready_at;
}

void StartRecord::NoteSteadyRun(absl::Time now) {
  if (Ran(now) >= kSteadyRun) state_.early_end = false;
}

void StartRecord::Answered(uint32_t pid) {
  absl::MutexLock lock(mutex_);
  if (pid == 0) return;
  if (pid == state_.ready_pid && state_.phase == Phase::kIdle) {
    Heard(UptimeNow());
    return;
  }
  // Not one that was asked for in vain, unless it is that very process.
  if (state_.phase == Phase::kIdle) state_.ours = false;
  Ready(pid, UptimeNow());
}

void StartRecord::AnsweredKey() {
  absl::MutexLock lock(mutex_);
  state_.typed = true;
  state_.failures = 0;
  state_.early_end = false;
  state_.reported = false;
  state_.old_pid = 0;
}

void StartRecord::TimedOut(uint32_t pid, const Patience& patience,
                           absl::Time since) {
  absl::MutexLock lock(mutex_);
  if (pid == 0) return;
  if (pid != state_.ready_pid) {
    // It took the place of the one that is known, and answered nothing yet.
    state_.ours = false;
    Ready(pid, since);
  }
  if (!state_.silent_since) state_.silent_since = since;
  if (patience.cut_short) return;
  (patience.full ? state_.silent : state_.slow) = true;
}

StartRecord::Old StartRecord::MeetOld(uint32_t pid) const {
  absl::MutexLock lock(mutex_);
  if (state_.old_pid == 0) return Old::kEnd;
  if (state_.old_pid != pid) return Old::kPermanent;
  return UptimeNow() - state_.ended_at < kStartWait ? Old::kWait : Old::kForce;
}

void StartRecord::Ending(uint32_t pid) {
  absl::MutexLock lock(mutex_);
  State next;
  next.failures = state_.failures;
  next.reported = state_.reported;
  next.old_pid = pid;
  next.ended_at = UptimeNow();
  next.seen = {.state = ConverterSeen::kRunning, .pid = pid};
  state_ = next;
}

bool StartRecord::MustLook(const Patience& patience) const {
  absl::MutexLock lock(mutex_);
  return Looks(patience);
}

bool StartRecord::IsStuck() const {
  absl::MutexLock lock(mutex_);
  return state_.phase == Phase::kStuck;
}

bool StartRecord::MayComeLater() const {
  absl::MutexLock lock(mutex_);
  return state_.failures == 0 && state_.phase != Phase::kStuck &&
         state_.seen.state != ConverterSeen::kUnknown;
}

bool StartRecord::TakeReport() {
  absl::MutexLock lock(mutex_);
  if (state_.reported) return false;
  if (state_.phase != Phase::kStuck && state_.failures == 0) return false;
  state_.reported = true;
  return true;
}

bool StartRecord::TakePermanentReport() {
  absl::MutexLock lock(mutex_);
  return !std::exchange(state_.reported, true);
}

void StartRecord::ResetForTesting() {
  absl::MutexLock lock(mutex_);
  state_ = State();
}

}  // namespace mozc::client
