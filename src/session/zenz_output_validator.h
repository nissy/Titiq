#ifndef MOZC_SESSION_ZENZ_OUTPUT_VALIDATOR_H_
#define MOZC_SESSION_ZENZ_OUTPUT_VALIDATOR_H_

#include <string>

#include "absl/strings/string_view.h"

namespace mozc {
namespace session {

class ZenzOutputValidator {
 public:
  // Rejects a strict prefix/suffix of Mozc's complete visible conversion.
  // This cheap guard detects obvious omissions, not arbitrary semantic loss.
  static bool IsObviousSurfaceTruncation(
      absl::string_view mozc_value, absl::string_view candidate_value);

  // Restores user-visible symbol style that Zenz may normalize. This preserves
  // the user's current composition style instead of normalizing to either
  // fullwidth or ASCII: if the key or original Mozc value used Japanese-width
  // punctuation, ASCII-normalized Zenz punctuation is restored; if the source
  // used ASCII punctuation, fullwidth Zenz punctuation is restored to ASCII.
  static std::string RestoreUserVisibleSymbolStyle(
      absl::string_view key,
      absl::string_view mozc_value,
      absl::string_view zenz_value);
};

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_OUTPUT_VALIDATOR_H_
