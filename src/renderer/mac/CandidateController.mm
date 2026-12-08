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

#include "base/coordinates.h"
#include "config/config_handler.h"
#include "protocol/commands.pb.h"
#include "renderer/mac/CandidateController.h"
#include "renderer/mac/CandidateWindow.h"
#include "renderer/mac/ConversionStatusWindow.h"
#include "renderer/mac/CorrectionWindow.h"
#include "renderer/mac/InfolistWindow.h"
#include "renderer/mac/RubyWindow.h"
#include "renderer/mac/live_reading.h"
#include "renderer/mac/mac_candidate_interaction.h"
#include "renderer/mac/mac_view_util.h"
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

// Find the display including the specified point and if it fails to
// find it, pick up the nearest display.  Returns the geometry of the
// found display.
NSScreen *GetNearestScreen(const mozc::Rect &rect) {
  NSPoint point = OriginPointInCocoaCoord(rect);
  float nearest_distance = FLT_MAX;
  NSRect result_rect = NSMakeRect(0, 0, 0, 0);
  for (NSScreen *screen in [NSScreen screens]) {
    NSRect rect = [screen frame];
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
      result_rect = rect;
    }
  }
  for (NSScreen *screen in [NSScreen screens]) {
    if (NSEqualRects([screen frame], result_rect)) {
      return screen;
    }
  }
  return [NSScreen mainScreen];
}

mozc::Rect GetNearestDisplayRect(const mozc::Rect &rect) {
  NSScreen *screen = GetNearestScreen(rect);
  return screen != nil ? RectInMozcCoord([screen frame])
                       : mozc::Rect(0, 0, 0, 0);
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

}  // namespace

CandidateController::CandidateController()
    : candidate_window_(new mac::CandidateWindow),
      cascading_window_(new mac::CandidateWindow),
      infolist_window_(new mac::InfolistWindow),
      ruby_window_(new mac::RubyWindow),
      correction_window_(new mac::CorrectionWindow),
      conversion_status_window_(new mac::ConversionStatusWindow) {
  candidate_window_->SetWindowLevel(NSPopUpMenuWindowLevel);
  // Cascading window should be over the normal candidate window.
  cascading_window_->SetWindowLevel(NSPopUpMenuWindowLevel + 1);
  // Infolist window should be under the normal candidate window.
  infolist_window_->SetWindowLevel(NSPopUpMenuWindowLevel - 1);
  correction_window_->SetWindowLevel(NSPopUpMenuWindowLevel + 2);
  // Under every other window: the candidates must stay readable.
  ruby_window_->SetWindowLevel(NSPopUpMenuWindowLevel + 2);
  conversion_status_window_->SetWindowLevel(NSPopUpMenuWindowLevel + 3);
}

CandidateController::~CandidateController() {
  delete candidate_window_;
  delete cascading_window_;
  delete infolist_window_;
  delete ruby_window_;
  delete correction_window_;
  delete conversion_status_window_;
}

bool CandidateController::Activate() {
  // Do nothing
  return true;
}

bool CandidateController::IsAvailable() const { return true; }

