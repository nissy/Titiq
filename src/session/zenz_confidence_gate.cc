#include "session/zenz_confidence_gate.h"

#include <algorithm>
#include <cstddef>
#include <optional>
#include <vector>

#include "absl/strings/match.h"
#include "absl/strings/string_view.h"
#include "base/util.h"
#include "zenz/zenz_token_info.h"

namespace mozc::session {
namespace {

// The end of the generated text: the end-of-text token, one of Zenz's
// control characters (U+EE00..U+EE0F), or a line break.
bool IsEndToken(absl::string_view bytes) {
  if (bytes.empty() || bytes[0] == '\n' || bytes[0] == '\r') {
    return true;
  }
  return bytes.size() >= 3 && bytes[0] == '\xEE' && bytes[1] == '\xB8' &&
         static_cast<unsigned char>(bytes[2]) >= 0x80 &&
         static_cast<unsigned char>(bytes[2]) <= 0x8F;
}

// Whether a candidate token continues `rest` of Mozc's value.
bool ContinuesMozc(absl::string_view candidate, absl::string_view rest) {
  if (IsEndToken(candidate)) {
    return rest.empty();
  }
  return !rest.empty() && absl::StartsWith(rest, candidate);
}

// Whether the chosen tokens, up to the first end, spell `value` exactly.
// llama-server may hold back half a character and report it with a later
// token; then the tokens are not where the text is, and nothing is measured.
bool SpellsValue(const std::vector<zenz::ZenzTokenInfo>& tokens,
                 absl::string_view value) {
  size_t position = 0;
  for (const zenz::ZenzTokenInfo& token : tokens) {
    if (IsEndToken(token.bytes)) {
      break;
    }
    if (!absl::StartsWith(value.substr(position), token.bytes)) {
      return false;
    }
    position += token.bytes.size();
  }
  return position == value.size();
}

}  // namespace

std::optional<ZenzDivergence> MeasureZenzDivergence(
    const std::vector<zenz::ZenzTokenInfo>& tokens,
    absl::string_view zenz_value, absl::string_view mozc_value) {
  if (!SpellsValue(tokens, zenz_value)) {
    return std::nullopt;
  }
  size_t position = 0;
  for (const zenz::ZenzTokenInfo& token : tokens) {
    const absl::string_view rest = mozc_value.substr(position);
    if (ContinuesMozc(token.bytes, rest)) {
      if (IsEndToken(token.bytes)) {
        return std::nullopt;  // Both ended together: no difference.
      }
      position += token.bytes.size();
      continue;
    }
    if (token.top.empty()) {
      return std::nullopt;
    }
    std::optional<float> mozc_logprob;
    float lowest = token.top.front().logprob;
    for (const zenz::ZenzTokenAlternative& alternative : token.top) {
      lowest = std::min(lowest, alternative.logprob);
      if (ContinuesMozc(alternative.bytes, rest)) {
        mozc_logprob = std::max(mozc_logprob.value_or(alternative.logprob),
                                alternative.logprob);
      }
    }
    ZenzDivergence divergence;
    divergence.mozc_offset = position;
    divergence.mozc_seen = mozc_logprob.has_value();
    divergence.margin =
        std::max(0.0f, token.logprob - mozc_logprob.value_or(lowest));
    return divergence;
  }
  return std::nullopt;
}

float ZenzConfidenceMarginFor(absl::string_view key, bool has_left_context) {
  if (!has_left_context &&
      Util::CharsLen(key) <= kZenzConfidenceShortKeyChars) {
    return kZenzConfidenceMarginShortWithoutContext;
  }
  return kZenzConfidenceMargin;
}

}  // namespace mozc::session
