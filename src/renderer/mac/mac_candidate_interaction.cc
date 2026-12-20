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
#include <utility>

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

std::optional<commands::SessionCommand::CommandType> PinType(
    const commands::CandidateWindow& window,
    const commands::CandidateWindow::Candidate& candidate) {
  if (window.category() != commands::CONVERSION || window.pin_reading().empty()) {
    return std::nullopt;
  }
  if (candidate.pinned()) return commands::SessionCommand::UNPIN_CANDIDATE;
  if (candidate.pin_eligible()) return commands::SessionCommand::PIN_CANDIDATE;
  return std::nullopt;
}

std::optional<commands::SessionCommand> CaptureRow(
    const commands::CandidateWindow& window, int row) {
  if (window.mac_input_session_id().empty() || !window.has_category() ||
      row < 0 || row >= window.candidate_size()) {
    return std::nullopt;
  }
  const auto& candidate = window.candidate(row);
  if (!candidate.has_id() || candidate.value().empty()) return std::nullopt;
  commands::SessionCommand action;
  action.set_mac_input_session_id(window.mac_input_session_id());
  action.set_id(candidate.id());
  action.set_text(candidate.value());
  return action;
}

}  // namespace

std::optional<commands::SessionCommand> CandidateClickCommand(
    const commands::CandidateWindow& window, int row) {
  auto action = CaptureRow(window, row);
  if (!action) return std::nullopt;
  action->set_type(ClickType(window));
  action->set_candidate_category(window.category());
  return action;
}

std::optional<commands::SessionCommand> CandidatePinCommand(
    const commands::CandidateWindow& window, int row) {
  auto action = CaptureRow(window, row);
  if (!action) return std::nullopt;
  const auto type = PinType(window, window.candidate(row));
  if (!type) return std::nullopt;
  action->set_type(*type);
  action->set_pin_reading(window.pin_reading());
  return action;
}

bool MatchesCandidateClick(const commands::CandidateWindow& window,
                           const commands::SessionCommand& click,
                           std::optional<int> row) {
  if (click.mac_input_session_id().empty() ||
      window.mac_input_session_id() != click.mac_input_session_id() ||
      !window.has_category() || !click.has_id() || click.text().empty()) {
    return false;
  }
  if (click.has_pin_reading()) {
    if (window.pin_reading() != click.pin_reading()) return false;
  } else if (!click.has_candidate_category() ||
             window.category() != click.candidate_category() ||
             ClickType(window) != click.type()) {
    return false;
  }
  const auto matches = [&](const auto& candidate) {
    return candidate.has_id() && candidate.id() == click.id() &&
           candidate.value() == click.text() &&
           (!click.has_pin_reading() || PinType(window, candidate) == click.type());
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

bool CandidatePress::Begin(const commands::CandidateWindow& window, int row) {
  pressed_ = CandidateClickCommand(window, row);
  return pressed_.has_value();
}

std::optional<int> CandidatePress::Refresh(
    const commands::CandidateWindow& window) {
  if (!pressed_) return std::nullopt;
  for (int row = 0; row < window.candidate_size(); ++row) {
    if (MatchesCandidateClick(window, *pressed_, row)) return row;
  }
  pressed_.reset();
  return std::nullopt;
}

bool CandidatePress::Drag(const commands::CandidateWindow& window, int row) {
  // Outside the list, keep the last valid row.
  if (!Refresh(window) || row < 0) return false;
  return Begin(window, row);
}

std::optional<commands::SessionCommand> CandidatePress::Release(
    const commands::CandidateWindow& window, int row) {
  auto click = std::exchange(pressed_, std::nullopt);
  if (!click || row < 0) return std::nullopt;
  // A passive suggestion follows the last drag even if it moved. Other
  // candidates must also match the row at which the mouse was released.
  std::optional<int> required_row;
  if (click->type() == commands::SessionCommand::SELECT_CANDIDATE) {
    required_row = row;
  }
  if (!MatchesCandidateClick(window, *click, required_row)) return std::nullopt;
  return click;
}

}  // namespace mozc::renderer::mac
