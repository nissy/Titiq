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
#include "renderer/mac/mac_candidate_interaction.h"

#include <optional>
#include <string>

#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"

namespace mozc::renderer::mac {

bool IsPassiveSuggestionCandidateWindow(
    const commands::CandidateWindow& candidate_window) {
  return candidate_window.has_category() &&
         candidate_window.category() == commands::SUGGESTION &&
         candidate_window.candidate_size() > 0 &&
         !candidate_window.has_focused_index();
}

bool IsPassiveSuggestionEchoingComposition(const commands::Output& output) {
  if (!output.has_candidate_window() || !output.has_preedit()) return false;
  const commands::CandidateWindow& window = output.candidate_window();
  if (!IsPassiveSuggestionCandidateWindow(window) ||
      window.candidate_size() != 1 || window.size() > 1) {
    return false;
  }
  std::string composition;
  for (const auto& segment : output.preedit().segment()) {
    composition.append(segment.value());
  }
  return !composition.empty() && window.candidate(0).value() == composition;
}

bool ShowsPanelWhileTyping(bool live, bool reading_alone, bool has_suggestions,
                           bool has_correction) {
  return (live && reading_alone) || has_suggestions || has_correction;
}

namespace {

commands::SessionCommand::CommandType ClickType(
    const commands::CandidateWindow& window) {
  return IsPassiveSuggestionCandidateWindow(window)
             ? commands::SessionCommand::SUBMIT_CANDIDATE
             : commands::SessionCommand::SELECT_CANDIDATE;
}

}  // namespace

std::optional<commands::SessionCommand> CandidateClickCommand(
    const commands::CandidateWindow& window, int row) {
  if (!window.has_category() || row < 0 || row >= window.candidate_size()) {
    return std::nullopt;
  }
  const auto& candidate = window.candidate(row);
  if (!candidate.has_id() || candidate.value().empty()) return std::nullopt;
  commands::SessionCommand click;
  click.set_type(ClickType(window));
  click.set_candidate_category(window.category());
  click.set_id(candidate.id());
  click.set_text(candidate.value());
  return click;
}

bool MatchesCandidateClick(const commands::CandidateWindow& window,
                           const commands::SessionCommand& click,
                           std::optional<int> row) {
  if (!window.has_category() || window.category() != click.candidate_category() ||
      ClickType(window) != click.type()) {
    return false;
  }
  const auto matches = [&](const auto& candidate) {
    return candidate.has_id() && candidate.id() == click.id() &&
           candidate.value() == click.text();
  };
  if (row) {
    return *row >= 0 && *row < window.candidate_size() &&
           matches(window.candidate(*row));
  }
  for (const auto& candidate : window.candidate()) {
    if (matches(candidate)) return true;
  }
  return false;
}

}  // namespace mozc::renderer::mac
