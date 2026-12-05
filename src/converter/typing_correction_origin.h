// Copyright 2026, Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_CONVERTER_TYPING_CORRECTION_ORIGIN_H_
#define MOZC_CONVERTER_TYPING_CORRECTION_ORIGIN_H_

#include <cstdint>
#include <optional>

namespace mozc::converter {
// Identifies the observed alias even when displayed inside a larger segment.
// The revision prevents stale candidate windows from changing newer learning.
struct TypingCorrectionOrigin {
  uint64_t source;
  uint32_t revision;
  std::optional<uint64_t> compound;
};
}  // namespace mozc::converter
#endif  // MOZC_CONVERTER_TYPING_CORRECTION_ORIGIN_H_
