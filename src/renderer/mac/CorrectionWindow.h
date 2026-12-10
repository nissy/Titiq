// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_RENDERER_MAC_CORRECTION_WINDOW_H_
#define MOZC_RENDERER_MAC_CORRECTION_WINDOW_H_

#import <Cocoa/Cocoa.h>
#include <array>
#include <cstdint>
#include <string>
#include "renderer/mac/RendererBaseWindow.h"

namespace mozc::renderer::mac {
// "もしかして ふんいき" (LiveReading::detail): the kind is |secondary| and the
// rest |normal|; the kana marked as changed get a |band| behind them
// (kReadingFocusAttributeName, see DrawReadingBands).
NSAttributedString* CorrectionDetailLabel(NSAttributedString* detail, NSFont* font,
                                          NSColor* normal, NSColor* secondary, NSColor* band);

class CorrectionWindow : public RendererBaseWindow {
 public:
  // All geometry is in Cocoa screen coordinates. Empty obstacles are ignored.
  void Update(NSAttributedString* detail, const RendererStyleHandler::RubyWindowStyle& ruby_style,
              NSRect word, NSRect work, const std::array<NSRect, 4>& obstacles);

 private:
  void ResetView() override;
  NSAttributedString* detail_ = nil;
  std::string font_name_;
  uint32_t font_weight_ = 0;
  uint32_t size_percent_ = 0;
};
}  // namespace mozc::renderer::mac
#endif  // MOZC_RENDERER_MAC_CORRECTION_WINDOW_H_
