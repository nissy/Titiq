#ifndef MOZC_SESSION_ZENZ_CONTEXT_SELECTOR_H_
#define MOZC_SESSION_ZENZ_CONTEXT_SELECTOR_H_

#include <cstddef>
#include <string>

#include "absl/strings/string_view.h"

namespace mozc {
namespace session {

// Selects linguistically useful preceding text before privacy/language
// sanitization:
//
//   * a blank line is a strong discourse/paragraph boundary;
//   * a single line break is soft and may be crossed;
//   * sentence-ending punctuation is not itself a hard boundary because
//     preceding discourse is useful for Japanese topic/anaphora resolution;
//   * the final character budget is taken from the right edge.
class ZenzContextSelector {
 public:
  std::string SelectLeft(
      absl::string_view text,
      size_t max_chars) const;
};

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_CONTEXT_SELECTOR_H_
