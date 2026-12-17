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

#include <string>

#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "testing/gunit.h"

namespace mozc::renderer::mac {
namespace {

commands::CandidateWindow MakePassiveSuggestionWindow() {
  commands::CandidateWindow candidate_window;
  candidate_window.set_category(commands::SUGGESTION);
  candidate_window.set_mac_input_session_id(std::string(16, 'A'));
  auto* first = candidate_window.add_candidate();
  first->set_id(10);
  first->set_value("candidate-a");
  auto* second = candidate_window.add_candidate();
  second->set_id(20);
  second->set_value("candidate-b");
  return candidate_window;
}

TEST(MacCandidateInteractionTest, UnfocusedSuggestionIsPassive) {
  const auto candidate_window = MakePassiveSuggestionWindow();
  EXPECT_TRUE(IsPassiveSuggestionCandidateWindow(candidate_window));
}

TEST(MacCandidateInteractionTest, FocusedSuggestionIsNotPassive) {
  auto candidate_window = MakePassiveSuggestionWindow();
  candidate_window.set_focused_index(0);
  EXPECT_FALSE(IsPassiveSuggestionCandidateWindow(candidate_window));
}

TEST(MacCandidateInteractionTest, PredictionAndConversionAreNotPassive) {
  auto candidate_window = MakePassiveSuggestionWindow();
  candidate_window.set_category(commands::PREDICTION);
  EXPECT_FALSE(IsPassiveSuggestionCandidateWindow(candidate_window));
  candidate_window.set_category(commands::CONVERSION);
  candidate_window.set_focused_index(0);
  EXPECT_FALSE(IsPassiveSuggestionCandidateWindow(candidate_window));
}

TEST(MacCandidateInteractionTest, EmptySuggestionIsNotPassive) {
  commands::CandidateWindow candidate_window;
  candidate_window.set_category(commands::SUGGESTION);
  EXPECT_FALSE(IsPassiveSuggestionCandidateWindow(candidate_window));
}

TEST(MacCandidateInteractionTest, CapturesCandidateIdentityByIndex) {
  const auto candidate_window = MakePassiveSuggestionWindow();
  const auto click = CandidateClickCommand(candidate_window, 1);
  ASSERT_TRUE(click);
  EXPECT_EQ(click->type(), commands::SessionCommand::SUBMIT_CANDIDATE);
  EXPECT_EQ(click->candidate_category(), commands::SUGGESTION);
  EXPECT_EQ(click->id(), 20);
  EXPECT_EQ(click->text(), "candidate-b");
  EXPECT_FALSE(CandidateClickCommand(candidate_window, -1));
  EXPECT_FALSE(CandidateClickCommand(candidate_window, 2));
}

TEST(MacCandidateInteractionTest, SelectionCarriesTheOriginalRow) {
  auto window = MakePassiveSuggestionWindow();
  window.set_focused_index(0);
  for (const auto category : {commands::CONVERSION, commands::PREDICTION,
                              commands::TRANSLITERATION, commands::SUGGESTION}) {
    SCOPED_TRACE(category);
    window.set_category(category);
    const int id = category == commands::TRANSLITERATION ? -3 : 0;
    window.mutable_candidate(1)->set_id(id);
    window.mutable_candidate(1)->set_value("キョウ");
    const auto click = CandidateClickCommand(window, 1);
    ASSERT_TRUE(click);
    EXPECT_EQ(click->type(), commands::SessionCommand::SELECT_CANDIDATE);
    EXPECT_TRUE(click->has_candidate_category());
    EXPECT_EQ(click->candidate_category(), category);
    EXPECT_TRUE(click->has_id());
    EXPECT_EQ(click->id(), id);
    EXPECT_EQ(click->text(), "キョウ");
    EXPECT_TRUE(MatchesCandidateClick(window, *click, 1));
    EXPECT_FALSE(MatchesCandidateClick(window, *click, 0));
    EXPECT_FALSE(MatchesCandidateClick(window, *click, -1));
    window.mutable_candidate(1)->set_value("今日");
    EXPECT_FALSE(MatchesCandidateClick(window, *click));
  }
}

TEST(MacCandidateInteractionTest, PressBelongsToTheDisplayedInputSession) {
  for (const auto category : {commands::SUGGESTION, commands::PREDICTION,
                              commands::CONVERSION, commands::TRANSLITERATION}) {
    SCOPED_TRACE(category);
    auto window = MakePassiveSuggestionWindow();
    window.set_category(category);
    // IDs are opaque bytes. All three activations share a prefix with NULs.
    std::string session(16, '\0');
    session.back() = 'A';
    window.set_mac_input_session_id(session);
    const auto pressed = CandidateClickCommand(window, 0);
    ASSERT_TRUE(pressed);
    EXPECT_EQ(pressed->mac_input_session_id(), session);
    EXPECT_TRUE(MatchesCandidateClick(window, *pressed, 0));
    // Same candidate and row in B, then in a fresh activation of A.
    for (const char activation : {'B', 'C'}) {
      session.back() = activation;
      window.set_mac_input_session_id(session);
      EXPECT_FALSE(MatchesCandidateClick(window, *pressed));
      EXPECT_FALSE(MatchesCandidateClick(window, *pressed, 0));
      const auto fresh = CandidateClickCommand(window, 0);
      ASSERT_TRUE(fresh);
      EXPECT_EQ(fresh->mac_input_session_id(), session);
      EXPECT_TRUE(MatchesCandidateClick(window, *fresh, 0));
    }
  }
}

TEST(MacCandidateInteractionTest, RejectsUntaggedCandidateActions) {
  auto window = MakePassiveSuggestionWindow();
  auto pressed = CandidateClickCommand(window, 0);
  ASSERT_TRUE(pressed);
  pressed->clear_mac_input_session_id();
  EXPECT_FALSE(MatchesCandidateClick(window, *pressed));
  window.clear_mac_input_session_id();
  EXPECT_FALSE(CandidateClickCommand(window, 0));
  EXPECT_FALSE(MatchesCandidateClick(window, *pressed));
  window.set_mac_input_session_id("");
  EXPECT_FALSE(CandidateClickCommand(window, 0));
}

TEST(MacCandidateInteractionTest, DragCannotReviveAnotherFieldsPress) {
  for (const auto category : {commands::SUGGESTION, commands::CONVERSION}) {
    SCOPED_TRACE(category);
    auto first = MakePassiveSuggestionWindow();
    first.set_category(category);
    auto second = first;
    second.set_mac_input_session_id(std::string(16, 'B'));

    CandidatePress press;
    ASSERT_TRUE(press.Begin(first, 0));
    EXPECT_FALSE(press.Refresh(second));
    EXPECT_FALSE(press.Drag(second, 1));
    EXPECT_FALSE(press.Release(second, 1));
    EXPECT_FALSE(press.Release(first, 0));

    // Both event paths also check the owner without a separate refresh.
    ASSERT_TRUE(press.Begin(first, 0));
    EXPECT_FALSE(press.Drag(second, 1));
    EXPECT_FALSE(press.Release(second, 1));
    ASSERT_TRUE(press.Begin(first, 0));
    EXPECT_FALSE(press.Release(second, 0));

    ASSERT_TRUE(press.Begin(second, 0));
    ASSERT_TRUE(press.Drag(second, 1));
    const auto fresh = press.Release(second, 1);
    ASSERT_TRUE(fresh);
    EXPECT_EQ(fresh->mac_input_session_id(), second.mac_input_session_id());
    EXPECT_EQ(fresh->id(), 20);
    EXPECT_FALSE(press.Release(second, 1));
  }
}

TEST(MacCandidateInteractionTest, RedrawKeepsPressedRowUntilSingleRelease) {
  for (const auto category : {commands::SUGGESTION, commands::PREDICTION,
                              commands::CONVERSION}) {
    SCOPED_TRACE(category);
    auto window = MakePassiveSuggestionWindow();
    window.set_category(category);
    window.set_focused_index(0);
    CandidatePress press;
    EXPECT_FALSE(press.Refresh(window));
    ASSERT_TRUE(press.Begin(window, 1));
    EXPECT_EQ(press.Refresh(window), 1);
    EXPECT_EQ(press.Refresh(window), 1);
    const auto click = press.Release(window, 1);
    ASSERT_TRUE(click);
    EXPECT_EQ(click->id(), 20);
    EXPECT_FALSE(press.Refresh(window));
    EXPECT_FALSE(press.Release(window, 1));
  }
}

TEST(MacCandidateInteractionTest, RefreshPreservesTheLastDraggedRowInOneField) {
  for (const auto category : {commands::SUGGESTION, commands::CONVERSION}) {
    SCOPED_TRACE(category);
    auto window = MakePassiveSuggestionWindow();
    window.set_category(category);
    CandidatePress press;
    ASSERT_TRUE(press.Begin(window, 0));
    ASSERT_TRUE(press.Drag(window, 1));
    EXPECT_FALSE(press.Drag(window, -1));
    window.mutable_candidate()->SwapElements(0, 1);
    EXPECT_EQ(press.Refresh(window), 0);
    const auto moved = press.Release(window, 1);
    if (category == commands::SUGGESTION) {
      ASSERT_TRUE(moved);
      EXPECT_EQ(moved->id(), 20);
    } else {
      EXPECT_FALSE(moved);
    }

    ASSERT_TRUE(press.Begin(window, 0));
    window.mutable_candidate(0)->set_value("changed");
    EXPECT_FALSE(press.Refresh(window));
    EXPECT_FALSE(press.Drag(window, 1));
    EXPECT_FALSE(press.Release(window, 1));
  }
}

TEST(MacCandidateInteractionTest, PinMenuCapturesItsOwnActionAndInputSession) {
  for (bool pinned : {false, true}) {
    SCOPED_TRACE(pinned);
    auto window = MakePassiveSuggestionWindow();
    window.set_category(commands::CONVERSION);
    window.set_pin_reading("よみ");
    window.mutable_candidate(0)->set_pinned(pinned);
    window.mutable_candidate(0)->set_pin_eligible(!pinned);
    const auto first = CandidatePinCommand(window, 0);
    ASSERT_TRUE(first);
    EXPECT_EQ(first->type(), pinned ? commands::SessionCommand::UNPIN_CANDIDATE
                                    : commands::SessionCommand::PIN_CANDIDATE);
    EXPECT_FALSE(first->has_candidate_category());
    EXPECT_EQ(first->pin_reading(), "よみ");
    EXPECT_EQ(first->id(), 10);
    EXPECT_EQ(first->text(), "candidate-a");
    EXPECT_TRUE(MatchesCandidateClick(window, *first));

    window.set_mac_input_session_id(std::string(16, 'B'));
    const auto second = CandidatePinCommand(window, 0);
    ASSERT_TRUE(second);
    EXPECT_EQ(first->mac_input_session_id(), std::string(16, 'A'));
    EXPECT_FALSE(MatchesCandidateClick(window, *first));
    EXPECT_TRUE(MatchesCandidateClick(window, *second));
    window.mutable_candidate()->SwapElements(0, 1);
    EXPECT_TRUE(MatchesCandidateClick(window, *second));
    window.set_pin_reading("別の読み");
    EXPECT_FALSE(MatchesCandidateClick(window, *second));
    window.set_pin_reading("よみ");
    window.mutable_candidate(1)->set_pinned(!pinned);
    EXPECT_FALSE(MatchesCandidateClick(window, *second));
  }
}

TEST(MacCandidateInteractionTest, PinMenuRejectsIneligibleOrIncompleteRows) {
  auto window = MakePassiveSuggestionWindow();
  window.set_category(commands::CONVERSION);
  window.set_pin_reading("よみ");
  EXPECT_FALSE(CandidatePinCommand(window, 0));
  window.mutable_candidate(0)->set_pin_eligible(true);
  EXPECT_FALSE(CandidatePinCommand(window, -1));
  EXPECT_FALSE(CandidatePinCommand(window, 2));
  window.set_category(commands::PREDICTION);
  EXPECT_FALSE(CandidatePinCommand(window, 0));
  window.set_category(commands::CONVERSION);
  window.clear_pin_reading();
  EXPECT_FALSE(CandidatePinCommand(window, 0));
  window.set_pin_reading("よみ");
  window.clear_mac_input_session_id();
  EXPECT_FALSE(CandidatePinCommand(window, 0));
}

TEST(MacCandidateInteractionTest, RejectsIncompleteRows) {
  auto window = MakePassiveSuggestionWindow();
  window.mutable_candidate(0)->clear_id();
  EXPECT_FALSE(CandidateClickCommand(window, 0));
  window.mutable_candidate(1)->clear_value();
  EXPECT_FALSE(CandidateClickCommand(window, 1));
  window.clear_category();
  window.mutable_candidate(0)->set_id(0);
  EXPECT_FALSE(CandidateClickCommand(window, 0));
}

TEST(MacCandidateInteractionTest, IdentityMustKeepBothIdAndValue) {
  auto window = MakePassiveSuggestionWindow();
  const auto click = CandidateClickCommand(window, 0);
  ASSERT_TRUE(click);
  window.mutable_candidate()->SwapElements(0, 1);
  EXPECT_TRUE(MatchesCandidateClick(window, *click));
  window.mutable_candidate(1)->set_value("replacement");
  EXPECT_FALSE(MatchesCandidateClick(window, *click));
  window.mutable_candidate(1)->set_value("candidate-a");
  window.mutable_candidate(1)->set_id(99);
  EXPECT_FALSE(MatchesCandidateClick(window, *click));
  window.mutable_candidate(1)->set_id(10);
  window.set_focused_index(0);
  EXPECT_FALSE(MatchesCandidateClick(window, *click));
}

TEST(MacCandidateInteractionTest, SameRowInAnotherCategoryIsNotTheSameClick) {
  auto window = MakePassiveSuggestionWindow();
  window.set_category(commands::PREDICTION);
  const auto click = CandidateClickCommand(window, 0);
  ASSERT_TRUE(click);
  window.set_category(commands::CONVERSION);
  EXPECT_FALSE(MatchesCandidateClick(window, *click, 0));
}

TEST(MacCandidateInteractionTest, OneRowThatRepeatsTheCompositionIsAnEcho) {
  commands::Output output;
  output.mutable_preedit()->add_segment()->set_value("会場の");
  output.mutable_preedit()->add_segment()->set_value("雰囲気");
  auto* window = output.mutable_candidate_window();
  window->set_category(commands::SUGGESTION);
  window->set_size(1);
  auto* row = window->add_candidate();
  row->set_id(0);
  row->set_value("会場の雰囲気");
  EXPECT_TRUE(IsPassiveSuggestionEchoingComposition(output));

  // Another reading of the same text is worth showing.
  row->set_value("海上の雰囲気");
  EXPECT_FALSE(IsPassiveSuggestionEchoingComposition(output));
  row->set_value("会場の雰囲気");

  // With a second row the list is shown whole.
  auto* second = window->add_candidate();
  second->set_id(1);
  second->set_value("会場の雰囲気がいい");
  window->set_size(2);
  EXPECT_FALSE(IsPassiveSuggestionEchoingComposition(output));
  window->mutable_candidate()->RemoveLast();
  // More rows than the page holds are still more rows.
  EXPECT_FALSE(IsPassiveSuggestionEchoingComposition(output));
  window->set_size(1);
  EXPECT_TRUE(IsPassiveSuggestionEchoingComposition(output));

  // Candidates being chosen are never an echo.
  window->set_focused_index(0);
  EXPECT_FALSE(IsPassiveSuggestionEchoingComposition(output));
  window->clear_focused_index();
  window->set_category(commands::CONVERSION);
  EXPECT_FALSE(IsPassiveSuggestionEchoingComposition(output));
  window->set_category(commands::SUGGESTION);

  // Nothing composed: nothing to repeat.
  output.clear_preedit();
  EXPECT_FALSE(IsPassiveSuggestionEchoingComposition(output));
}

// The panel while typing, by the settings: with live conversion the reading
// alone opens it when set so; without it only a list or a correction does.
TEST(MacCandidateInteractionTest, PanelWhileTypingFollowsTheSettings) {
  // live, reading alone, suggestions, correction.
  EXPECT_FALSE(ShowsPanelWhileTyping(false, false, false, false));
  EXPECT_FALSE(ShowsPanelWhileTyping(false, true, false, false));
  EXPECT_TRUE(ShowsPanelWhileTyping(false, false, true, false));
  EXPECT_TRUE(ShowsPanelWhileTyping(false, true, true, false));
  EXPECT_FALSE(ShowsPanelWhileTyping(true, false, false, false));
  EXPECT_TRUE(ShowsPanelWhileTyping(true, true, false, false));
  EXPECT_TRUE(ShowsPanelWhileTyping(true, false, true, false));
  EXPECT_TRUE(ShowsPanelWhileTyping(true, false, false, true));
  EXPECT_TRUE(ShowsPanelWhileTyping(true, false, true, true));
}

}  // namespace

}  // namespace mozc::renderer::mac
