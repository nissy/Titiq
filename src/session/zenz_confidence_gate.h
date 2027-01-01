#ifndef MOZC_SESSION_ZENZ_CONFIDENCE_GATE_H_
#define MOZC_SESSION_ZENZ_CONFIDENCE_GATE_H_

#include <cstddef>

#include "absl/strings/string_view.h"

namespace mozc::session {

// The margin Zenz needs to replace Mozc's text.  A short reading typed with
// nothing before it gives Zenz the least to go on, so it needs more.
inline constexpr float kZenzConfidenceMargin = 1.0f;
inline constexpr float kZenzConfidenceMarginShortWithoutContext = 2.0f;
inline constexpr size_t kZenzConfidenceShortKeyChars = 8;

// Both the original and the proposed spelling must be a two-kanji word.
bool IsZenzKanjiPair(absl::string_view value);

// Pass a plain dictionary word only for the initial check of an exact reading.
float ZenzConfidenceMarginFor(absl::string_view key, bool has_left_context,
                              absl::string_view initial_word = {});

}  // namespace mozc::session

#endif  // MOZC_SESSION_ZENZ_CONFIDENCE_GATE_H_
