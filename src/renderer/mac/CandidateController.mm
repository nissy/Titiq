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

#import "renderer/mac/CandidateView.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <optional>
#include <utility>
#include <vector>

#include "base/coordinates.h"
#include "protocol/commands.pb.h"
#include "renderer/mac/CandidateController.h"
#include "renderer/mac/CandidateWindow.h"
#include "renderer/mac/CorrectionWindow.h"
#include "renderer/mac/InfolistWindow.h"
#include "renderer/mac/RubyWindow.h"
#include "renderer/mac/live_reading.h"
#include "renderer/mac/mac_candidate_interaction.h"
#include "renderer/mac/mac_view_util.h"
#include "renderer/mac/mac_window_levels.h"
#include "renderer/renderer_style_config.h"
#include "renderer/renderer_style_handler.h"
#include "renderer/window_util.h"

namespace mozc {
using client::SendCommandInterface;
using commands::RendererCommand;

namespace renderer {
namespace mac {

namespace {
const int kHideWindowDelay = 500;       // msec
const int kWindowMargin = 10;             // pixel; legacy horizontal path
const int kVerticalWindowMargin = 6;      // pixel
const int kVerticalRubyGapAdjustment = 2; // pixel

// In Cocoa's coordinate system the origin point is left-bottom and the Y-axis
// points up. But in Mozc's coordinate system the Y-axis points down. So we use
// OriginPointInCocoaCoord and RectInMozcCoord to convert the coordinate system.
NSPoint OriginPointInCocoaCoord(const mozc::Rect &rect) {
  return NSMakePoint(rect.Left(), -rect.Bottom());
}

mozc::Rect RectInMozcCoord(const NSRect &rect) {
  return mozc::Rect(rect.origin.x, -rect.origin.y - rect.size.height, rect.size.width,
                    rect.size.height);
}

std::vector<ScreenArea> &TestScreens() {
  static auto *screens = new std::vector<ScreenArea>;
  return *screens;
}

// The screens to place windows on: the real ones, or SetScreensForTesting's.
std::vector<ScreenArea> Screens() {
  if (!TestScreens().empty()) return TestScreens();
  std::vector<ScreenArea> screens;
  for (NSScreen *screen in [NSScreen screens]) {
    screens.push_back({screen.frame, screen.visibleFrame});
  }
  return screens;
}

// Find the display including the specified point and if it fails to
// find it, pick up the nearest display.  Returns the geometry of the
// found display (all zero when there is none).
ScreenArea GetNearestScreen(const mozc::Rect &rect) {
  NSPoint point = OriginPointInCocoaCoord(rect);
  float nearest_distance = FLT_MAX;
  ScreenArea result = {NSZeroRect, NSZeroRect};
  for (const ScreenArea &screen : Screens()) {
    const NSRect rect = screen.frame;
    CGFloat distance = 0;
    if (point.x < rect.origin.x) {
      distance += rect.origin.x - point.x;
    } else if (point.x > rect.origin.x + rect.size.width) {
      distance += point.x - rect.origin.x - rect.size.width;
    }
    if (point.y < rect.origin.y) {
      distance += rect.origin.y - point.y;
    } else if (point.y > rect.origin.y + rect.size.height) {
      distance += point.y - rect.origin.y - rect.size.height;
    }

    if (distance < nearest_distance) {
      nearest_distance = distance;
      result = screen;
    }
  }
  return result;
}

mozc::Rect GetNearestDisplayRect(const mozc::Rect &rect) {
  const ScreenArea screen = GetNearestScreen(rect);
  return NSIsEmptyRect(screen.frame) ? mozc::Rect(0, 0, 0, 0) : RectInMozcCoord(screen.frame);
}

// Returns the height of the base screen.
int GetBaseScreenHeight() {
  NSRect baseFrame = NSZeroRect;
  for (NSScreen *baseScreen in [NSScreen screens]) {
    baseFrame = [baseScreen frame];
    if (baseFrame.origin.x == 0 && baseFrame.origin.y == 0) {
      break;
    }
  }
  return baseFrame.size.height;
}

// The reading makes the window at most half as wide as the display it is
// shown on (#416).
int ReadingWidthLimit(const mozc::Rect &anchor) { return GetNearestDisplayRect(anchor).Width() / 2; }

}  // namespace

void SetScreensForTesting(std::vector<ScreenArea> screens) { TestScreens() = std::move(screens); }

CandidateController::CandidateController()
    : candidate_window_(new mac::CandidateWindow),
      cascading_window_(new mac::CandidateWindow),
      infolist_window_(new mac::InfolistWindow),
      ruby_window_(new mac::RubyWindow),
      correction_window_(new mac::CorrectionWindow) {
  ApplyWindowLevels(mac::UsualLevels());
}

// Every panel and its shadow follow one set of levels (mac_window_levels.h).
void CandidateController::ApplyWindowLevels(const mac::WindowLevels &levels) {
  levels_ = levels;
  candidate_window_->SetWindowLevel(levels.candidate, levels.shadow);
  cascading_window_->SetWindowLevel(levels.cascading, levels.shadow);
  infolist_window_->SetWindowLevel(levels.infolist, levels.shadow);
  correction_window_->SetWindowLevel(levels.correction, levels.shadow);
  ruby_window_->SetWindowLevel(levels.ruby, levels.shadow);
}

CandidateController::~CandidateController() {
  delete candidate_window_;
  delete cascading_window_;
  delete infolist_window_;
  delete ruby_window_;
  delete correction_window_;
}

bool CandidateController::Activate() {
  // Do nothing
  return true;
}

bool CandidateController::IsAvailable() const { return true; }

void CandidateController::SetSendCommandInterface(SendCommandInterface *send_command_interface) {
  candidate_window_->SetSendCommandInterface(send_command_interface);
  cascading_window_->SetSendCommandInterface(send_command_interface);
  infolist_window_->SetSendCommandInterface(send_command_interface);
}

bool CandidateController::ExecCommand(const RendererCommand &command) {
  if (command.type() != RendererCommand::UPDATE) {
    return false;
  }
  command_.CopyFrom(command);
  // A suggestion that only repeats the composition is not shown: the reading
  // row stands alone, as with no suggestion. The session keeps the list, so
  // Space and Tab open it as before.
  if (command_.has_output() && IsPassiveSuggestionEchoingComposition(command_.output())) {
    command_.mutable_output()->clear_candidate_window();
  }
  candidates_in_panel_ = false;
  list_only_panel_ = false;
  // Resolve the host writing direction before any candidate window performs
  // layout, then propagate that exact snapshot to both candidate windows.
  writing_direction_ = ResolveWritingDirection(command_);
  candidate_window_->SetWritingDirection(writing_direction_);
  cascading_window_->SetWritingDirection(writing_direction_);
  infolist_window_->SetWritingDirection(writing_direction_);
  ruby_window_->SetWritingDirection(writing_direction_);

  if ((!command_.visible() || !command_.output().live_conversion()) &&
      correction_window_->IsVisible()) {
    correction_window_->Hide();
  }
  if (!command_.visible()) {
    candidate_window_->Hide();
    cascading_window_->Hide();
    infolist_window_->Hide();
    ruby_window_->Hide();
    has_candidate_rect_ = false;
    return true;
  }

  // Each shown command carries its client's level: a client that no longer
  // reports one returns the panels to the usual levels. What an earlier
  // command left shown (perhaps for another client: only the latest command
  // arrives) is hidden before the levels change, so it never moves to the
  // new client's level, and no shadow passes over a body on the way. The
  // rest of this command shows what it needs at the new levels.
  const auto &app = command_.application_info();
  const mac::WindowLevels levels = mac::LevelsForClient(
      app.has_client_window_level() ? std::optional<int32_t>(app.client_window_level())
                                    : std::nullopt);
  if (levels != levels_) {
    correction_window_->Hide();
    candidate_window_->Hide();
    cascading_window_->Hide();
    infolist_window_->Hide();
    ruby_window_->Hide();
    has_candidate_rect_ = false;
    ApplyWindowLevels(levels);
  }

  if (command_.has_output() && command_.output().live_conversion()) {
    if (ShowLivePanel(/*with_suggestions=*/true)) return true;
    ruby_window_->ClearPanel();
    const bool has_passive_suggestion =
        command_.output().has_candidate_window() &&
        IsPassiveSuggestionCandidateWindow(
            command_.output().candidate_window());

    cascading_window_->Hide();
    infolist_window_->Hide();

    if (has_passive_suggestion) {
      candidate_window_->SetCandidateWindow(
          command_.output().candidate_window());
      AlignWindows();
      candidate_window_->Show();
    } else {
      candidate_window_->Hide();
      has_candidate_rect_ = false;
    }

    const mozc::Rect *ruby_avoid_rect =
        has_passive_suggestion && has_candidate_rect_
            ? &candidate_rect_
            : nullptr;

    const RendererStyleHandler::RubyWindowStyle ruby_style =
        RendererStyleHandler::GetRubyWindowStyle();
    const LiveReading reading = BuildLiveReading(command_.output());
    // Without the reading alone, it comes only with a suggestion or a
    // correction (see ShowPanel).
    if (ShowsPanelWhileTyping(/*live=*/true, ruby_style.reading_alone, has_passive_suggestion,
                              reading.detail && command_.has_correction_rectangle()) &&
        ruby_window_->Update(reading, ruby_style, ReadingWidthLimit(RubyAnchor())) &&
        AlignRubyWindow(ruby_avoid_rect)) {
      ruby_window_->Show();
    } else {
      ruby_window_->Hide();
    }
    if (reading.detail && command_.has_correction_rectangle()) {
      const int screen_height = GetBaseScreenHeight();
      const auto screenRect = [screen_height](const RendererCommand::Rectangle &box) {
        return NSMakeRect(box.left(), screen_height - box.bottom(), box.right() - box.left(),
                          box.bottom() - box.top());
      };
      const NSRect word = screenRect(command_.correction_rectangle());
      const auto visibleFrame = [](RendererBaseWindow *w) {
        return w->IsVisible() ? w->GetWindowFrame() : NSZeroRect;
      };
      // In horizontal writing the correction comes first: it takes the place
      // right under the composition and the suggestion window moves below
      // it. Vertical writing keeps the suggestion window where it is.
      const bool correction_first = !IsVerticalWriting(writing_direction_);
      correction_window_->Update(
          reading.detail, ruby_style, word, GetNearestScreen(RectInMozcCoord(word)).visible,
          {visibleFrame(ruby_window_),
           correction_first ? NSZeroRect : visibleFrame(candidate_window_),
           screenRect(command_.conversion_status_preedit_bounds())});
      if (correction_first && has_passive_suggestion && correction_window_->IsVisible() &&
          NSIntersectsRect(correction_window_->GetWindowFrame(),
                           candidate_window_->GetWindowFrame())) {
        const mozc::Rect keep_clear = RectInMozcCoord(correction_window_->GetWindowFrame());
        AlignWindows(&keep_clear);
      }
    } else if (correction_window_->IsVisible()) {
      correction_window_->Hide();
    }
    return true;
  }

  if (command_.has_output() &&
      command_.output().pre_live_conversion_reading()) {
    candidate_window_->Hide();
    cascading_window_->Hide();
    infolist_window_->Hide();
    has_candidate_rect_ = false;
    if (ShowLivePanel(/*with_suggestions=*/false)) return true;

    const RendererStyleHandler::RubyWindowStyle ruby_style =
        RendererStyleHandler::GetRubyWindowStyle();
    ruby_window_->ClearPanel();
    // Nothing comes with the reading before live conversion starts.
    if (ShowsPanelWhileTyping(/*live=*/true, ruby_style.reading_alone, false, false) &&
        ruby_window_->Update(BuildLiveReading(command_.output()), ruby_style,
                             ReadingWidthLimit(RubyAnchor())) &&
        AlignRubyWindow(nullptr)) {
      ruby_window_->Show();
    } else {
      ruby_window_->Hide();
    }
    return true;
  }

  if (!command_.has_output() ||
      !command_.output().has_candidate_window() ||
      command_.output().candidate_window().candidate_size() == 0) {
    // A composition with no list still gets the panel under it: the reading
    // (with the segment being converted marked).
    if (command_.has_output() && command_.output().preedit().segment_size() > 0) {
      // Retry hides the focused segment, but the reading still belongs to
      // a conversion. Keep its panel without treating it as live typing.
      bool converting = command_.output().retry_whole_text();
      for (const auto &segment : command_.output().preedit().segment()) {
        converting |= segment.annotation() == commands::Preedit::Segment::HIGHLIGHT;
      }
      if (ShowPanel(/*with_suggestions=*/false, converting)) {
        cascading_window_->Hide();
        infolist_window_->Hide();
        return true;
      }
      ruby_window_->ClearPanel();
    }
    ruby_window_->Hide();
    candidate_window_->Hide();
    cascading_window_->Hide();
    infolist_window_->Hide();
    has_candidate_rect_ = false;
    return true;
  }

  bool cascading_visible = false;
  if (command_.output().has_candidate_window() &&
      command_.output().candidate_window().has_sub_candidate_window()) {
    cascading_window_->SetCandidateWindow(command_.output().candidate_window().sub_candidate_window());
    cascading_visible = true;
  }

  bool infolist_visible = false;
  if (command_.output().has_candidate_window() &&
      command_.output().candidate_window().has_usages() &&
      command_.output().candidate_window().usages().information_size() > 0) {
    infolist_window_->SetCandidateWindow(command_.output().candidate_window());
    infolist_visible = true;
  }

  // The candidates go into the panel's window; the windows of their own are
  // for vertical writing.
  if (!ShowCandidatePanel()) {
    ruby_window_->Hide();
    candidate_window_->SetCandidateWindow(command_.output().candidate_window());
    AlignWindows();
    candidate_window_->Show();
  }
  if (cascading_visible) {
    cascading_window_->Show();
  } else {
    cascading_window_->Hide();
  }

  if (infolist_visible && !cascading_visible) {
    const commands::CandidateWindow &candidate_window = command_.output().candidate_window();
    if (candidate_window.has_focused_index() && candidate_window.candidate_size() > 0) {
      const int focused_row =
          candidate_window.focused_index() - candidate_window.candidate(0).index();
      if (candidate_window.candidate_size() >= focused_row &&
          candidate_window.candidate(focused_row).has_information_id()) {
        infolist_window_->SetVisibleAfter(true, candidate_window.usages().delay());
      } else {
        infolist_window_->SetVisibleAfter(false, kHideWindowDelay);
      }
    } else {
      infolist_window_->SetVisibleAfter(false, kHideWindowDelay);
    }
  } else {
    // Hide infolist window immediately.
    infolist_window_->Hide();
  }

  return true;
}

void CandidateController::AlignWindows(const mozc::Rect *keep_clear) {
  has_candidate_rect_ = false;

  // If candidate window is not visible, we do nothing for aligning.
  if (!command_.has_preedit_rectangle()) {
    return;
  }
  const mozc::Size preedit_size(
      command_.preedit_rectangle().right() - command_.preedit_rectangle().left(),
      command_.preedit_rectangle().bottom() - command_.preedit_rectangle().top());
  // The origin point of command_.preedit_rectangle() is the left-top of the
  // base screen which is set in MozcImkInputController. It is
  // unnecessary calculation but to support older version of GoogleJapaneseInput
  // process we should not change it. So we minus the height of the screen here.
  mozc::Rect preedit_rect(mozc::Point(command_.preedit_rectangle().left(),
                                      command_.preedit_rectangle().top() - GetBaseScreenHeight()),
                          preedit_size);

  const bool is_vertical = IsVerticalWriting(writing_direction_);

  // Expand the placement obstacle to keep the candidate/suggestion window a
  // readable distance away from the composition.  Vertical writing can place
  // the window on either side, so use the same clearance on both sides.
  if (is_vertical) {
    preedit_rect = WindowUtil::GetVerticalCandidatePlacementPreeditRectWithMargin(
        preedit_rect, kVerticalWindowMargin);
  } else {
    // Preserve the historical horizontal-writing clearance.
    preedit_rect.DeflateRect(0, -kWindowMargin, 0, 0);  // (dx, dy, dw, dh)
    if (keep_clear != nullptr) {
      const int clear_bottom = keep_clear->Bottom();
      if (clear_bottom > preedit_rect.Bottom()) {
        preedit_rect.DeflateRect(0, 0, 0, preedit_rect.Bottom() - clear_bottom);
      }
    }
  }

  // Find out the nearest display.
  const mozc::Rect display_rect = GetNearestDisplayRect(preedit_rect);

  // Align candidate window.
  // Initialize the position.  We use (left, bottom) of preedit as
  // the top-left position of the window because we want to show the
  // window just below of the preedit.
  const mozc::Point candidate_zero_point =
      candidate_window_->GetCandidateAnchorOffset();

  const mozc::Point target_point(preedit_rect.Left(), preedit_rect.Bottom());
  const mozc::Rect candidate_rect = WindowUtil::GetWindowRectForMainWindowFromTargetPointAndPreedit(
      target_point, preedit_rect, candidate_window_->GetWindowSize(), candidate_zero_point,
      display_rect, is_vertical);
  candidate_rect_ = candidate_rect;
  has_candidate_rect_ = true;
  candidate_window_->MoveWindow(OriginPointInCocoaCoord(candidate_rect));
  AlignSubWindows(candidate_rect, preedit_rect, display_rect);
}

void CandidateController::AlignSubWindows(const mozc::Rect &candidate_rect,
                                          const mozc::Rect &preedit_rect,
                                          const mozc::Rect &display_rect) {
  const bool is_vertical = IsVerticalWriting(writing_direction_);
  // Align infolist window. In vertical writing, keep the usage window on
  // the outside of the candidate/preedit pair so it cannot cover the active
  // composition. Horizontal writing preserves the historical placement.
  const mozc::Rect infolist_rect =
      is_vertical
          ? WindowUtil::GetWindowRectForInfolistWindowAvoidingRect(
                infolist_window_->GetWindowSize(), candidate_rect,
                preedit_rect, display_rect)
          : WindowUtil::GetWindowRectForInfolistWindow(
                infolist_window_->GetWindowSize(), candidate_rect,
                display_rect);
  infolist_window_->MoveWindow(OriginPointInCocoaCoord(infolist_rect));

  // If there is no need to show cascading window, we just finish the
  // function here.
  if (!command_.output().has_candidate_window() ||
      !(command_.output().candidate_window().candidate_size() > 0) ||
      !command_.output().candidate_window().has_sub_candidate_window()) {
    return;
  }

  // Fix cascading window position
  // 1. starting position is at the focused row
  const commands::CandidateWindow &candidate_window = command_.output().candidate_window();
  const int focused_row = candidate_window.focused_index() - candidate_window.candidate(0).index();
  mozc::Rect focused_rect =
      candidate_window_->GetCascadingAnchorRect(focused_row);
  // move the focused_rect to the monitor's coordinates
  focused_rect.origin.x += candidate_rect.origin.x;
  focused_rect.origin.y += candidate_rect.origin.y;

  const mozc::Rect cascading_rect =
      is_vertical
          ? WindowUtil::GetWindowRectForCascadingWindowForVerticalWriting(
                focused_rect, candidate_rect,
                cascading_window_->GetWindowSize(), mozc::Point(0, 0),
                preedit_rect, display_rect)
          : WindowUtil::GetWindowRectForCascadingWindow(
                focused_rect, cascading_window_->GetWindowSize(),
                mozc::Point(0, 0), display_rect);
  cascading_window_->MoveWindow(OriginPointInCocoaCoord(cascading_rect));
}

bool CandidateController::ShowLivePanel(bool with_suggestions) {
  return ShowPanel(with_suggestions, /*conversion=*/false);
}

bool CandidateController::ShowPanel(bool with_suggestions, bool conversion) {
  const commands::Output &output = command_.output();
  const RendererStyleHandler::RubyWindowStyle ruby_style =
      RendererStyleHandler::GetRubyWindowStyle();
  // Vertical writing keeps the separate windows.
  if (IsVerticalWriting(writing_direction_) || !command_.has_preedit_rectangle()) {
    return false;
  }
  LiveReading reading;
  // Without live conversion the composition is its own reading; the row is
  // still shown, so every state has the same panel.
  if (conversion || (!output.live_conversion() && !output.pre_live_conversion_reading())) {
    // The reading of the whole composition stays above the candidates. With
    // more than one segment, the reading of the one being converted is
    // marked (see kReadingFocusAttributeName) and the segments are divided.
    reading = BuildConversionReading(output);
  } else {
    reading = BuildLiveReading(output);
  }
  if (reading.text.empty()) return false;

  // The list under the reading: the suggestions while typing, or the
  // candidates being chosen.
  const bool has_passive_suggestion =
      with_suggestions && output.has_candidate_window() &&
      output.candidate_window().candidate_size() > 0 &&
      (conversion || IsPassiveSuggestionCandidateWindow(output.candidate_window()));
  // The correction line is shown when the correction window would be.
  NSAttributedString *detail =
      reading.detail && command_.has_correction_rectangle() ? reading.detail : nil;
  // While typing, the reading alone does not open the panel without live
  // conversion (the composition is the kana), nor with it when set so: the
  // reading then comes only with the suggestions or the correction line.
  // Choosing candidates keeps it.
  const bool live = output.live_conversion() || output.pre_live_conversion_reading();
  if (!conversion &&
      !ShowsPanelWhileTyping(live, ruby_style.reading_alone, has_passive_suggestion, detail != nil)) {
    ruby_window_->ClearPanel();
    ruby_window_->Hide();
    candidate_window_->Hide();
    cascading_window_->Hide();
    infolist_window_->Hide();
    if (correction_window_->IsVisible()) correction_window_->Hide();
    has_candidate_rect_ = false;
    return true;
  }

  // Under the whole composition, also when it wraps onto more lines. In
  // conversion too: the panel stays put while the focus moves between
  // segments, and the marked reading shows which segment the list is for.
  mozc::Rect anchor(command_.preedit_rectangle().left(),
                    command_.preedit_rectangle().top() - GetBaseScreenHeight(),
                    command_.preedit_rectangle().right() - command_.preedit_rectangle().left(),
                    command_.preedit_rectangle().bottom() - command_.preedit_rectangle().top());
  if (command_.has_conversion_status_preedit_bounds()) {
    const auto &box = command_.conversion_status_preedit_bounds();
    if (box.right() > box.left() && box.bottom() > box.top()) {
      anchor = mozc::Rect(box.left(), box.top() - GetBaseScreenHeight(), box.right() - box.left(),
                          box.bottom() - box.top());
    }
  }

  const CGFloat inset = PanelLeadingInset(ruby_style);
  int candidate_width = 0;
  if (has_passive_suggestion) {
    candidate_window_->SetCandidateWindow(output.candidate_window(), 0, inset);
    candidate_width = candidate_window_->GetWindowSize().width;
  }
  ruby_window_->SetPanel(detail, 0, candidate_width);
  // Candidates are never cut, and the reading can use the width they need.
  if (!ruby_window_->Update(reading, ruby_style,
                            std::max(ReadingWidthLimit(anchor), candidate_width))) {
    ruby_window_->ClearPanel();
    return false;
  }
  const mozc::Size ruby_size = ruby_window_->GetWindowSize();
  if (has_passive_suggestion && ruby_size.width > candidate_width) {
    candidate_window_->SetCandidateWindow(output.candidate_window(), ruby_size.width, inset);
  }
  const mozc::Size candidate_size =
      has_passive_suggestion ? candidate_window_->GetWindowSize() : mozc::Size(0, 0);

  const mozc::Size total(std::max(ruby_size.width, candidate_size.width),
                         ruby_size.height + candidate_size.height);
  mozc::Rect panel;
  bool below = true;
  const mozc::Rect display = GetNearestDisplayRect(anchor);
  if (!WindowUtil::GetPanelWindowRect(anchor, total, ruby_window_->GetCompositionGap(), display,
                                      &panel, &below)) {
    ruby_window_->ClearPanel();
    return false;
  }
  // One window: the reading is the row next to the composition and the
  // suggestions, put into the same window, are on the far side of it.
  const mozc::Rect reading_rect(panel.Left(),
                                below ? panel.Top() : panel.Bottom() - ruby_size.height,
                                ruby_size.width, ruby_size.height);
  const mozc::Rect candidate_rect(panel.Left(),
                                  below ? reading_rect.Bottom() : panel.Top(),
                                  candidate_size.width, candidate_size.height);

  if (!conversion) {
    cascading_window_->Hide();
    infolist_window_->Hide();
  }
  if (correction_window_->IsVisible()) correction_window_->Hide();
  ruby_window_->SetJoinEdge(has_passive_suggestion ? (below ? 1 : 2) : 0);
  NSView *suggestions = nil;
  if (has_passive_suggestion) {
    candidate_window_->SetJoinEdge(below ? 1 : 2);
    suggestions = candidate_window_->TakeViewForPanel();
  } else {
    candidate_window_->Hide();
  }
  if (suggestions != nil) {
    candidates_in_panel_ = true;
    ruby_window_->AttachView(
        suggestions, NSMakeSize(candidate_size.width, candidate_size.height), below);
    candidate_rect_ = candidate_rect;
    has_candidate_rect_ = true;
    // Sub-candidates and usages open beside the list, as from its own window.
    if (conversion) AlignSubWindows(candidate_rect, anchor, display);
  } else {
    has_candidate_rect_ = false;
  }
  ruby_window_->MoveWindow(OriginPointInCocoaCoord(
      mozc::Rect(panel.Left(), panel.Top(), ruby_window_->GetWindowSize().width,
                 ruby_window_->GetWindowSize().height)));
  ruby_window_->Show();
  return true;
}

bool CandidateController::CandidatesShown() {
  return candidate_window_->IsVisible() || (candidates_in_panel_ && ruby_window_->IsVisible());
}

bool CandidateController::ShowCandidatePanel() {
  if (IsVerticalWriting(writing_direction_) || !command_.has_preedit_rectangle()) {
    return false;
  }
  // Choosing candidates: the reading stays above them, as while typing.
  if (command_.output().candidate_window().has_focused_index() &&
      ShowPanel(/*with_suggestions=*/true, /*conversion=*/true)) {
    return true;
  }
  // Suggestions while typing without live conversion: under the reading
  // row, as with live conversion.
  if (!command_.output().candidate_window().has_focused_index() &&
      ShowPanel(/*with_suggestions=*/true, /*conversion=*/false)) {
    return true;
  }
  const RendererStyleHandler::RubyWindowStyle ruby_style =
      RendererStyleHandler::GetRubyWindowStyle();
  const commands::CandidateWindow &candidates = command_.output().candidate_window();
  candidate_window_->SetCandidateWindow(candidates, 0, PanelLeadingInset(ruby_style));
  const mozc::Size size = candidate_window_->GetWindowSize();
  const RendererStyleHandler::RendererStyleType style_type =
      RendererStyleHandler::GetRendererStyleTypeForCandidateWindow(candidates);
  const RendererStyleHandler::CandidateWindowEffectStyle effect =
      RendererStyleHandler::GetCandidateWindowEffectStyle(style_type);
  ruby_window_->ShowListOnly(
      ruby_style, effect.opacity_percent,
      static_cast<CGFloat>(RendererStyleHandler::GetCandidateWindowCornerRadius(style_type)),
      effect.shadow);

  // Under the composition (in conversion, the focused segment), where the
  // panel with a reading starts.
  const mozc::Rect anchor(
      command_.preedit_rectangle().left(),
      command_.preedit_rectangle().top() - GetBaseScreenHeight(),
      command_.preedit_rectangle().right() - command_.preedit_rectangle().left(),
      command_.preedit_rectangle().bottom() - command_.preedit_rectangle().top());
  const mozc::Rect display = GetNearestDisplayRect(anchor);
  mozc::Rect panel;
  bool below = true;
  NSView *list = nil;
  if (!WindowUtil::GetPanelWindowRect(anchor, size, ruby_window_->GetCompositionGap(), display,
                                      &panel, &below) ||
      (list = candidate_window_->TakeViewForPanel()) == nil) {
    ruby_window_->ClearPanel();
    return false;
  }
  ruby_window_->AttachView(list, NSMakeSize(size.width, size.height), /*below=*/true);
  ruby_window_->MoveWindow(OriginPointInCocoaCoord(panel));
  ruby_window_->Show();
  if (correction_window_->IsVisible()) correction_window_->Hide();
  candidates_in_panel_ = true;
  list_only_panel_ = true;
  candidate_rect_ = panel;
  has_candidate_rect_ = true;
  AlignSubWindows(panel, anchor, display);
  return true;
}

mozc::Rect CandidateController::RubyAnchor() const {
  const RendererCommand::Rectangle &anchor = command_.has_ruby_preedit_rectangle()
                                                 ? command_.ruby_preedit_rectangle()
                                                 : command_.preedit_rectangle();
  return mozc::Rect(anchor.left(), anchor.top() - GetBaseScreenHeight(),
                    anchor.right() - anchor.left(), anchor.bottom() - anchor.top());
}

bool CandidateController::AlignRubyWindow(const mozc::Rect *avoid_rect) {
  if (!command_.has_preedit_rectangle()) {
    return false;
  }

  const mozc::Size ruby_size = ruby_window_->GetWindowSize();
  if (ruby_size.width <= 0 || ruby_size.height <= 0) {
    return false;
  }

  const mozc::Rect preedit_rect = RubyAnchor();
  const mozc::Rect display_rect =
      GetNearestDisplayRect(preedit_rect);

  mozc::Rect ruby_rect;
  const bool is_vertical = IsVerticalWriting(writing_direction_);
  const int ruby_gap = ruby_window_->GetCompositionGap();
  const bool placement_succeeded =
      is_vertical
          ? WindowUtil::GetRubyWindowRectForVerticalWriting(
                preedit_rect, ruby_size,
                ruby_window_->GetTextTopOffset(),
                ruby_gap + kVerticalRubyGapAdjustment,
                display_rect, avoid_rect, &ruby_rect)
          : WindowUtil::GetRubyWindowRect(
                preedit_rect, ruby_size,
                ruby_gap,
                display_rect, avoid_rect, &ruby_rect);
  if (!placement_succeeded) {
    return false;
  }

  ruby_window_->MoveWindow(
      OriginPointInCocoaCoord(ruby_rect));
  return true;
}

}  // namespace mozc::renderer::mac
}  // namespace mozc::renderer
}  // namespace mozc