// A continuation offered after a commit is shown in the ruby window, above
// the caret. Nothing is being composed then, so |visible| does not matter and
// every other window is hidden.
bool CandidateController::ShowGhostText() {
  const auto &ghost = command_.ghost_text();
  const auto &box = ghost.caret_rectangle();
  const RendererStyleHandler::RubyWindowStyle style =
      RendererStyleHandler::GetContinuationWindowStyle();
  if (ghost.text().empty() || !ghost.has_caret_rectangle() ||
      box.bottom() <= box.top()) {
    return false;
  }
  // The ruby goes where that of a composition starting at the caret would.
  *command_.mutable_preedit_rectangle() = box;
  command_.clear_ruby_preedit_rectangle();
  mac::LiveReading reading;
  reading.text = ghost.text();
  // An offer belongs to the caret: the reading's fixed place on the screen
  // is not for it.
  ruby_window_->SetFixedLayoutBounds(0, 0);
  ruby_window_->ClearPanel();
  if (!ruby_window_->Update(reading, style)) {
    return false;
  }
  if (IsVerticalWriting(writing_direction_)) {
    if (!AlignRubyWindow(nullptr, /*may_be_fixed=*/false)) return false;
  } else {
    // Under the caret, where the panel of a composition would start.
    const mozc::Rect caret(box.left(), box.top() - GetBaseScreenHeight(),
                           box.right() - box.left(), box.bottom() - box.top());
    mozc::Rect rect;
    bool below = true;
    if (!WindowUtil::GetPanelWindowRect(caret, ruby_window_->GetWindowSize(),
                                        ruby_window_->GetCompositionGap(),
                                        GetNearestDisplayRect(caret), &rect, &below)) {
      return false;
    }
    ruby_window_->MoveWindow(OriginPointInCocoaCoord(rect));
  }
  candidate_window_->Hide();
  cascading_window_->Hide();
  infolist_window_->Hide();
  conversion_status_window_->Hide();
  if (correction_window_->IsVisible()) correction_window_->Hide();
  has_candidate_rect_ = false;
  ruby_window_->Show();
  return true;
}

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
  candidates_in_panel_ = false;
  status_in_panel_ = false;
  list_only_panel_ = false;
  // Resolve the host writing direction before any candidate window performs
  // layout, then propagate that exact snapshot to both candidate windows.
  writing_direction_ = ResolveWritingDirection(command_);
  candidate_window_->SetWritingDirection(writing_direction_);
  cascading_window_->SetWritingDirection(writing_direction_);
  infolist_window_->SetWritingDirection(writing_direction_);
  ruby_window_->SetWritingDirection(writing_direction_);

  // The screen is selected from the active composition, as in the placement
  // path. Bounds must be installed before RubyWindow::Update measures text.
  const auto placement = config::ConfigHandler::GetSharedConfig();
  if (placement != nullptr &&
      placement->ruby_window_placement_mode() ==
          config::Config::RUBY_WINDOW_FIXED_SCREEN) {
    NSScreen *screen = [NSScreen mainScreen];
    if (command_.has_ruby_preedit_rectangle() ||
        command_.has_preedit_rectangle()) {
      const RendererCommand::Rectangle &anchor =
          command_.has_ruby_preedit_rectangle()
              ? command_.ruby_preedit_rectangle()
              : command_.preedit_rectangle();
      const mozc::Rect preedit(
          anchor.left(), anchor.top() - GetBaseScreenHeight(),
          anchor.right() - anchor.left(),
          anchor.bottom() - anchor.top());
      screen = GetNearestScreen(preedit);
    }
    if (screen != nil) {
      const NSRect area = [screen visibleFrame];
      const uint32_t width_percent = std::clamp(
          placement->ruby_window_fixed_wrap_width_percent(), 40u, 100u);
      const int32_t maximum_width = static_cast<int32_t>(
          std::floor(NSWidth(area) * width_percent / 100.0));
      const int32_t maximum_height = static_cast<int32_t>(
          std::floor(NSHeight(area) * 0.90));
      ruby_window_->SetFixedLayoutBounds(
          std::max<int32_t>(1, maximum_width),
          std::max<int32_t>(1, maximum_height));
    } else {
      ruby_window_->SetFixedLayoutBounds(0, 0);
    }
  } else {
    ruby_window_->SetFixedLayoutBounds(0, 0);
  }

  if (ShowGhostText()) return true;

  if ((!command_.visible() || !command_.output().live_conversion()) &&
      correction_window_->IsVisible()) {
    correction_window_->Hide();
  }
  if (!command_.visible()) {
    candidate_window_->Hide();
    cascading_window_->Hide();
    infolist_window_->Hide();
    ruby_window_->Hide();
    conversion_status_window_->Hide();
    has_candidate_rect_ = false;
    return true;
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
    const LiveReading reading = ruby_style.enabled || ActiveLiveCorrection(command_.output())
                                    ? BuildLiveReading(command_.output())
                                    : LiveReading{};
    if (ruby_style.enabled && ruby_window_->Update(reading, ruby_style) &&
        AlignRubyWindow(ruby_avoid_rect)) {
      ruby_window_->Show();
    } else {
      ruby_window_->Hide();
    }
    UpdateConversionStatus();
    if (reading.detail && command_.has_correction_rectangle() &&
        config::ConfigHandler::GetSharedConfig()->show_live_correction_window()) {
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
          reading.detail, ruby_style, word, GetNearestScreen(RectInMozcCoord(word)).visibleFrame,
          {visibleFrame(ruby_window_), visibleFrame(conversion_status_window_),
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
    if (ruby_style.enabled &&
        ruby_window_->Update(BuildLiveReading(command_.output()), ruby_style) &&
        AlignRubyWindow(nullptr)) {
      ruby_window_->Show();
    } else {
      ruby_window_->Hide();
    }
    UpdateConversionStatus();
    return true;
  }

  if (!command_.has_output() ||
      !command_.output().has_candidate_window() ||
      command_.output().candidate_window().candidate_size() == 0) {
    // A composition with no list still gets the panel under it: the reading
    // (with the segment being converted marked) and the conversion status.
    if (command_.has_output() && command_.output().preedit().segment_size() > 0) {
      bool converting = false;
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
    UpdateConversionStatus();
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
        infolist_window_->DelayShow(candidate_window.usages().delay());
      } else {
        infolist_window_->DelayHide(kHideWindowDelay);
      }
    } else {
      infolist_window_->DelayHide(kHideWindowDelay);
    }
  } else {
    // Hide infolist window immediately.
    infolist_window_->Hide();
  }

  UpdateConversionStatus();
  return true;
}

