#ifndef MOZC_SESSION_ZENZ_CONTEXT_ASSEMBLER_H_
#define MOZC_SESSION_ZENZ_CONTEXT_ASSEMBLER_H_

#include <cstddef>
#include <string>

#include "absl/strings/string_view.h"
#include "session/zenz_context_sanitizer.h"
#include "session/zenz_context_selector.h"

namespace mozc {
namespace session {

// The text before the cursor as Zenz may read it.
//
// |prompt_context| contains only text which passed the Zenz context sanitizer.
// Raw surrounding text is intentionally not retained here.
struct ZenzAssembledContext {
  std::string prompt_context;
  std::string context_class;
  bool allowed_for_prompt = false;
  bool allowed_for_learning = false;
  std::string reason;
};

// Selects and sanitizes the text before the cursor for Zenz.
//
// Selection is intentionally performed before privacy/language sanitization:
// the current paragraph is kept, the last |max_chars| Unicode characters of
// it are taken, and only that selected text is passed to
// ZenzContextSanitizer. This keeps structural selection separate from privacy
// and script policy.
class ZenzContextAssembler {
 public:
  ZenzAssembledContext Assemble(absl::string_view preceding_text,
                                size_t max_chars) const;

 private:
  ZenzContextSelector selector_;
  ZenzContextSanitizer sanitizer_;
};

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_CONTEXT_ASSEMBLER_H_
