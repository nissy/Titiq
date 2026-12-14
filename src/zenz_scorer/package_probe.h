// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_ZENZ_SCORER_PACKAGE_PROBE_H_
#define MOZC_ZENZ_SCORER_PACKAGE_PROBE_H_

#include <cstdint>

namespace mozc::zenz_scorer {

inline constexpr uint32_t kProbeGeneration = 0x5A4E5A31;
inline constexpr uint32_t kProbeTimeoutMsec = 30000;

// Uses a connected socket owned by the caller. Never launches the scorer.
bool VerifyPackagedScorer(int fd);

}  // namespace mozc::zenz_scorer
#endif  // MOZC_ZENZ_SCORER_PACKAGE_PROBE_H_
