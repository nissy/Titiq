// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_RENDERER_MAC_LIVE_READING_H_
#define MOZC_RENDERER_MAC_LIVE_READING_H_

#import <Foundation/Foundation.h>

#include <string>
#include <vector>

#include "protocol/commands.pb.h"

namespace mozc::renderer::mac {
struct LiveReading {
  std::string text;
  std::vector<NSRange> highlights;  // UTF-16 offsets in the entire ruby.
  // The reading of the segment the next key changes: it gets the band of the
  // selected candidate and the rest of the reading is dimmed. NSNotFound when
  // the reading is one piece.
  NSRange focus = NSMakeRange(NSNotFound, 0);
  // The line that names the correction: its kind, a space and the corrected
  // reading of the word ("もしかして ふんいき"); the kana the correction
  // changed carry kCorrectionChangeAttributeName. nil without a correction.
  NSAttributedString* detail = nil;
};

// Marks the changed kana in LiveReading::detail (the value is @YES).
extern NSString* const kCorrectionChangeAttributeName;

// Marks the reading of the segment being converted in the ruby text. The
// value is the color of the rounded band drawn behind it, the same as the
// selected row of the candidates under it.
extern NSString* const kReadingFocusAttributeName;

// Marks the kana a correction changed in the ruby text. The value is the color
// of the rounded band drawn behind them.
extern NSString* const kReadingCorrectionAttributeName;

// Native live conversion is materialized with the caret at the end. An
// earlier corrected segment stays highlighted but no longer owns the popover.
const commands::Preedit::Segment* ActiveLiveCorrection(const commands::Output& output);
LiveReading BuildLiveReading(const commands::Output& output);
}  // namespace mozc::renderer::mac
#endif  // MOZC_RENDERER_MAC_LIVE_READING_H_
