// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_RENDERER_MAC_PANEL_ORDER_H_
#define MOZC_RENDERER_MAC_PANEL_ORDER_H_

#import <Cocoa/Cocoa.h>

namespace mozc::renderer::mac {

// A panel and its shadow must agree on whether it is shown. LiveEditor can
// record the same ordering calls without putting any window on the desktop.
class PanelOrder {
 public:
#ifdef TITIQ_VERIFY_INSTANCE
  static void RecordIn(NSMutableOrderedSet<NSWindow *> *windows) {
    recorded_ = windows;
  }
#endif

  static void Show(NSPanel *panel, id sender, bool make_key = false) {
#ifdef TITIQ_VERIFY_INSTANCE
    if (recorded_) {
      [recorded_ removeObject:panel];
      [recorded_ addObject:panel];
      return;
    }
#endif
    if (make_key) {
      [panel makeKeyAndOrderFront:sender];
    } else {
      [panel orderFront:sender];
    }
  }

  static void Hide(NSPanel *panel, id sender) {
#ifdef TITIQ_VERIFY_INSTANCE
    if (recorded_) {
      [recorded_ removeObject:panel];
      return;
    }
#endif
    [panel orderOut:sender];
  }

  static bool IsShown(NSWindow *window) {
    if (!window) return false;
#ifdef TITIQ_VERIFY_INSTANCE
    if (recorded_) return [recorded_ containsObject:window];
#endif
    return window.isVisible;
  }

 private:
#ifdef TITIQ_VERIFY_INSTANCE
  static inline NSMutableOrderedSet<NSWindow *> *recorded_ = nil;
#endif
};

}  // namespace mozc::renderer::mac

#endif  // MOZC_RENDERER_MAC_PANEL_ORDER_H_
