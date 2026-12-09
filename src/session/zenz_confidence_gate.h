#ifndef MOZC_SESSION_ZENZ_CONFIDENCE_GATE_H_
#define MOZC_SESSION_ZENZ_CONFIDENCE_GATE_H_

#include <cstddef>
#include <optional>
#include <vector>

#include "absl/strings/string_view.h"
#include "zenz/zenz_token_info.h"

namespace mozc::session {

// How strongly Zenz preferred its own text over Mozc's where the two first
// part.  Zenz writes greedily, so at that position its chosen token is the
// most likely one, and Mozc's continuation is one of the other candidates.
struct ZenzDivergence {
  // Byte offset in Mozc's value where Zenz's text first differs.
  size_t mozc_offset = 0;
  // Natural-log probability of Zenz's choice minus that of Mozc's
  // continuation at the same position; 0 or more.
  float margin = 0.0f;
  // False when Mozc's continuation was not among the reported candidates:
  // `margin` is then measured against the least likely reported candidate,
  // so the true margin is at least this.
  bool mozc_seen = false;
};

// Finds where the generated `tokens` first differ from `mozc_value` and
// measures Zenz's margin there.  Returns nullopt when they do not differ, when
// the tokens do not spell `zenz_value` (the text Zenz returned) up to their
// end, or when they do not show the position (they end first, or the position
// has no candidates).
std::optional<ZenzDivergence> MeasureZenzDivergence(
    const std::vector<zenz::ZenzTokenInfo>& tokens,
    absl::string_view zenz_value, absl::string_view mozc_value);

// The margin Zenz needs to replace Mozc's text.  A short reading typed with
// nothing before it gives Zenz the least to go on, so it needs more.
inline constexpr float kZenzConfidenceMargin = 1.0f;
inline constexpr float kZenzConfidenceMarginShortWithoutContext = 2.0f;
inline constexpr size_t kZenzConfidenceShortKeyChars = 8;

float ZenzConfidenceMarginFor(absl::string_view key, bool has_left_context);

}  // namespace mozc::session

#endif  // MOZC_SESSION_ZENZ_CONFIDENCE_GATE_H_
