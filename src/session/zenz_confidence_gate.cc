#include "session/zenz_confidence_gate.h"

#include "absl/strings/string_view.h"
#include "base/util.h"

namespace mozc::session {

float ZenzConfidenceMarginFor(absl::string_view key, bool has_left_context) {
  if (!has_left_context &&
      Util::CharsLen(key) <= kZenzConfidenceShortKeyChars) {
    return kZenzConfidenceMarginShortWithoutContext;
  }
  return kZenzConfidenceMargin;
}

}  // namespace mozc::session
