// Copyright 2026, Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_CONVERTER_ROMAJI_TYPING_CORRECTION_H_
#define MOZC_CONVERTER_ROMAJI_TYPING_CORRECTION_H_

#include <cstddef>
#include <string>
#include <vector>

#include "absl/types/span.h"
#include "converter/connector.h"
#include "converter/immutable_converter_interface.h"
#include "converter/segments.h"
#include "prediction/user_history_storage.h"
#include "request/conversion_request.h"

namespace mozc::converter {

struct RomajiCorrection {
  // The literal reading covered by this correction, from the start of the key.
  std::string source;
  // The corrected reading and its conversion for the same span.
  std::string reading;
  std::string value;
  // Number of leading conversion segments covered by `source`.
  size_t segment_count = 0;
};

// Scores a bounded set of single-key edits in the current conversion context.
// Every edit lies outside the `learned` spans.
// A correction covers the leading conversion segments up to the first
// segment boundary after the edit that both conversions share, so that the
// following segments keep their own candidates.
// An edit whose typed keys lie inside one known word of the literal
// conversion is never offered: the user typed that word on purpose.
std::vector<RomajiCorrection> FindRomajiTypingCorrections(
    const ConversionRequest& request, const Segments& original,
    const ImmutableConverterInterface& converter, const Connector& connector,
    const prediction::UserHistoryStorage& history,
    absl::Span<const prediction::UserHistoryStorage::CorrectionSpan> learned,
    // Indices of `learned` spans whose corrected reading replaces the literal
    // one in every probe, so that a guess keeps an accepted correction.
    absl::Span<const size_t> applied = {});

}  // namespace mozc::converter

#endif  // MOZC_CONVERTER_ROMAJI_TYPING_CORRECTION_H_
