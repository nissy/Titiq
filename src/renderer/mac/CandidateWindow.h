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

#ifndef MOZC_RENDERER_MAC_CANDIDATE_WINDOW_H_
#define MOZC_RENDERER_MAC_CANDIDATE_WINDOW_H_

#import <Carbon/Carbon.h>

#include <cstddef>

#include "base/coordinates.h"
#include "renderer/mac/RendererBaseWindow.h"
#include "renderer/mac/mac_writing_direction.h"

namespace mozc {
namespace client {
class SendCommandInterface;
}  // namespace client
namespace commands {
class CandidateWindow;
}  // namespace commands
namespace renderer {
namespace mac {
// CandidateWindow holds a carbon window and maintains the connection
// between a window and a CandidateView.
class CandidateWindow : public RendererBaseWindow {
 public:
  CandidateWindow();
  CandidateWindow(const CandidateWindow &) = delete;
  CandidateWindow &operator=(const CandidateWindow &) = delete;
  virtual ~CandidateWindow();
  void SetSendCommandInterface(
      client::SendCommandInterface *send_command_interface);
  void SetWritingDirection(WritingDirection writing_direction);
  // A positive |minimum_width| (Cocoa points) widens a horizontal window to
  // at least that width. A |panel_inset| of 0 or more gives the candidates
  // the look of the input panel, with their text that far from the leading
  // edge (see CandidateView setPanelLookWithLeadingInset:).
  void SetCandidateWindow(const commands::CandidateWindow &candidate_window,
                          int minimum_width = 0, CGFloat panel_inset = -1);

  // Layout-independent geometry consumed by CandidateController. CandidateView
  // decides whether these values come from the horizontal or vertical engine.
  // The edge joined to the reading of the panel: 0 none, 1 top, 2 bottom.
  // SetCandidateWindow resets it to 0.
  void SetJoinEdge(int join_edge);
  // The view laid out by the last SetCandidateWindow, for the reading's
  // window to hold (RubyWindow::AttachView); this window is hidden. Show()
  // takes the view back.
  NSView* TakeViewForPanel();
  void Show() override;

  mozc::Point GetCandidateAnchorOffset() const;
  mozc::Rect GetCascadingAnchorRect(size_t row) const;

 private:
  void InitWindow();
  void ResetView();
  mozc::client::SendCommandInterface *command_sender_;
  WritingDirection writing_direction_;
  NSUInteger content_autoresizing_mask_ = 0;
};

}  // namespace mac
}  // namespace renderer
}  // namespace mozc
#endif  // MOZC_RENDERER_MAC_CANDIDATE_WINDOW_H_
