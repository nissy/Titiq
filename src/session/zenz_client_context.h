#ifndef MOZC_SESSION_ZENZ_CLIENT_CONTEXT_H_
#define MOZC_SESSION_ZENZ_CLIENT_CONTEXT_H_

#include "absl/strings/string_view.h"
#include "protocol/commands.pb.h"

namespace mozc {
namespace session {

// Non-owning raw context selected specifically for Zenz.
//
// Extended fields take precedence per side when present.  Presence, rather
// than non-emptiness, is used so an explicitly empty extended value can
// suppress generic fallback. This represents either a client-observed
// structural boundary or a deliberate decision not to expose platform text
// to Zenz.
struct ZenzClientContextView {
  absl::string_view preceding_text;
  absl::string_view following_text;
};

ZenzClientContextView GetZenzClientContextView(
    const commands::Context& context);

// The text before the cursor that Zenz is given: what the client reports
// (|client_preceding_text|), or, when it reports none, |committed_before|,
// the text the converter keeps as committed just before.
//
// Many applications do not tell an input method what precedes the cursor, or
// say that nothing does. Mozc then still converts with what it committed
// itself, and without this Zenz would read the same reading as the start of
// a text: after a committed 彼, はいしゃです is は医者です for Mozc but
// 歯医者です for Zenz.
absl::string_view ResolveZenzPrecedingText(
    absl::string_view client_preceding_text,
    absl::string_view committed_before);

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_CLIENT_CONTEXT_H_
