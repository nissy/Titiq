// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_PROTOCOL_INPUT_PRIVACY_H_
#define MOZC_PROTOCOL_INPUT_PRIVACY_H_

#include "protocol/commands.pb.h"

namespace mozc::commands {

// Callbacks and previews can carry older metadata. They are not a new
// declaration by the host, even if they include a Context.
inline bool CanDeclarePrivateInput(const Input& input) {
  if (!input.has_command()) return input.has_key();
  switch (input.command().type()) {
    case SessionCommand::NONE:
    case SessionCommand::APPLY_ZENZ_LIVE_CORRECTION:
    case SessionCommand::RESUME_COMMAND_SEQUENCE:
    case SessionCommand::GET_STATUS:
    case SessionCommand::PREPARE_UNDO:
    case SessionCommand::RESTORE_UNDONE_EDIT:
      return false;
    default:
      return true;
  }
}

inline void BreakPrivateHistoryLink(Context& context) {
  // An explicit empty context also retires the converter's retained history
  // segments. Do not attach a new public word to the preceding private one.
  context.set_preceding_text("");
  context.clear_zenz_preceding_text();
  context.clear_following_text();
}

}  // namespace mozc::commands

#endif  // MOZC_PROTOCOL_INPUT_PRIVACY_H_
