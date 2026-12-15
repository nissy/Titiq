// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "mac/swift_input_candidate/PreparedSessionEval.h"

#include "protocol/commands.pb.h"
#include "session/session_handler.h"

namespace mozc::mac_candidate {
using commands::Input;
using commands::Output;
using commands::SessionCommand;

PreparedRequestKind ClassifyPreparedRequest(const Input& input) {
  using Kind = PreparedRequestKind;
  if (!input.has_type()) return Kind::kUnsupported;
  switch (input.type()) {
    case Input::CREATE_SESSION:
      return Kind::kCreate;
    case Input::DELETE_SESSION:
      return Kind::kDelete;
    case Input::SEND_COMMAND: {
      if (!input.has_command()) return Kind::kUnsupported;
      const auto& command = input.command();
      if (!command.has_type() || command.type() != SessionCommand::TURN_ON_IME ||
          !command.has_composition_mode() ||
          command.composition_mode() != commands::HIRAGANA) {
        return Kind::kUnsupported;
      }
      return Kind::kOn;
    }
    case Input::SEND_KEY:
      return input.has_key() ? Kind::kKey : Kind::kUnsupported;
    default:
      return Kind::kUnsupported;
  }
}

PreparedEvalResult EvaluatePreparedRequest(SessionHandler& handler,
                                           uint64_t bound_session,
                                           commands::Command& command) {
  using Result = PreparedEvalResult;
  command.clear_output();
  if (!command.has_input()) return Result::kRejectedBeforeEval;
  const auto& input = command.input();
  const auto kind = ClassifyPreparedRequest(input);
  if (kind == PreparedRequestKind::kUnsupported) {
    return Result::kRejectedBeforeEval;
  }
  const bool creating = kind == PreparedRequestKind::kCreate;
  const bool matches = creating
                           ? bound_session == 0 && !input.has_id()
                           : bound_session != 0 && input.has_id() &&
                                 input.id() == bound_session;
  if (!matches) return Result::kRejectedBeforeEval;
  if (!handler.EvalCommand(&command)) {
    command.clear_output();
    return Result::kEngineRejected;
  }
  const auto& output = command.output();
  if (output.error_code() != Output::SESSION_SUCCESS || !output.has_id() ||
      output.id() == 0 || (!creating && output.id() != bound_session)) {
    command.clear_output();
    return Result::kInvalidReply;
  }
  return Result::kReply;
}

}  // namespace mozc::mac_candidate
