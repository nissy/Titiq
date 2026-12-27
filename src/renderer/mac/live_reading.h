// Copyright 2026 Titiq contributors.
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
  // Where one segment's reading ends and the next one's starts (UTF-16
  // offsets, ascending), drawn as thin lines. Set while live conversion shows
  // its segments and while they are being converted (with |focus|); not while
  // typing without live conversion, where the composition is one piece.
  std::vector<NSUInteger> boundaries;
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

// Marks the first character of a segment's reading that has a segment before
// it: a thin line is drawn in the gap before it. The value is the line's color.
extern NSString* const kReadingDividerAttributeName;

// Visits each marked character once, in order, with its color and UTF-16 offset.
void EnumerateReadingDividers(NSAttributedString* text,
                              void (^visit)(id color, NSUInteger offset));

// Native live conversion is materialized with the caret at the end. An
// earlier corrected segment stays highlighted but no longer owns the popover.
// nullptr for a correction whose reading is shown as corrected.
const commands::Preedit::Segment* ActiveLiveCorrection(const commands::Output& output);
// The reading while typing. With live conversion, the boundaries between its
// segments are set (no focus: no segment is being chosen), except before the
// last one, which is still being typed; text typed since the last conversion
// and unresolved roman belong to that last one.
// Before live conversion starts and during a retry round the reading is one piece.
LiveReading BuildLiveReading(const commands::Output& output);
// The reading of the whole composition, one segment after another. With more
// than one segment and one being converted (HIGHLIGHT), it is the focus and
// the boundaries between the segments are set.
LiveReading BuildConversionReading(const commands::Output& output);
}  // namespace mozc::renderer::mac
#endif  // MOZC_RENDERER_MAC_LIVE_READING_H_
