#include "session/zenz_client_context.h"

#include "absl/strings/string_view.h"
#include "protocol/commands.pb.h"

namespace mozc {
namespace session {

absl::string_view GetZenzPrecedingText(
    const commands::Context& context,
    const absl::string_view committed_before) {
  const absl::string_view client_text =
      context.has_zenz_preceding_text()
          ? absl::string_view(context.zenz_preceding_text())
          : absl::string_view(context.preceding_text());
  return client_text.empty() ? committed_before : client_text;
}

}  // namespace session
}  // namespace mozc
