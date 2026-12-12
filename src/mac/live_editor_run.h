// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_LIVE_EDITOR_RUN_H_
#define MOZC_MAC_LIVE_EDITOR_RUN_H_

#include <deque>
#include <string>
#include <vector>

namespace mozc::mac::live_editor {

// Kept separate from a failed check (1), a startup error (2), and a child
// whose parent exited (3). A safety failure always ends the entire run.
constexpr int kSafetyStop = 4;

struct Attempt {
  std::string name;
  bool retry = false;
};

// A retry can only follow an ordinary failed check from a parallel run.
// Do not turn a crash, missing record or safety failure into a passing run.
class ScenarioQueue {
 public:
  ScenarioQueue(const std::vector<std::string>& names, int jobs)
      : parallel_(jobs > 1) {
    for (const auto& name : names) pending_.push_back({name});
  }

  bool CanLaunch(int active) const {
    return !stopped_ && !pending_.empty() &&
           (!pending_.front().retry || active == 0);
  }

  Attempt Take() {
    Attempt next = pending_.front();
    pending_.pop_front();
    return next;
  }

  // Returns true when the result must be reported now. The parent always
  // drains running children, even after a stop.
  bool Finish(const Attempt& attempt, int code, const std::string& status) {
    if (code == kSafetyStop) Stop();
    if (!stopped_ && parallel_ && !attempt.retry && code == 1 && status == "FAIL") {
      pending_.push_back({attempt.name, true});
      return false;
    }
    return true;
  }

  void Stop() { stopped_ = true; }
  bool stopped() const { return stopped_; }
  const std::deque<Attempt>& pending() const { return pending_; }

 private:
  std::deque<Attempt> pending_;
  const bool parallel_;
  bool stopped_ = false;
};

}  // namespace mozc::mac::live_editor

#endif  // MOZC_MAC_LIVE_EDITOR_RUN_H_
