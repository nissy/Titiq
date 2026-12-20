// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_RENDERER_MAC_WINDOW_CONTENT_H_
#define MOZC_RENDERER_MAC_WINDOW_CONTENT_H_

#import <AppKit/AppKit.h>
#include <string>
#include <vector>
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
// The band behind the corrected kana of the reading on |background|.
NSColor *CorrectionBandColor(NSColor *background);
// The band behind the kana a correction put in (the correction line) on
// |background|: the blue of the selected candidate.
NSColor *CorrectedBandColor(NSColor *background);
// Draws the rounded bands that kReadingFocusAttributeName and
// kReadingCorrectionAttributeName ask for behind |text| drawn in |rect|, and
// the lines kReadingDividerAttributeName asks for.
void DrawReadingBands(NSAttributedString *text, NSRect rect);
// |text| itself if it fits in |width|. Otherwise the part around |focus| (with
// none, the end, where typing goes on), with "…" for what is hidden. A focus
// that does not fit alone is cut to its end. Never splits a composed
// character, and always keeps at least one.
NSAttributedString *FitReading(NSAttributedString *text, NSRange focus, CGFloat width);
// A horizontal reading wider than |maximum_width| with its padding is cut by
// FitReading and the view is then just that wide; 0 is no limit.
RubyContentLayout LayoutRubyContent(NSView *view, const std::string &reading,
                                    const RendererStyleHandler::RubyWindowStyle &appearance,
                                    bool vertical, int maximum_width,
                                    const std::vector<NSRange> &highlights = {},
                                    NSRange focus = NSMakeRange(NSNotFound, 0),
                                    const std::vector<NSUInteger> &boundaries = {});

// The input panel is a ruby view in panel mode. After LayoutRubyContent:
// SetRubyPanel puts |detail| (the line that names a correction, may be nil)
// under the reading, keeps |trailing_reserve| points free at the end of the
// reading for the state tag and makes the view at least |minimum_width| wide.
// It returns the size the reading part takes.
NSSize SetRubyPanel(NSView *view, const RendererStyleHandler::RubyWindowStyle &appearance,
                    NSAttributedString *detail, CGFloat trailing_reserve,
                    CGFloat minimum_width);
// Puts |list| (the candidates, |size| large) into the panel, under the
// reading or above it, and resizes the panel's view. Returns the whole size.
NSSize AttachToRubyPanel(NSView *view, NSView *list, NSSize size, bool below);
// Takes |list| off the panel again; done before the panel is laid out anew.
void DetachFromRubyPanel(NSView *view, NSView *list);
// The edge of the reading that touches the list: 0 none, 1 bottom, 2 top.
void SetRubyPanelJoinEdge(NSView *view, int join_edge);
// The space before the text of the panel's rows.
CGFloat PanelLeadingInset(const RendererStyleHandler::RubyWindowStyle &appearance);
}  // namespace mozc::renderer::mac
#endif  // MOZC_RENDERER_MAC_WINDOW_CONTENT_H_
