// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_CLIENT_START_RECORD_H_
#define MOZC_CLIENT_START_RECORD_H_

#include <cstdint>
#include <functional>
#include <optional>

#include "absl/base/thread_annotations.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/time.h"
#include "client/client_interface.h"

namespace mozc::client {

// Time that stands still while the system sleeps, as the converter does.
absl::Time UptimeNow();
// nullptr restores the real clock.
void SetUptimeForTesting(std::function<absl::Time()> clock);

// A clock that runs only while this process starts, waits for or talks to the
// converter for a client with a Patience. Every such client uses it from the
// main thread, and none of them runs in the middle of another's request.
class ConverterTime {
 public:
  static absl::Time Now();

  // Runs the clock while it exists.
  class Running {
   public:
    Running();
    ~Running();
    Running(const Running&) = delete;
    Running& operator=(const Running&) = delete;
  };
};

// What this process knows about starting the converter (#478). All input
// fields share it, so one that cannot start is neither waited for nor
// requested again by each of them. Only clients with a Patience use it.
//
// It never waits, sends or shows anything while it holds its lock.
class StartRecord {
 public:
  struct Request {
    ServerLauncherInterface& launcher;
    const ClientInterface& client;
    Patience patience;
    const std::function<bool()>& is_protected;
  };

  static StartRecord& Get();

  // Whether the converter can be called now. Requests a start and waits for
  // it as far as |request| allows. All events together wait kKeyWait for one
  // start, and the start may take kStartWait.
  bool Connect(const Request& request);

  // A converter with this process ID answered something.
  void Answered(uint32_t pid);
  // It answered a key the user typed, or what was held for it is shown: only
  // this ends a row of failures.
  void AnsweredKey();
  // A request that was sent to it at |since| used up all of |patience|.
  // A mark can follow, unless the patience was cut short. It belongs to that
  // converter, lasts until it answers, and makes MustLook true:
  //   slow    A brief patience was used up. Only for its like.
  //   silent  A full one was. For all.
  // One that is silent for kStartWait, and does not answer a look, is stuck.
  void TimedOut(uint32_t pid, const Patience& patience, absl::Time since);
  // Whether to see if it answers at all before anything is sent to it.
  bool MustLook(const Patience& patience) const;
  // What to do about a converter of an old version.
  enum class Old {
    kEnd,        // Ask it to end.
    kForce,      // It was asked, and did not.
    kWait,       // It is about to end.
    kPermanent,  // The one that took its place is old as well.
  };
  Old MeetOld(uint32_t pid) const;
  // It was told to end. Until it did, it is not one that can be called. What
  // is asked for then starts the next one.
  void Ending(uint32_t pid);

  bool IsStuck() const;
  // Whether it may still answer: nothing failed so far.
  bool MayComeLater() const;
  // Whether to tell the user now. True once in a row of failures.
  bool TakeReport();
  // The same for a converter that no new start would change.
  bool TakePermanentReport();

  void ResetForTesting();

 private:
  enum class Phase {
    kIdle,      // Runs, or nothing was requested.
    kStarting,  // Has a process or a request, and has not answered yet.
    kPausing,   // Failed. Not requested again before the interval is over.
    kStuck,     // Runs but does not answer.
  };
  struct State {
    Phase phase = Phase::kIdle;
    int failures = 0;
    // One start adds one failure at most.
    bool counted = false;
    // One start of ours came to nothing. The next is not a failure yet.
    bool early_end = false;
    bool reported = false;

    // The start that is, or was, waited for.
    uint32_t start_pid = 0;
    bool ours = false;
    absl::Time asked_at = absl::InfinitePast();
    absl::Duration waited = absl::ZeroDuration();

    // The converter that answered.
    uint32_t ready_pid = 0;
    bool ready_ours = false;
    bool typed = false;
    absl::Time ready_at = absl::InfinitePast();
    bool slow = false;
    bool silent = false;
    // The first request that it did not answer, until it answers one.
    std::optional<absl::Time> silent_since;

    // One of an old version that was told to end, until a key was answered.
    uint32_t old_pid = 0;
    absl::Time ended_at = absl::InfinitePast();

    absl::Time failed_at = absl::InfinitePast();
    absl::Time looked_at = absl::InfinitePast();
    absl::Time tried_at = absl::InfinitePast();
    ConverterSeen seen;
  };
  struct Step {
    enum Kind { kFail, kConnected, kAsk, kWait, kTry };
    Kind kind = kFail;
    uint32_t pid = 0;
    absl::Duration limit = absl::ZeroDuration();
  };

  ConverterSeen Look(ServerLauncherInterface& launcher);
  Step Decide(const ConverterSeen& seen, const Patience& patience,
              absl::Time now) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  Step MeetEnding(absl::Time now) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  Step MeetRunning(const ConverterSeen& seen, const Patience& patience,
                   absl::Time now) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  Step MeetGone(const Patience& patience, absl::Time now)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool PauseIsOver(absl::Time now) const ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool FirstEarlyEnd() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool EndedEarly(absl::Time now) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  Step Wait(const Patience& patience, absl::Time now)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  Step Try(uint32_t pid, absl::Duration at_most, const Patience& patience,
           absl::Time now) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  Step Asked(std::optional<uint32_t> pid, const Patience& patience,
             absl::Time now) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool Finish(const Step& step, ConverterWait result, absl::Time from,
              absl::Time now) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void Begin(uint32_t pid, bool ours, absl::Time now)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void Ready(uint32_t pid, absl::Time now)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void Fail(absl::Time now) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  bool Looks(const Patience& patience) const
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void Heard(absl::Time now) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  // How long it ran, without the time in which it did not answer.
  absl::Duration Ran(absl::Time now) const
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void NoteSteadyRun(absl::Time now) ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);

  mutable absl::Mutex mutex_;
  State state_ ABSL_GUARDED_BY(mutex_);
};

}  // namespace mozc::client

#endif  // MOZC_CLIENT_START_RECORD_H_
