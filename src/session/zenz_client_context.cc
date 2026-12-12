#include "session/zenz_client_context.h"

#include "absl/strings/string_view.h"
#include "protocol/commands.pb.h"

namespace mozc {
namespace session {

absl::string_view GetZenzPrecedingText(
    const commands::Context& context,
    const absl::string_view committed_before) {
  if (context.has_zenz_preceding_text()) {
    return context.zenz_preceding_text();
  }
  if (context.has_preceding_text()) {
    return context.preceding_text();
  }
  return committed_before;
}

}  // namespace session
}  // namespace mozc
