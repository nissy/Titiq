// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_CONVERTER_PARTICLE_READING_H_
#define MOZC_CONVERTER_PARTICLE_READING_H_

#include "absl/strings/string_view.h"

namespace mozc::converter {

// Conservative single-kana set, in reading search order.
inline constexpr absl::string_view kParticleReadings[] = {
    "は", "が", "を", "に", "で", "と", "も", "へ", "の"};

constexpr bool IsParticleReading(absl::string_view key) {
  for (const auto particle : kParticleReadings) {
    if (key == particle) return true;
  }
  return false;
}

}  // namespace mozc::converter

#endif  // MOZC_CONVERTER_PARTICLE_READING_H_
