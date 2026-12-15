// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_MAC_SWIFT_INPUT_CANDIDATE_PREPARED_SESSION_EVAL_H_
#define MOZC_MAC_SWIFT_INPUT_CANDIDATE_PREPARED_SESSION_EVAL_H_

#include <cstdint>

namespace mozc {

class SessionHandler;
namespace commands {
class Command;
class Input;
}  // namespace commands

namespace mac_candidate {

enum class PreparedRequestKind { kUnsupported, kCreate, kOn, kKey, kDelete };
PreparedRequestKind ClassifyPreparedRequest(const commands::Input& input);

enum class PreparedEvalResult {
  kRejectedBeforeEval,
  kEngineRejected,
  kInvalidReply,
  kReply,
};

// The caller already owns the authenticated request, serialization order and
// bound Session ID (0 only when opening). This is not an admission/transport
// API. On each call the engine is evaluated at most once. Only kReply leaves
// output in command; the existing prepared client still validates that reply.
PreparedEvalResult EvaluatePreparedRequest(SessionHandler& handler,
                                           uint64_t bound_session,
                                           commands::Command& command);

}  // namespace mac_candidate
}  // namespace mozc

#endif  // MOZC_MAC_SWIFT_INPUT_CANDIDATE_PREPARED_SESSION_EVAL_H_