void CandidateController::UpdateConversionStatus() {
  // Match the ruby overlay: passive suggestions may accompany live
  // composition, but focused candidate lists take precedence.
  if (CandidatesShown() &&
      (!command_.has_output() ||
       ShouldHideConversionStatusForCandidate(command_.output(), true))) {
    conversion_status_window_->Hide();
    return;
  }
  // Already placed in the panel's reading row.
  if (status_in_panel_ && ruby_window_->IsVisible()) return;
  if (!conversion_status_window_->Update(
          command_, IsVerticalWriting(writing_direction_)) ||
      !command_.has_preedit_rectangle()) {
    conversion_status_window_->Hide();
    return;
  }
  const auto& cfg = config::ConfigHandler::GetSharedConfig();
  const auto& style = cfg->conversion_status_indicator_style();
  const mozc::Rect preedit(
      command_.preedit_rectangle().left(),
      command_.preedit_rectangle().top() - GetBaseScreenHeight(),
      command_.preedit_rectangle().right() - command_.preedit_rectangle().left(),
      command_.preedit_rectangle().bottom() - command_.preedit_rectangle().top());
  mozc::Rect full_preedit;
  const mozc::Rect* full_preedit_ptr = nullptr;
  if (command_.has_conversion_status_preedit_bounds()) {
    const auto& box = command_.conversion_status_preedit_bounds();
    if (box.right() > box.left() && box.bottom() > box.top()) {
      full_preedit = mozc::Rect(
          box.left(), box.top() - GetBaseScreenHeight(),
          box.right() - box.left(), box.bottom() - box.top());
      full_preedit_ptr = &full_preedit;
    }
  }
  mozc::Rect ruby_rect;
  const mozc::Rect *ruby_ptr = nullptr;
  // The panel's window holding only candidates is a candidate window here.
  if (ruby_window_->IsVisible() && !list_only_panel_) {
    // RubyWindow uses Cocoa bottom-left coordinates.
    const NSRect frame = ruby_window_->GetWindowFrame();
    ruby_rect = RectInMozcCoord(frame);
    ruby_ptr = &ruby_rect;
  }
  const mozc::Rect display = GetNearestDisplayRect(preedit);
  const mozc::Size size = conversion_status_window_->GetWindowSize();
  // AlignWindows() stores the actual candidate geometry in candidate_rect_.
  // Do not pass a fresh empty rectangle: passive suggestions remain visible
  // with the status and must be excluded from placement.
  const mozc::Rect* obstacle = has_candidate_rect_ && CandidatesShown()
      ? &candidate_rect_ : nullptr;
  mozc::Rect target;
  if (!PlaceConversionStatusIndicator(preedit, ruby_ptr, obstacle, display,
        size, IsVerticalWriting(writing_direction_), style, &target,
        full_preedit_ptr)) {
    conversion_status_window_->Hide();
    return;
  }
  const NSPoint next_origin = OriginPointInCocoaCoord(target);
  const NSPoint old_origin = conversion_status_window_->GetWindowFrame().origin;
  if (old_origin.x != next_origin.x || old_origin.y != next_origin.y) {
    conversion_status_window_->MoveWindow(next_origin);
  }
  if (!conversion_status_window_->IsVisible()) {
    conversion_status_window_->Show();
  }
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
  const auto config = config::ConfigHandler::GetSharedConfig();
  const RendererStyleHandler::RubyWindowStyle ruby_style =
      RendererStyleHandler::GetRubyWindowStyle();
  // A ruby turned off or put at a fixed place on the screen keeps the
  // separate windows, and so does vertical writing.
  if (config == nullptr || !ruby_style.enabled || IsVerticalWriting(writing_direction_) ||
      !command_.has_preedit_rectangle() ||
      config->ruby_window_placement_mode() == config::Config::RUBY_WINDOW_FIXED_SCREEN) {
    return false;
  }
  LiveReading reading;
  // Without live conversion the composition is its own reading; the row
  // still holds the conversion status, so every state has the same panel.
  if (conversion || (!output.live_conversion() && !output.pre_live_conversion_reading())) {
    // The reading of the whole composition stays above the candidates. With
    // more than one segment, the reading of the one being converted is
    // marked (see kReadingFocusAttributeName).
    const bool segmented = output.preedit().segment_size() > 1;
    NSUInteger units = 0;
    for (const auto &segment : output.preedit().segment()) {
      const std::string &key = segment.key().empty() ? segment.value() : segment.key();
      const NSUInteger length =
          [[NSString alloc] initWithBytes:key.data() length:key.size() encoding:NSUTF8StringEncoding]
              .length;
      if (segmented && segment.annotation() == commands::Preedit::Segment::HIGHLIGHT) {
        reading.focus = NSMakeRange(units, length);
      }
      units += length;
      reading.text.append(key);
    }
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
  NSString *detail = reading.detail && command_.has_correction_rectangle() &&
                             config->show_live_correction_window()
                         ? reading.detail
                         : nil;

  // The conversion status sits at the end of the reading line when it
  // would go beside the ruby; other placements keep their own place.
  const auto placement = config->conversion_status_indicator_style().placement();
  const bool status_in_panel = placement == config::Config::CONVERSION_STATUS_AUTO ||
                               placement == config::Config::CONVERSION_STATUS_RUBY_SIDE;
  // In the panel it covers nothing, so it stays while candidates are chosen.
  const bool status_shown =
      status_in_panel &&
      (conversion || !ShouldHideConversionStatusForCandidate(output, has_passive_suggestion)) &&
      conversion_status_window_->Update(command_, /*vertical=*/false, /*in_panel=*/true);
  const mozc::Size status_size =
      status_shown ? conversion_status_window_->GetWindowSize() : mozc::Size(0, 0);
  constexpr int kStatusSpacing = 8;

  const CGFloat inset = PanelLeadingInset(ruby_style);
  int candidate_width = 0;
  if (has_passive_suggestion) {
    candidate_window_->SetCandidateWindow(output.candidate_window(), 0, inset);
    candidate_width = candidate_window_->GetWindowSize().width;
  }
  ruby_window_->SetPanel(detail, status_shown ? status_size.width + kStatusSpacing : 0,
                         candidate_width);
  if (!ruby_window_->Update(reading, ruby_style)) {
    ruby_window_->ClearPanel();
    return false;
  }
  const mozc::Size ruby_size = ruby_window_->GetWindowSize();
  if (has_passive_suggestion && ruby_size.width > candidate_width) {
    candidate_window_->SetCandidateWindow(output.candidate_window(), ruby_size.width, inset);
  }
  const mozc::Size candidate_size =
      has_passive_suggestion ? candidate_window_->GetWindowSize() : mozc::Size(0, 0);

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

  if (status_shown) {
    const int padding = static_cast<int>(std::ceil(ruby_window_->GetHorizontalPadding()));
    const int middle = static_cast<int>(std::lround(ruby_window_->GetFirstLineMiddle()));
    const mozc::Rect status_rect(reading_rect.Right() - padding - status_size.width,
                                 reading_rect.Top() + middle - status_size.height / 2,
                                 status_size.width, status_size.height);
    conversion_status_window_->MoveWindow(OriginPointInCocoaCoord(status_rect));
    if (!conversion_status_window_->IsVisible()) conversion_status_window_->Show();
    status_in_panel_ = true;
  } else if (status_in_panel) {
    conversion_status_window_->Hide();
  } else {
    UpdateConversionStatus();
  }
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
  // row, which holds the conversion status, as with live conversion.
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

bool CandidateController::AlignRubyWindow(
    const mozc::Rect *avoid_rect, bool may_be_fixed) {
  const auto placement_config = config::ConfigHandler::GetSharedConfig();
  if (may_be_fixed && placement_config != nullptr &&
      placement_config->ruby_window_placement_mode() ==
          config::Config::RUBY_WINDOW_FIXED_SCREEN) {
    const mozc::Size size = ruby_window_->GetWindowSize();
    NSScreen *screen = [NSScreen mainScreen];
    if (command_.has_ruby_preedit_rectangle() ||
        command_.has_preedit_rectangle()) {
      const RendererCommand::Rectangle &anchor =
          command_.has_ruby_preedit_rectangle()
              ? command_.ruby_preedit_rectangle()
              : command_.preedit_rectangle();
      const mozc::Rect preedit(
          anchor.left(), anchor.top() - GetBaseScreenHeight(),
          anchor.right() - anchor.left(),
          anchor.bottom() - anchor.top());
      screen = GetNearestScreen(preedit);
    }
    if (screen == nil) {
      return false;
    }
    const mozc::Rect area = RectInMozcCoord([screen visibleFrame]);
    mozc::Rect placement;
    if (!WindowUtil::GetFixedRubyWindowRect(
            area, size,
            placement_config->ruby_window_fixed_x_percent(),
            placement_config->ruby_window_fixed_y_percent(),
            mozc::Point(placement_config->ruby_window_fixed_offset_x(),
                        placement_config->ruby_window_fixed_offset_y()),
            &placement)) {
      return false;
    }
    ruby_window_->MoveWindow(OriginPointInCocoaCoord(placement));
    return true;
  }

  if (!command_.has_preedit_rectangle()) {
    return false;
  }

  const mozc::Size ruby_size = ruby_window_->GetWindowSize();
  if (ruby_size.width <= 0 || ruby_size.height <= 0) {
    return false;
  }

  const RendererCommand::Rectangle &anchor =
      command_.has_ruby_preedit_rectangle()
          ? command_.ruby_preedit_rectangle()
          : command_.preedit_rectangle();

  const mozc::Size preedit_size(
      anchor.right() - anchor.left(),
      anchor.bottom() - anchor.top());

  const mozc::Rect preedit_rect(
      mozc::Point(anchor.left(),
                  anchor.top() - GetBaseScreenHeight()),
      preedit_size);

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
