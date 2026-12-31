#include "session/zenz_confidence_gate.h"

#include "absl/strings/string_view.h"
#include "base/util.h"

namespace mozc::session {

bool IsZenzKanjiPair(absl::string_view value) {
  return Util::CharsLen(value) == 2 && Util::IsScriptType(value, Util::KANJI);
}

float ZenzConfidenceMarginFor(absl::string_view key, bool has_left_context,
                              absl::string_view initial_word) {
  if (Util::CharsLen(key) > kZenzConfidenceShortKeyChars)
    return kZenzConfidenceMargin;
  if (!has_left_context) return kZenzConfidenceMarginShortWithoutContext;
  // A preceding phrase can disambiguate a short kanji word. Allow a
  // smaller lead to propose a spelling, never to accept the replacement.
  constexpr float kContextualKanjiMargin = 0.5f;
  return IsZenzKanjiPair(initial_word) ? kContextualKanjiMargin
                                       : kZenzConfidenceMargin;
}

}  // namespace mozc::session
