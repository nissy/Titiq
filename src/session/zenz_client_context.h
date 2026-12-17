#ifndef MOZC_SESSION_ZENZ_CLIENT_CONTEXT_H_
#define MOZC_SESSION_ZENZ_CLIENT_CONTEXT_H_

#include "absl/strings/string_view.h"
#include "protocol/commands.pb.h"

namespace mozc {
namespace session {

// The text before the cursor that Zenz is given. Live conversion, Space and
// reconversion all decide it here.
//
// When the application answered, its text is used: Context::zenz_preceding_text
// when present, otherwise Context::preceding_text. Presence, not
// non-emptiness, decides: an answer that there is nothing before the cursor
// (the client sends both empty, as at the start of a text) gives Zenz nothing,
// and the text committed somewhere else is not put in its place.
//
// When the application could not answer (no cursor position, nothing read, an
// exception, or an application the client does not ask), the client sends
// neither. Only for ordinary input does the caller provide |committed_before|,
// what the converter keeps as just committed: after a committed 彼,
// はいしゃです is は医者です for Mozc, and Zenz should read the same. In a
// selection edit an unavailable answer stays unavailable; the last commit may
// be elsewhere. The converter keeps history only while it is still right before
// the cursor: the client changes Context::revision when the input field changes
// or a key goes to the application (a cursor key, a deletion), and the
// converter then forgets it (EngineConverter:: OnStartComposition).
absl::string_view GetZenzPrecedingText(const commands::Context& context,
                                       absl::string_view committed_before);

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_CLIENT_CONTEXT_H_
