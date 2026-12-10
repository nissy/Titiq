// Copyright 2026
// Licensed under the same terms as Mozc.

#ifndef MOZC_SESSION_ZENZ_CONTEXT_REQUEST_H_
#define MOZC_SESSION_ZENZ_CONTEXT_REQUEST_H_

#include <cstdint>

#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"

namespace mozc {
namespace session {

// Returns how many characters before the cursor a platform client should read
// for Zenz for an upcoming client-context snapshot, or 0 for none.
//
// The length is capped independently from Session's semantic selector
// configuration so a malformed/manual config cannot cause an unbounded
// synchronous platform read.
//
// `may_snapshot_client_context` should be true only while the current session
// can enter the precomposition path that snapshots client surrounding text.
// PASSWORD fields never request extended surrounding text.
uint32_t GetZenzPrecedingTextRequestLength(
    const config::Config& config,
    commands::Context::InputFieldType input_field_type,
    bool may_snapshot_client_context);

// Sets Output::zenz_preceding_text_request_length only when |length| is
// nonzero. The field is cleared first, making this safe for reused Output
// objects.
void AttachZenzPrecedingTextRequest(uint32_t length, commands::Output* output);

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_CONTEXT_REQUEST_H_
