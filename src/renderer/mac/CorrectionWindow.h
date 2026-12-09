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
// "もしかして　入力 いん　補正後 んい": the label is |secondary| and only the
// replacement is |accent|; text that does not have that form is |normal|.
NSAttributedString* CorrectionDetailLabel(NSString* detail, NSFont* font, NSColor* normal,
                                          NSColor* secondary, NSColor* accent);

class CorrectionWindow : public RendererBaseWindow {
 public:
  // All geometry is in Cocoa screen coordinates. Empty obstacles are ignored.
  void Update(NSString* detail, const RendererStyleHandler::RubyWindowStyle& ruby_style,
              NSRect word, NSRect work, const std::array<NSRect, 4>& obstacles);

 private:
  void ResetView() override;
  std::string font_name_;
  uint32_t font_weight_ = 0;
  uint32_t size_percent_ = 0;
};
}  // namespace mozc::renderer::mac
#endif  // MOZC_RENDERER_MAC_CORRECTION_WINDOW_H_
