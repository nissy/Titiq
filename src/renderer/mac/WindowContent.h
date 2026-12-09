// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_RENDERER_MAC_WINDOW_CONTENT_H_
#define MOZC_RENDERER_MAC_WINDOW_CONTENT_H_

#import <AppKit/AppKit.h>
#include <string>
#include <vector>
#include "renderer/conversion_status_indicator.h"
#include "renderer/renderer_style_handler.h"

namespace mozc::renderer::mac {
// Content drawn inside both the IME panels and the embedded settings preview.
struct WindowContentLayout {
  NSSize size;
  CGFloat corner_radius;
  uint32_t opacity;
  RendererStyleHandler::WindowShadowStyle shadow;
};

struct RubyContentLayout {
  WindowContentLayout body;
  int composition_gap;
  int text_top_offset;
};

NSView *CreateRubyView();
NSFont *RubyFont(const RendererStyleHandler::RubyWindowStyle &appearance);
NSColor *CorrectionTextColor(NSColor *background);
RubyContentLayout LayoutRubyContent(NSView *view, const std::string &reading,
                                    const RendererStyleHandler::RubyWindowStyle &appearance,
                                    bool vertical, int maximum_width, int maximum_height,
                                    const std::vector<NSRange> &highlights = {},
                                    NSRange focus = NSMakeRange(NSNotFound, 0));

// The input panel is a ruby view in panel mode. After LayoutRubyContent:
// SetRubyPanel puts |detail| (the line that names a correction, may be nil)
// under the reading, keeps |trailing_reserve| points free at the end of the
// reading for the state tag and makes the view at least |minimum_width| wide.
// It returns the size the reading part takes.
NSSize SetRubyPanel(NSView *view, const RendererStyleHandler::RubyWindowStyle &appearance,
                    NSString *detail, CGFloat trailing_reserve, CGFloat minimum_width);
// Puts |list| (the candidates, |size| large) into the panel, under the
// reading or above it, and resizes the panel's view. Returns the whole size.
NSSize AttachToRubyPanel(NSView *view, NSView *list, NSSize size, bool below);
// Takes |list| off the panel again; done before the panel is laid out anew.
void DetachFromRubyPanel(NSView *view, NSView *list);
// The edge of the reading that touches the list: 0 none, 1 bottom, 2 top.
void SetRubyPanelJoinEdge(NSView *view, int join_edge);
// The distance from the top of the panel to the middle of the reading, and
// the space at the reading's ends: where the state tag goes.
CGFloat RubyPanelFirstLineMiddle(NSView *view);
CGFloat RubyPanelHorizontalPadding(NSView *view);
// The space before the text of the panel's rows.
CGFloat PanelLeadingInset(const RendererStyleHandler::RubyWindowStyle &appearance);

NSView *CreateStatusView();
// |in_panel|: drawn at the end of the reading row of the input panel, as a
// small outlined tag like the number keys of the list, in the colors and the
// display size of |panel_style| (null: the renderer's current style).
WindowContentLayout LayoutStatusContent(NSView *view, ConversionDisplayStatus state,
    const config::Config::ConversionStatusIndicatorStyle &style, bool vertical,
    bool in_panel = false, const RendererStyle *panel_style = nullptr);
}  // namespace mozc::renderer::mac
#endif  // MOZC_RENDERER_MAC_WINDOW_CONTENT_H_
