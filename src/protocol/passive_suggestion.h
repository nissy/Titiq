// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_PROTOCOL_PASSIVE_SUGGESTION_H_
#define MOZC_PROTOCOL_PASSIVE_SUGGESTION_H_

#include "absl/strings/string_view.h"
#include "protocol/commands.pb.h"

namespace mozc::commands {

// Compare the actual marked text, including a pending suffix, not its reading.
inline bool RepeatsPreedit(const Preedit& preedit, absl::string_view value) {
  if (value.empty()) return false;
  for (const auto& segment : preedit.segment()) {
    if (!value.starts_with(segment.value())) return false;
    value.remove_prefix(segment.value().size());
  }
  return value.empty();
}

}  // namespace mozc::commands
#endif  // MOZC_PROTOCOL_PASSIVE_SUGGESTION_H_
