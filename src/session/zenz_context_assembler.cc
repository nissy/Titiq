#include "session/zenz_context_assembler.h"

#include <cstddef>
#include <string>

#include "absl/strings/string_view.h"

namespace mozc {
namespace session {

ZenzAssembledContext ZenzContextAssembler::Assemble(
    const absl::string_view preceding_text, const size_t max_chars) const {
  const ZenzContextSanitizationResult sanitized = sanitizer_.SanitizeForZenz(
      selector_.SelectLeft(preceding_text, max_chars), max_chars);

  ZenzAssembledContext result;
  result.prompt_context =
      sanitized.allowed_for_prompt ? sanitized.sanitized_context : std::string();
  result.context_class = sanitized.context_class;
  result.allowed_for_prompt = sanitized.allowed_for_prompt;
  result.allowed_for_learning = sanitized.allowed_for_learning;
  result.reason = sanitized.reason;
  return result;
}

}  // namespace session
}  // namespace mozc
