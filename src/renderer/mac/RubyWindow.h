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

#ifndef MOZC_RENDERER_MAC_RUBY_WINDOW_H_
#define MOZC_RENDERER_MAC_RUBY_WINDOW_H_

#include <cstdint>
#include <string>

#include "renderer/mac/RendererBaseWindow.h"
#include "renderer/mac/mac_writing_direction.h"

namespace mozc {
namespace commands {
class RendererCommand;
}  // namespace commands

namespace renderer {
namespace mac {

struct LiveReading;

// Space between the leading edge of the panel and its text (the reading in
// horizontal writing), for the candidates shown under it.
CGFloat PanelLeadingInset(const RendererStyleHandler::RubyWindowStyle& appearance);

class RubyWindow : public RendererBaseWindow {
 public:
  RubyWindow();
  RubyWindow(const RubyWindow &) = delete;
  RubyWindow &operator=(const RubyWindow &) = delete;
  ~RubyWindow() override;

  void SetWritingDirection(WritingDirection writing_direction);
  // Zero disables fixed-mode bounds. Values are Cocoa points.
  void SetFixedLayoutBounds(int32_t maximum_width, int32_t maximum_height);
  bool Update(const LiveReading& reading,
              const RendererStyleHandler::RubyWindowStyle& appearance);

  // Panel mode, for horizontal writing: the next Update draws the reading
  // from the leading edge with the correction |detail| (may be nil, see
  // CorrectionDetailLabel) on a line below it,
  // keeps |trailing_reserve| points free at the end of the reading line (for
  // the conversion status) and makes the window at least |minimum_width|
  // wide. ClearPanel() returns to the plain ruby window.
  void SetPanel(NSString* detail, CGFloat trailing_reserve, CGFloat minimum_width);
  void ClearPanel();
  // Panel mode: puts |view| (the suggestions, |size| points) into this
  // window, below the reading or above it, and grows the window to hold it.
  // Call after Update; Update and ClearPanel take the view out again.
  void AttachView(NSView* view, NSSize size, bool below);
  // Panel mode with no reading row, for candidates shown on their own
  // (conversion, or suggestions without live conversion): AttachView then
  // makes the window just the candidates, with the given window effects.
  void ShowListOnly(const RendererStyleHandler::RubyWindowStyle& appearance,
                    uint32_t opacity_percent, CGFloat corner_radius,
                    const RendererStyleHandler::WindowShadowStyle& shadow);
  // The edge joined to the suggestions: 0 none, 1 bottom, 2 top.
  void SetJoinEdge(int join_edge);
  // Distance from the window's top edge to the middle of the reading line.
  CGFloat GetFirstLineMiddle() const;
  // Space between the window's leading or trailing edge and the text.
  CGFloat GetHorizontalPadding() const;

  // Returns the scaled distance between the composition text and ruby window.
  int32_t GetCompositionGap() const;

  // Returns the vertical-writing inset from the ruby window's top edge to the
  // Core Text frame that contains the first ruby glyph.
  int32_t GetTextTopOffset() const;

 private:
  void InitWindow() override;
  void ResetView() override;

  WritingDirection writing_direction_ = WritingDirection::kHorizontal;
  int32_t fixed_maximum_width_ = 0;
  int32_t fixed_maximum_height_ = 0;
  int32_t composition_gap_ = 4;
  int32_t text_top_offset_ = 0;
  bool panel_ = false;
  NSString* panel_detail_ = nil;
  CGFloat panel_trailing_reserve_ = 0;
  CGFloat panel_minimum_width_ = 0;
  NSView* attached_view_ = nil;

  void DetachView();
};

}  // namespace mac
}  // namespace renderer
}  // namespace mozc

#endif  // MOZC_RENDERER_MAC_RUBY_WINDOW_H_
