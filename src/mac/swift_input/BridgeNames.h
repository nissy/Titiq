// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SWIFT_INPUT_BRIDGE_NAMES_H_
#define MOZC_MAC_SWIFT_INPUT_BRIDGE_NAMES_H_

#include <optional>

#import "mac/swift_input/BridgeTypes.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"

// The only place where the protobuf enums that cross to Swift meet the
// bridge's own (#345, #356): case by case, by name, never by number. Every
// switch lists all the cases of its enum, the protobuf's too, with no
// fallback case: a case added on either side fails the build
// (-Werror=switch).
namespace titiq::names {

inline std::optional<TitiqInputMode> InputMode(mozc::commands::CompositionMode mode) {
  switch (mode) {
    case mozc::commands::DIRECT: return TitiqInputModeDirect;
    case mozc::commands::HIRAGANA: return TitiqInputModeHiragana;
    case mozc::commands::FULL_KATAKANA: return TitiqInputModeFullKatakana;
    case mozc::commands::HALF_ASCII: return TitiqInputModeHalfASCII;
    case mozc::commands::FULL_ASCII: return TitiqInputModeFullASCII;
    case mozc::commands::HALF_KATAKANA: return TitiqInputModeHalfKatakana;
    case mozc::commands::NUM_OF_COMPOSITIONS: return std::nullopt;  // Not a mode.
  }
  return std::nullopt;
}

inline mozc::commands::CompositionMode CompositionMode(TitiqInputMode mode) {
  switch (mode) {
    case TitiqInputModeDirect: return mozc::commands::DIRECT;
    case TitiqInputModeHiragana: return mozc::commands::HIRAGANA;
    case TitiqInputModeFullKatakana: return mozc::commands::FULL_KATAKANA;
    case TitiqInputModeHalfASCII: return mozc::commands::HALF_ASCII;
    case TitiqInputModeFullASCII: return mozc::commands::FULL_ASCII;
    case TitiqInputModeHalfKatakana: return mozc::commands::HALF_KATAKANA;
  }
}

inline std::optional<TitiqCandidateCategory> CandidateCategory(mozc::commands::Category category) {
  switch (category) {
    case mozc::commands::CONVERSION: return TitiqCandidateCategoryConversion;
    case mozc::commands::PREDICTION: return TitiqCandidateCategoryPrediction;
    case mozc::commands::SUGGESTION: return TitiqCandidateCategorySuggestion;
    case mozc::commands::TRANSLITERATION: return TitiqCandidateCategoryTransliteration;
    case mozc::commands::USAGE: return TitiqCandidateCategoryUsage;
  }
  return std::nullopt;
}

inline mozc::commands::Category Category(TitiqCandidateCategory category) {
  switch (category) {
    case TitiqCandidateCategoryConversion: return mozc::commands::CONVERSION;
    case TitiqCandidateCategoryPrediction: return mozc::commands::PREDICTION;
    case TitiqCandidateCategorySuggestion: return mozc::commands::SUGGESTION;
    case TitiqCandidateCategoryTransliteration: return mozc::commands::TRANSLITERATION;
    case TitiqCandidateCategoryUsage: return mozc::commands::USAGE;
  }
}

// The reply's error, or nothing when it gives none. A code this protobuf does
// not name is parsed into the unknown fields (proto2), and has_error_code()
// then answers false: it is a failure, never the absence that reads as
// success.
inline std::optional<TitiqReplyError> ReplyError(const mozc::commands::Output &output) {
  if (!output.has_error_code()) {
    const auto &unknown = output.unknown_fields();
    for (int i = 0; i < unknown.field_count(); ++i) {
      if (unknown.field(i).number() == mozc::commands::Output::kErrorCodeFieldNumber) {
        return TitiqReplyErrorOther;
      }
    }
    return std::nullopt;
  }
  switch (output.error_code()) {
    case mozc::commands::Output::SESSION_SUCCESS: return TitiqReplyErrorSuccess;
    case mozc::commands::Output::SESSION_FAILURE: return TitiqReplyErrorFailure;
    case mozc::commands::Output::RESTORE_FAILED: return TitiqReplyErrorRestoreFailed;
  }
  return TitiqReplyErrorOther;
}

}  // namespace titiq::names

#endif  // MOZC_MAC_SWIFT_INPUT_BRIDGE_NAMES_H_
