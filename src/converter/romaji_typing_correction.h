// Copyright 2026, Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_CONVERTER_ROMAJI_TYPING_CORRECTION_H_
#define MOZC_CONVERTER_ROMAJI_TYPING_CORRECTION_H_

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
  std::string reading;
  std::string value;
};

// Scores a bounded set of single-key edits in the current conversion context.
std::vector<RomajiCorrection> FindRomajiTypingCorrections(
    const ConversionRequest& request, const Segments& original,
    const ImmutableConverterInterface& converter, const Connector& connector,
    const prediction::UserHistoryStorage& history,
    absl::Span<const prediction::UserHistoryStorage::CorrectionSpan> learned);

}  // namespace mozc::converter

#endif  // MOZC_CONVERTER_ROMAJI_TYPING_CORRECTION_H_
