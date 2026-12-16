// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_MAC_SWIFT_INPUT_CANDIDATE_CLOSED_XPC_FIXED_MOZC_TRIAL_H_
#define MOZC_MAC_SWIFT_INPUT_CANDIDATE_CLOSED_XPC_FIXED_MOZC_TRIAL_H_

#include <functional>

namespace mozc::mac_candidate {

// Helper-only. Caller has claimed one real anonymous XPC request. No inputs,
// profile paths, session handles or text cross this interface.
bool RunFixedMozcTrial(const std::function<bool()>& live);

}  // namespace mozc::mac_candidate
#endif  // MOZC_MAC_SWIFT_INPUT_CANDIDATE_CLOSED_XPC_FIXED_MOZC_TRIAL_H_
