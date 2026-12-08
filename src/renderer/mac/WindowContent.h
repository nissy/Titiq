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

NSView *CreateStatusView();
// |in_panel|: drawn at the end of the reading row of the input panel, as a
// small outlined tag like the number keys of the list.
WindowContentLayout LayoutStatusContent(NSView *view, ConversionDisplayStatus state,
    const config::Config::ConversionStatusIndicatorStyle &style, bool vertical,
    bool in_panel = false);
}  // namespace mozc::renderer::mac
#endif  // MOZC_RENDERER_MAC_WINDOW_CONTENT_H_
