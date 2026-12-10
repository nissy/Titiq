#ifndef MOZC_SESSION_ZENZ_CLIENT_CONTEXT_H_
#define MOZC_SESSION_ZENZ_CLIENT_CONTEXT_H_

#include "absl/strings/string_view.h"
#include "protocol/commands.pb.h"

namespace mozc {
namespace session {

// The text before the cursor that Zenz is given.
//
// The client's text comes first: Context::zenz_preceding_text when it is
// present, otherwise the generic Context::preceding_text. Presence, rather
// than non-emptiness, decides which one is used, so an explicitly empty
// zenz_preceding_text suppresses the generic text. This represents either a
// client-observed structural boundary or a deliberate decision not to expose
// platform text to Zenz.
//
// When the client reports no text, |committed_before|, the text the converter
// keeps as committed just before, is used. Many applications do not tell an
// input method what precedes the cursor, or say that nothing does. Mozc then
// still converts with what it committed itself, and without this Zenz would
// read the same reading as the start of a text: after a committed 彼,
// はいしゃです is は医者です for Mozc but 歯医者です for Zenz.
absl::string_view GetZenzPrecedingText(const commands::Context& context,
                                       absl::string_view committed_before);

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_CLIENT_CONTEXT_H_
