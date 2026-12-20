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

#ifndef MOZC_RENDERER_MAC_CANDIDATE_CONTROLLER_H_
#define MOZC_RENDERER_MAC_CANDIDATE_CONTROLLER_H_

#include <CoreGraphics/CGGeometry.h>

#include <cstdint>
#include <vector>

#include "base/coordinates.h"
#include "protocol/renderer_command.pb.h"
#include "renderer/mac/mac_window_levels.h"
#include "renderer/mac/mac_writing_direction.h"
#include "renderer/renderer_interface.h"

namespace mozc {
namespace client {
class SendCommandInterface;
}  // namespace client

namespace renderer {
namespace mac {
class CandidateWindow;

// Where the renderer may put its windows: a screen's frame and visible frame,
// in Cocoa coordinates.
struct ScreenArea {
  CGRect frame;
  CGRect visible;
};

// Has the renderer place its windows on these screens instead of the real
// ones. Only for the LiveEditor checker (mac/live_editor_qa.mm), which keeps
// its windows where no display is, so that nothing of a run shows on the
// person's screens. Empty gives the real screens back. The base of the
// coordinates (the height of the screen with the menu bar) stays the real one.
void SetScreensForTesting(std::vector<ScreenArea> screens);

class CorrectionWindow;
class InfolistWindow;
class RubyWindow;

// CandidateController implements the renderer interface for Mac.  For
// the detailed information of renderer interface, see
// renderer/renderer_interface.h.
class CandidateController : public RendererInterface {
 public:
  CandidateController();
  CandidateController(const CandidateController &) = delete;
  CandidateController &operator=(const CandidateController &) = delete;
  ~CandidateController();
  virtual bool Activate();
  virtual bool IsAvailable() const;
  virtual bool ExecCommand(const commands::RendererCommand &command);
  virtual void SetSendCommandInterface(
      client::SendCommandInterface *send_command_interface);

 private:
  void ApplyWindowLevels(const mac::WindowLevels &levels);
  // Relocate windows to prevent overlaps.
  // keep_clear (Mozc coordinates) is a window below the composition that the
  // candidate window must stay under in horizontal writing; null for none.
  void AlignWindows(const mozc::Rect *keep_clear = nullptr);
  bool AlignRubyWindow(const mozc::Rect *avoid_rect);
  // What the reading in a window of its own is placed by.
  mozc::Rect RubyAnchor() const;
  // Live conversion in horizontal writing: the reading, the correction that
  // was applied and the passive suggestions as one
  // panel under the composition. Before live conversion starts there are no
  // suggestions in it (|with_suggestions| false), as before. Returns false to
  // use the separate windows.
  bool ShowLivePanel(bool with_suggestions);
  // The panel with the reading at the top. |conversion|: the candidates being
  // chosen (focused) are its list and the reading is that of the whole
  // composition; otherwise the passive suggestions of live conversion.
  bool ShowPanel(bool with_suggestions, bool conversion);
  // Horizontal writing: candidates on their own (conversion, or suggestions
  // without live conversion) in the panel's window, where the panel with a
  // reading would be. Returns false to use the candidate window.
  bool ShowCandidatePanel();
  // Places the cascading and infolist windows next to |candidate_rect|.
  void AlignSubWindows(const mozc::Rect &candidate_rect, const mozc::Rect &preedit_rect,
                       const mozc::Rect &display_rect);
  // The candidate list is on screen, in its own window or in the panel's.
  bool CandidatesShown();

  // We don't use std::unique_ptr<> for those two pointers because we don't
  // want to include CandidateWindow.h when the user of this class
  // includes this file.  Because CandidateWindow.h and InfolistWindow.h are in
  // Objective-C++, the user file must be .mm files if we use
  // std::unique_ptr<>.
  CandidateWindow *candidate_window_;
  CandidateWindow *cascading_window_;
  InfolistWindow *infolist_window_;
  RubyWindow *ruby_window_;
  CorrectionWindow *correction_window_;
  mozc::Rect candidate_rect_;
  bool has_candidate_rect_ = false;
  bool candidates_in_panel_ = false;
  // The panel's window shows candidates without a reading (ShowCandidatePanel).
  bool list_only_panel_ = false;
  WritingDirection writing_direction_ = WritingDirection::kHorizontal;
  // The levels every panel has now (ApplyWindowLevels).
  WindowLevels levels_ = UsualLevels();
  mozc::commands::RendererCommand command_;
};

}  // namespace mac
}  // namespace renderer
}  // namespace mozc

#endif  // MOZC_RENDERER_MAC_CANDIDATE_CONTROLLER_H_
