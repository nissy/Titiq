// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_PROTOCOL_PASSIVE_SUGGESTION_H_
#define MOZC_PROTOCOL_PASSIVE_SUGGESTION_H_

#include "protocol/candidate_window.pb.h"

namespace mozc::commands {

// Classifies the list, not whether it is visible or still belongs to this edit.
inline bool IsPassiveSuggestionCandidateWindow(const CandidateWindow& window) {
  return window.has_category() && window.category() == SUGGESTION &&
         window.candidate_size() > 0 && !window.has_focused_index();
}

}  // namespace mozc::commands

#endif  // MOZC_PROTOCOL_PASSIVE_SUGGESTION_H_
