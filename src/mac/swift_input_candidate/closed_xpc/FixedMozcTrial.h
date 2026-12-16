// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_MAC_SWIFT_INPUT_CANDIDATE_CLOSED_XPC_FIXED_MOZC_TRIAL_H_
#define MOZC_MAC_SWIFT_INPUT_CANDIDATE_CLOSED_XPC_FIXED_MOZC_TRIAL_H_

#include <cstdint>
#include <functional>
#include <memory>

namespace mozc::commands { class Output; }
namespace mozc::mac_candidate {

enum class FixedStep : uint64_t { kOpen = 2, kLetter, kReturn, kDelete };

// One worker with an isolated profile/Session. No client-supplied key, path
// or Session ID. Each call is on the same serial worker after its XPC claim.
class FixedMozcTrial {
 public:
  FixedMozcTrial();
  ~FixedMozcTrial();
  FixedMozcTrial(const FixedMozcTrial&) = delete;
  FixedMozcTrial& operator=(const FixedMozcTrial&) = delete;
  bool Evaluate(FixedStep step, const std::function<bool()>& live, commands::Output& output);

 private:
  struct State;
  std::unique_ptr<State> state_;
};

}  // namespace mozc::mac_candidate
#endif  // MOZC_MAC_SWIFT_INPUT_CANDIDATE_CLOSED_XPC_FIXED_MOZC_TRIAL_H_
