// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
#ifndef MOZC_RENDERER_MAC_MAC_CANDIDATE_INTERACTION_H_
#define MOZC_RENDERER_MAC_MAC_CANDIDATE_INTERACTION_H_

#include <optional>

#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"

namespace mozc::renderer::mac {

bool IsPassiveSuggestionCandidateWindow(
    const commands::CandidateWindow& candidate_window);

// True when the passive suggestions are a single row that reads exactly as
// the composition on screen does (with live conversion, its own result
// offered again). Such a list tells nothing new, so it is not shown. A list
// with any other row is shown whole: the rows keep the places the keys and
// the mouse pick them by.
bool IsPassiveSuggestionEchoingComposition(const commands::Output& output);

// Whether the input panel opens while typing (choosing candidates always
// opens it). |live|: live conversion shows the text converted, so the
// reading tells something; without it the composition is the kana and the
// reading alone never opens the panel. |reading_alone|: the setting to open
// it for the reading alone (config show_reading_only_panel). The suggestions
// (a list worth showing) and the correction line open it either way. The
// settings preview decides by this too, so that it shows what the IME does.
bool ShowsPanelWhileTyping(bool live, bool reading_alone, bool has_suggestions,
                           bool has_correction);

// Capture what was clicked while that row is still on screen. Candidate IDs
// can be reused even before the renderer's command reaches the session.
std::optional<commands::SessionCommand> CandidateClickCommand(
    const commands::CandidateWindow& window, int row);

// Capture the action at menu creation, before the list can change.
std::optional<commands::SessionCommand> CandidatePinCommand(
    const commands::CandidateWindow& window, int row);

// A refresh may move a suggestion. A selection on mouse-up also needs to
// match the row under the pointer.
bool MatchesCandidateClick(const commands::CandidateWindow& window,
                           const commands::SessionCommand& click,
                           std::optional<int> row = std::nullopt);

// Only a new mouse-down can start a press. In particular, a drag cannot
// resume a press canceled by a refresh or an input session change.
class CandidatePress {
 public:
  bool Begin(const commands::CandidateWindow& window, int row);
  std::optional<int> Refresh(const commands::CandidateWindow& window);
  bool Drag(const commands::CandidateWindow& window, int row);
  std::optional<commands::SessionCommand> Release(
      const commands::CandidateWindow& window, int row);

 private:
  std::optional<commands::SessionCommand> pressed_;
};

}  // namespace mozc::renderer::mac

#endif  // MOZC_RENDERER_MAC_MAC_CANDIDATE_INTERACTION_H_
