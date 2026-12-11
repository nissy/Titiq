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

#include "renderer/mac/RubyWindow.h"
#include "renderer/mac/CorrectionWindow.h"
#include "renderer/mac/WindowContent.h"
#include "renderer/mac/live_reading.h"

#import <Cocoa/Cocoa.h>
#import <CoreText/CoreText.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <string>
#include <vector>

#include "protocol/commands.pb.h"
#include "protocol/renderer_command.pb.h"
#include "protocol/renderer_style.pb.h"
#include "renderer/mac/mac_view_util.h"
#include "renderer/renderer_style_handler.h"

namespace {

// The size of the candidate rows (renderer_style.textproto), so the reading
// and the list under it read as one panel.
constexpr CGFloat kBaseFontSize = 14.0;

CGFloat ScaleMetric(uint32_t value, uint32_t size_percent) {
  return std::round(
      static_cast<CGFloat>(value) *
      static_cast<CGFloat>(size_percent) / 100.0);
}

// Ruby spacing values are defined as physical pixels at the Windows
// 144-DPI design baseline. Cocoa geometry is expressed in 72-DPI points.
// Preserve the shared Windows value and convert only at the macOS boundary.
CGFloat ScaleWindowsRubySpacingToCocoaPoints(
    uint32_t value, uint32_t size_percent) {
  const CGFloat windows_design_pixels =
      std::round(
          static_cast<CGFloat>(value) *
          static_cast<CGFloat>(size_percent) / 100.0);
  return windows_design_pixels * 72.0 / 144.0;
}

CGFloat ScaleFontSize(uint32_t size_percent) {
  return std::max<CGFloat>(
      1.0,
      kBaseFontSize * static_cast<CGFloat>(size_percent) / 100.0);
}

NSColor *ToNSColor(uint32_t rgb) {
  return [NSColor
      colorWithCalibratedRed:static_cast<CGFloat>((rgb >> 16) & 0xff) / 255.0
                       green:static_cast<CGFloat>((rgb >> 8) & 0xff) / 255.0
                        blue:static_cast<CGFloat>(rgb & 0xff) / 255.0
                       alpha:1.0];
}

constexpr CGFloat kVerticalCoreTextSafety = 4.0;

NSDictionary *VerticalFrameAttributes() {
  return @{
    (__bridge id)kCTFrameProgressionAttributeName :
        @(kCTFrameProgressionRightToLeft)
  };
}

NSAttributedString *MakeVerticalAttributedString(
    NSAttributedString *base) {
  if (base == nil) {
    return [[NSAttributedString alloc] initWithString:@""];
  }

  NSMutableAttributedString *vertical =
      [[NSMutableAttributedString alloc] initWithAttributedString:base];
  if ([vertical length] == 0) {
    return vertical;
  }

  const NSRange full_range = NSMakeRange(0, [vertical length]);
  [vertical addAttribute:(__bridge id)kCTVerticalFormsAttributeName
                   value:@YES
                   range:full_range];

  NSFont *font =
      [base attribute:NSFontAttributeName atIndex:0 effectiveRange:nullptr];
  if (font != nil) {
    CTFontRef ct_font = CTFontCreateWithName(
        (__bridge CFStringRef)[font fontName], [font pointSize], nullptr);
    if (ct_font != nullptr) {
      [vertical addAttribute:(__bridge id)kCTFontAttributeName
                       value:(__bridge id)ct_font
                       range:full_range];
      CFRelease(ct_font);
    }
  }

  [base enumerateAttribute:NSForegroundColorAttributeName
                   inRange:full_range
                   options:0
                usingBlock:^(NSColor *color, NSRange range, BOOL *) {
                  NSColor *rgb = [color colorUsingColorSpace:[NSColorSpace deviceRGBColorSpace]];
                  if (rgb.CGColor) {
                    [vertical addAttribute:(__bridge id)kCTForegroundColorAttributeName
                                     value:(__bridge id)rgb.CGColor
                                     range:range];
                  }
                }];

  return vertical;
}

CFIndex VisibleVerticalStringLength(
    CTFramesetterRef framesetter, CGFloat width, CGFloat height) {
  if (framesetter == nullptr || width <= 0 || height <= 0) {
    return 0;
  }

  const CGRect local_rect = CGRectMake(0, 0, width, height);
  CGPathRef path = CGPathCreateWithRect(local_rect, nullptr);
  if (path == nullptr) {
    return 0;
  }

  CTFrameRef frame = CTFramesetterCreateFrame(
      framesetter, CFRangeMake(0, 0), path,
      (__bridge CFDictionaryRef)VerticalFrameAttributes());
  CGPathRelease(path);
  if (frame == nullptr) {
    return 0;
  }

  const CFRange visible = CTFrameGetVisibleStringRange(frame);
  CFRelease(frame);
  return visible.length;
}

struct VerticalRubyMetrics {
  // Technical Core Text frame width needed for full-fit shaping.
  CGFloat frame_width = 0.0;
  // Visible pill-column width. This intentionally ignores Latin-run
  // typographic ascent/descent inflation and instead follows one nominal CJK
  // vertical column plus actual glyph-path cross-axis ink.
  CGFloat visual_width = 0.0;
  CGFloat frame_height = 0.0;
};

VerticalRubyMetrics MeasureVerticalAttributedString(
    NSAttributedString *text) {
  VerticalRubyMetrics result;
  if (text == nil || [text length] == 0) {
    return result;
  }

  CTFramesetterRef framesetter = CTFramesetterCreateWithAttributedString(
      (__bridge CFAttributedStringRef)text);
  if (framesetter == nullptr) {
    return result;
  }

  CFRange fit_range = CFRangeMake(0, 0);
  const CGSize suggested = CTFramesetterSuggestFrameSizeWithConstraints(
      framesetter, CFRangeMake(0, 0),
      (__bridge CFDictionaryRef)VerticalFrameAttributes(),
      CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX), &fit_range);

  NSFont *font =
      [text attribute:NSFontAttributeName atIndex:0 effectiveRange:nullptr];
  const CGFloat line_floor =
      font != nil
          ? std::ceil(std::max<CGFloat>(
                1.0, [font ascender] - [font descender] + [font leading]))
          : 1.0;
  const CGFloat point_size =
      font != nil ? std::max<CGFloat>(1.0, [font pointSize]) : 16.0;

  result.frame_width = std::ceil(std::max<CGFloat>(
      line_floor, std::max<CGFloat>(1.0, suggested.width) + 1.0));

  CGFloat low = 1.0;
  CGFloat high = std::max({
      std::ceil(std::max<CGFloat>(1.0, suggested.height)) + 4.0,
      line_floor + 4.0,
      point_size * std::max<NSUInteger>(1, [text length]) * 2.5 + 32.0,
  });

  const CFIndex total_length = static_cast<CFIndex>([text length]);
  while (VisibleVerticalStringLength(
             framesetter, result.frame_width, high) < total_length) {
    high *= 2.0;
    if (high > 20000.0) {
      break;
    }
  }

  for (int iteration = 0; iteration < 24; ++iteration) {
    const CGFloat middle = (low + high) / 2.0;
    if (VisibleVerticalStringLength(
            framesetter, result.frame_width, middle) >= total_length) {
      high = middle;
    } else {
      low = middle;
    }
  }

  result.frame_height = std::ceil(std::max({
      std::max<CGFloat>(1.0, suggested.height),
      std::ceil(high + 1.0),
      line_floor,
  }));

  CGFloat nominal_column_width = 1.0;
  NSDictionary *attributes =
      [text attributesAtIndex:0 effectiveRange:nullptr];
  if (attributes != nil) {
    NSAttributedString *cjk_probe =
        [[NSAttributedString alloc] initWithString:@"日"
                                        attributes:attributes];
    CTLineRef cjk_line = CTLineCreateWithAttributedString(
        (__bridge CFAttributedStringRef)cjk_probe);
    if (cjk_line != nullptr) {
      CGFloat ascent = 0.0;
      CGFloat descent = 0.0;
      CGFloat leading = 0.0;
      CTLineGetTypographicBounds(
          cjk_line, &ascent, &descent, &leading);
      nominal_column_width = std::ceil(std::max<CGFloat>(
          1.0, ascent + descent + leading));
      CFRelease(cjk_line);
    }
  }

  CGFloat glyph_ink_cross_axis = 1.0;
  CTLineRef line = CTLineCreateWithAttributedString(
      (__bridge CFAttributedStringRef)text);
  if (line != nullptr) {
    const CGRect glyph_bounds = CTLineGetBoundsWithOptions(
        line, kCTLineBoundsUseGlyphPathBounds |
                  kCTLineBoundsExcludeTypographicLeading);
    // In a vertical CTLine the glyph-path Y extent is the visible cross-axis
    // ink. A pending Latin run can inflate CTLine ascent/descent without
    // increasing this ink extent, so the pill must not use those inflated
    // typographic metrics as its visible column width.
    glyph_ink_cross_axis = std::ceil(std::max<CGFloat>(
        1.0, CGRectGetHeight(glyph_bounds)));
    CFRelease(line);
  }

  result.visual_width = std::ceil(std::max(
      nominal_column_width, glyph_ink_cross_axis));

  CFRelease(framesetter);
  return result;
}

NSAttributedString *SuffixByComposedCharacterRange(NSAttributedString *original, NSUInteger start,
                                                   NSAttributedString *ellipsis) {
  if (original == nil || [original length] == 0 || start == 0) {
    return original;
  }
  NSMutableAttributedString *result = [ellipsis mutableCopy];
  if (start < [original length]) {
    [result appendAttributedString:[original attributedSubstringFromRange:
        NSMakeRange(start, [original length] - start)]];
  }
  return result;
}

std::vector<NSUInteger> ComposedCharacterStarts(NSString *text) {
  std::vector<NSUInteger> starts = {0};
  if (text == nil) {
    return starts;
  }
  const NSUInteger length = [text length];
  for (NSUInteger pos = 0; pos < length;) {
    const NSRange cluster =
        [text rangeOfComposedCharacterSequenceAtIndex:pos];
    pos = NSMaxRange(cluster);
    starts.push_back(pos);
  }
  return starts;
}

CGFloat VerticalRubyContentScale(const VerticalRubyMetrics &metrics,
                                 CGFloat maximum_width,
                                 CGFloat horizontal_padding) {
  if (maximum_width <= 0.0) {
    return 1.0;
  }
  const CGFloat available_width =
      std::max<CGFloat>(1.0, maximum_width - 2.0 * horizontal_padding);
  return std::min<CGFloat>(
      1.0, available_width /
               std::max<CGFloat>(1.0, metrics.visual_width));
}

void DrawVerticalAttributedString(
    NSAttributedString *text, const NSRect &visual_rect,
    CGFloat technical_frame_width) {
  if (text == nil || [text length] == 0 ||
      visual_rect.size.width <= 0 || visual_rect.size.height <= 0 ||
      technical_frame_width <= 0) {
    return;
  }

  CTFramesetterRef framesetter = CTFramesetterCreateWithAttributedString(
      (__bridge CFAttributedStringRef)text);
  if (framesetter == nullptr) {
    return;
  }

  const CGFloat draw_width =
      technical_frame_width + kVerticalCoreTextSafety;
  const CGRect local_rect =
      CGRectMake(0, 0, draw_width, visual_rect.size.height);
  CGPathRef path = CGPathCreateWithRect(local_rect, nullptr);
  if (path == nullptr) {
    CFRelease(framesetter);
    return;
  }

  CTFrameRef frame = CTFramesetterCreateFrame(
      framesetter, CFRangeMake(0, 0), path,
      (__bridge CFDictionaryRef)VerticalFrameAttributes());

  CGFloat correction_x = 0.0;
  if (frame != nullptr) {
    CFArrayRef lines = CTFrameGetLines(frame);
    const CFIndex line_count =
        lines != nullptr ? CFArrayGetCount(lines) : 0;
    if (line_count > 0) {
      std::vector<CGPoint> origins(static_cast<size_t>(line_count));
      CTFrameGetLineOrigins(
          frame, CFRangeMake(0, 0), origins.data());
      correction_x = draw_width / 2.0 - origins[0].x;
    }
  }

  CGContextRef context =
      [[NSGraphicsContext currentContext] CGContext];
  if (context != nullptr && frame != nullptr) {
    // RubyView uses Cocoa's normal non-flipped coordinate system, so Core Text
    // can draw directly in Quartz coordinates.  Keep the technical frame
    // wider than the visible pill column and center the actual CT line origin.
    const CGFloat draw_x =
        NSMidX(visual_rect) - draw_width / 2.0 + correction_x;
    CGContextSaveGState(context);
    CGContextSetTextMatrix(context, CGAffineTransformIdentity);
    CGContextTranslateCTM(
        context, draw_x, NSMinY(visual_rect));
    CTFrameDraw(frame, context);
    CGContextRestoreGState(context);
  }

  if (frame != nullptr) {
    CFRelease(frame);
  }
  CGPathRelease(path);
  CFRelease(framesetter);
}

}  // namespace

@interface RubyView : NSView
- (void)setVerticalWriting:(BOOL)verticalWriting;
- (void)setRubyText:(NSAttributedString *)text normalColor:(NSColor *)normalColor;
- (void)setFixedLayoutBoundsWithWidth:(CGFloat)width height:(CGFloat)height;
- (void)setBackgroundColor:(NSColor *)backgroundColor
               borderColor:(NSColor *)borderColor
              cornerRadius:(CGFloat)cornerRadius
         horizontalPadding:(CGFloat)horizontalPadding
           verticalPadding:(CGFloat)verticalPadding;
- (NSSize)preferredSize;
// Panel mode (horizontal only): the reading is drawn from the leading edge,
// |detail| (may be nil) on a line below it, |trailingReserve| points are kept
// free at the end of the first line and the view is at least |minimumWidth|
// wide. A plain ruby window turns it off with setPanel:NO ...
- (void)setPanel:(BOOL)panel
            detail:(NSAttributedString *)detail
   trailingReserve:(CGFloat)trailingReserve
      minimumWidth:(CGFloat)minimumWidth;
// The edge that touches the suggestions of the panel: 0 none, 1 bottom,
// 2 top. That edge has square corners and no border line.
- (void)setJoinEdge:(int)joinEdge;
// Panel mode: |height| points of the view, below the reading or above it,
// belong to a subview (the suggestions); the reading is drawn in the rest.
- (void)setAttachedHeight:(CGFloat)height below:(BOOL)below;
// Panel mode with no reading row: the view only holds the attached view.
- (void)setReadingHidden:(BOOL)hidden;
- (BOOL)readingHidden;
// Distance from the top of the view to the middle of the reading line.
@end

namespace {
constexpr CGFloat kPanelDetailGap = 2.0;
// The reading outside the segment being converted.
constexpr CGFloat kDimmedReadingAlpha = 0.55;
// The band behind that segment's reading: a little wider than the text and
// rounded like the selected candidate. The text itself does not move.
constexpr CGFloat kReadingFocusInset = 3.0;
constexpr CGFloat kReadingFocusRadius = 5.0;
// The lines between the segments of the reading being converted: the gap
// before a segment (in ems of the reading), the line in it and its ink.
constexpr CGFloat kReadingDividerGap = 0.75;
constexpr CGFloat kReadingDividerWidth = 1.0;
constexpr CGFloat kReadingDividerHeight = 0.6;
constexpr CGFloat kReadingDividerAlpha = 0.3;

// The bands behind the reading of the segment being converted
// (kReadingFocusAttributeName) and behind the corrected kana
// (kReadingCorrectionAttributeName), and the lines between the segments
// (kReadingDividerAttributeName). The reading is one line here; when it wraps
// onto more lines, none is drawn rather than one in the wrong place.
void DrawBands(NSAttributedString *text, NSRect rect) {
  const CGFloat line_height =
      text.length ? [text attributedSubstringFromRange:NSMakeRange(0, 1)].size.height : 0;
  if (line_height <= 0 || NSHeight(rect) > line_height * 1.5) return;
  // Measured as the text is drawn. The start of a character is counted with
  // the character itself, so that the gap before it (kerning after the
  // character before) is in whether or not a measure counts trailing kerning.
  const auto width = [&](NSRange range) {
    return [text attributedSubstringFromRange:range].size.width;
  };
  const auto x = [&](NSUInteger index) {
    if (index == 0) return CGFloat(0);
    if (index >= text.length) return width(NSMakeRange(0, text.length));
    const NSRange next = [text.string rangeOfComposedCharacterSequenceAtIndex:index];
    return width(NSMakeRange(0, NSMaxRange(next))) - width(next);
  };
  // The gap after a range belongs to the next segment, not to the band.
  const auto end = [&](NSUInteger index) {
    NSNumber *kern = index ? [text attribute:NSKernAttributeName
                                     atIndex:index - 1
                              effectiveRange:nullptr]
                           : nil;
    return x(index) - kern.doubleValue;
  };
  for (NSString *name : {mozc::renderer::mac::kReadingFocusAttributeName,
                         mozc::renderer::mac::kReadingCorrectionAttributeName}) {
    [text enumerateAttribute:name
                     inRange:NSMakeRange(0, text.length)
                     options:0
                  usingBlock:^(id color, NSRange range, BOOL *) {
                    if (![color isKindOfClass:NSColor.class]) return;
                    const CGFloat start = x(range.location);
                    const CGFloat span = end(NSMaxRange(range)) - start;
                    const NSRect band =
                        NSMakeRect(NSMinX(rect) + start - kReadingFocusInset, NSMinY(rect),
                                   span + 2 * kReadingFocusInset, NSHeight(rect));
                    [(NSColor *)color setFill];
                    [[NSBezierPath bezierPathWithRoundedRect:band
                                                     xRadius:kReadingFocusRadius
                                                     yRadius:kReadingFocusRadius] fill];
                  }];
  }
  // A thin line in the middle of the gap before a segment, shorter than the
  // kana so that it reads as a mark between them. Next to a band, in the
  // middle of what the band leaves of the gap, so that the two do not touch.
  const auto banded = [&](NSUInteger index) {
    return [text attribute:mozc::renderer::mac::kReadingFocusAttributeName
                   atIndex:index
            effectiveRange:nullptr] != nil;
  };
  [text enumerateAttribute:mozc::renderer::mac::kReadingDividerAttributeName
                   inRange:NSMakeRange(0, text.length)
                   options:0
                usingBlock:^(id color, NSRange range, BOOL *) {
                  if (![color isKindOfClass:NSColor.class] || range.location == 0) return;
                  const CGFloat left = end(range.location) +
                                       (banded(range.location - 1) ? kReadingFocusInset : 0);
                  const CGFloat right =
                      x(range.location) - (banded(range.location) ? kReadingFocusInset : 0);
                  const CGFloat middle = (left + right) / 2;
                  const CGFloat height = std::round(NSHeight(rect) * kReadingDividerHeight);
                  const NSRect mark = NSMakeRect(
                      std::round(NSMinX(rect) + middle - kReadingDividerWidth / 2),
                      std::round(NSMidY(rect) - height / 2), kReadingDividerWidth, height);
                  [(NSColor *)color setFill];
                  NSRectFillUsingOperation(mark, NSCompositingOperationSourceOver);
                }];
}

// A rounded rectangle whose |join| edge (1 bottom, 2 top) is square. With
// |close| false the joined edge is left out, for drawing the border.
NSBezierPath *PanelPath(NSRect r, CGFloat radius, int join, bool close) {
  const CGFloat top_radius = join == 2 ? 0 : radius;
  const CGFloat bottom_radius = join == 1 ? 0 : radius;
  NSBezierPath *path = [NSBezierPath bezierPath];
  const NSPoint bottom_left = NSMakePoint(NSMinX(r), NSMinY(r));
  const NSPoint bottom_right = NSMakePoint(NSMaxX(r), NSMinY(r));
  const NSPoint top_right = NSMakePoint(NSMaxX(r), NSMaxY(r));
  const NSPoint top_left = NSMakePoint(NSMinX(r), NSMaxY(r));
  // Start on the joined edge so that an open path leaves exactly that edge out.
  if (join == 2) {
    [path moveToPoint:top_left];
    [path appendBezierPathWithArcFromPoint:bottom_left toPoint:bottom_right radius:bottom_radius];
    [path appendBezierPathWithArcFromPoint:bottom_right toPoint:top_right radius:bottom_radius];
    [path lineToPoint:top_right];
    if (close) [path closePath];
    return path;
  }
  [path moveToPoint:NSMakePoint(NSMaxX(r), NSMinY(r) + bottom_radius)];
  [path appendBezierPathWithArcFromPoint:top_right toPoint:top_left radius:top_radius];
  [path appendBezierPathWithArcFromPoint:top_left toPoint:bottom_left radius:top_radius];
  [path appendBezierPathWithArcFromPoint:bottom_left toPoint:bottom_right radius:bottom_radius];
  if (join == 1) {
    [path lineToPoint:bottom_right];
    if (!close) {
      // Leave the bottom edge out: redraw without it.
      NSBezierPath *open = [NSBezierPath bezierPath];
      [open moveToPoint:bottom_left];
      [open appendBezierPathWithArcFromPoint:top_left toPoint:top_right radius:top_radius];
      [open appendBezierPathWithArcFromPoint:top_right toPoint:bottom_right radius:top_radius];
      [open lineToPoint:bottom_right];
      return open;
    }
  } else {
    [path appendBezierPathWithArcFromPoint:bottom_right toPoint:top_right radius:bottom_radius];
  }
  [path closePath];
  return path;
}
}  // namespace

@implementation RubyView {
  NSAttributedString *text_;
  NSColor *backgroundColor_;
  NSColor *borderColor_;
  CGFloat cornerRadius_;
  CGFloat horizontalPadding_;
  CGFloat verticalPadding_;
  BOOL verticalWriting_;
  VerticalRubyMetrics verticalMetrics_;
  CGFloat maximumWidth_;
  CGFloat maximumHeight_;
  NSSize horizontalTextSize_;
  BOOL panel_;
  NSAttributedString *detail_;
  NSSize detailSize_;
  CGFloat trailingReserve_;
  CGFloat minimumWidth_;
  int joinEdge_;
  // Height of the view held under (or over) the reading, see
  // RubyWindow::AttachView.
  CGFloat attachedHeight_;
  BOOL attachedBelow_;
  BOOL readingHidden_;
}

- (instancetype)initWithFrame:(NSRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    text_ = [[NSAttributedString alloc] initWithString:@""];
    backgroundColor_ = [NSColor colorWithCalibratedWhite:0.10 alpha:1.0];
    borderColor_ = NSColor.clearColor;
    cornerRadius_ = 5.0;
    horizontalPadding_ = 7.0;
    verticalPadding_ = 6.0;
    verticalWriting_ = NO;
    verticalMetrics_ = VerticalRubyMetrics();
    maximumWidth_ = 0.0;
    maximumHeight_ = 0.0;
    horizontalTextSize_ = NSZeroSize;
    panel_ = NO;
    detail_ = nil;
    detailSize_ = NSZeroSize;
    trailingReserve_ = 0.0;
    minimumWidth_ = 0.0;
    joinEdge_ = 0;
    attachedHeight_ = 0.0;
    attachedBelow_ = YES;
    readingHidden_ = NO;
    [self setWantsLayer:YES];
  }
  return self;
}

- (void)setVerticalWriting:(BOOL)verticalWriting {
  verticalWriting_ = verticalWriting;
}

- (void)setFixedLayoutBoundsWithWidth:(CGFloat)width height:(CGFloat)height {
  maximumWidth_ = std::max<CGFloat>(0.0, width);
  maximumHeight_ = std::max<CGFloat>(0.0, height);
}

- (void)setRubyText:(NSAttributedString *)text normalColor:(NSColor *)normalColor {
  NSAttributedString *source = text;
  if (source == nil) {
    source = [[NSAttributedString alloc] initWithString:@""];
  }
  if (verticalWriting_) {
    text_ = [MakeVerticalAttributedString(source) copy];
    verticalMetrics_ = MeasureVerticalAttributedString(text_);
    horizontalTextSize_ = NSZeroSize;
  } else {
    if (maximumWidth_ > 0.0 && [source length] > 0) {
      NSMutableAttributedString *styled =
          [[NSMutableAttributedString alloc] initWithAttributedString:source];
      NSMutableParagraphStyle *paragraph =
          [[NSMutableParagraphStyle alloc] init];
      [paragraph setAlignment:NSTextAlignmentCenter];
      [paragraph setLineBreakMode:NSLineBreakByCharWrapping];
      [styled addAttribute:NSParagraphStyleAttributeName value:paragraph
                    range:NSMakeRange(0, [styled length])];
      source = styled;
    }
    text_ = [source copy];
    verticalMetrics_ = VerticalRubyMetrics();
  }

  const NSStringDrawingOptions drawing_options =
      NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading;
  const CGFloat content_width =
      std::max<CGFloat>(1.0, maximumWidth_ - 2.0 * horizontalPadding_);
  auto measure_horizontal = [&](NSAttributedString *candidate) -> NSSize {
    const NSSize natural = [candidate size];
    if (maximumWidth_ <= 0.0) {
      return natural;
    }
    const CGFloat width = std::max<CGFloat>(
        1.0, std::min<CGFloat>(natural.width, content_width));
    const NSRect box = [candidate boundingRectWithSize:
        NSMakeSize(width, CGFLOAT_MAX)
        options:drawing_options context:nil];
    return NSMakeSize(std::ceil(width),
                      std::ceil(std::max<CGFloat>(natural.height,
                                               NSHeight(box))));
  };

  if (!verticalWriting_) {
    horizontalTextSize_ = measure_horizontal(text_);
  }
  // On long compositions, preserve the most recent complete grapheme
  // clusters. Foundation's composed-character API handles ZWJ sequences,
  // combining marks, surrogate pairs, and other UAX #29 clusters.
  const CGFloat available_height =
      maximumHeight_ - 2.0 * verticalPadding_;
  if (maximumHeight_ > 0.0 && available_height > 0.0 &&
      [text_ length] > 0) {
    const CGFloat original_height = verticalWriting_
        ? verticalMetrics_.frame_height * VerticalRubyContentScale(
              verticalMetrics_, maximumWidth_, horizontalPadding_)
        : horizontalTextSize_.height;
    if (original_height > available_height) {
      NSAttributedString *complete = text_;
      NSMutableDictionary *attributes = [[complete attributesAtIndex:0
                                                      effectiveRange:nullptr] mutableCopy];
      attributes[NSForegroundColorAttributeName] = normalColor;
      [attributes removeObjectsForKeys:@[
        mozc::renderer::mac::kReadingCorrectionAttributeName,
        mozc::renderer::mac::kReadingFocusAttributeName,
        mozc::renderer::mac::kReadingDividerAttributeName, NSKernAttributeName
      ]];
      if (verticalWriting_) {
        NSColor *rgb = [normalColor colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
        attributes[(__bridge id)kCTForegroundColorAttributeName] = (__bridge id)rgb.CGColor;
      }
      NSAttributedString *ellipsis = [[NSAttributedString alloc] initWithString:@"…"
                                                                     attributes:attributes];
      const std::vector<NSUInteger> starts =
          ComposedCharacterStarts([complete string]);
      size_t low = 1;
      size_t high = starts.size() - 1;
      while (low < high) {
        const size_t mid = low + (high - low) / 2;
        NSAttributedString *candidate =
            SuffixByComposedCharacterRange(complete, starts[mid], ellipsis);
        CGFloat height = 0.0;
        if (verticalWriting_) {
          const VerticalRubyMetrics candidate_metrics =
              MeasureVerticalAttributedString(candidate);
          height = candidate_metrics.frame_height * VerticalRubyContentScale(
              candidate_metrics, maximumWidth_, horizontalPadding_);
        } else {
          height = measure_horizontal(candidate).height;
        }
        if (height <= available_height) {
          high = mid;
        } else {
          low = mid + 1;
        }
      }
      text_ = [SuffixByComposedCharacterRange(complete, starts[low], ellipsis) copy];
      if (verticalWriting_) {
        verticalMetrics_ = MeasureVerticalAttributedString(text_);
      } else {
        horizontalTextSize_ = measure_horizontal(text_);
      }
    }
  }
  [self setNeedsDisplay:YES];
}

- (void)setBackgroundColor:(NSColor *)backgroundColor
               borderColor:(NSColor *)borderColor
              cornerRadius:(CGFloat)cornerRadius
         horizontalPadding:(CGFloat)horizontalPadding
           verticalPadding:(CGFloat)verticalPadding {
  backgroundColor_ = backgroundColor;
  borderColor_ = borderColor;
  cornerRadius_ = std::max<CGFloat>(0.0, cornerRadius);
  horizontalPadding_ = std::max<CGFloat>(0.0, horizontalPadding);
  verticalPadding_ = std::max<CGFloat>(0.0, verticalPadding);
  [self setNeedsDisplay:YES];
}

- (void)setPanel:(BOOL)panel
            detail:(NSAttributedString *)detail
   trailingReserve:(CGFloat)trailingReserve
      minimumWidth:(CGFloat)minimumWidth {
  panel_ = panel && !verticalWriting_;
  detail_ = panel_ && detail.length ? [detail copy] : nil;
  detailSize_ = detail_ ? [detail_ size] : NSZeroSize;
  trailingReserve_ = panel_ ? std::max<CGFloat>(0.0, trailingReserve) : 0.0;
  minimumWidth_ = panel_ ? std::max<CGFloat>(0.0, minimumWidth) : 0.0;
  if (!panel_) joinEdge_ = 0;
  readingHidden_ = NO;
  [self setNeedsDisplay:YES];
}

- (void)setJoinEdge:(int)joinEdge {
  joinEdge_ = panel_ ? joinEdge : 0;
  [self setNeedsDisplay:YES];
}

- (void)setAttachedHeight:(CGFloat)height below:(BOOL)below {
  attachedHeight_ = panel_ ? std::max<CGFloat>(0.0, height) : 0.0;
  attachedBelow_ = below;
  [self setNeedsDisplay:YES];
}

- (void)setReadingHidden:(BOOL)hidden {
  readingHidden_ = panel_ && hidden;
  [self setNeedsDisplay:YES];
}

- (BOOL)readingHidden {
  return readingHidden_;
}

// The part of the view the reading takes; the rest holds the attached view.
- (NSRect)readingBounds {
  NSRect bounds = self.bounds;
  if (attachedHeight_ <= 0.0) return bounds;
  bounds.size.height = std::max<CGFloat>(0.0, NSHeight(bounds) - attachedHeight_);
  if (attachedBelow_) bounds.origin.y += attachedHeight_;
  return bounds;
}

- (CGFloat)verticalContentScale {
  if (!verticalWriting_) {
    return 1.0;
  }
  return VerticalRubyContentScale(
      verticalMetrics_, maximumWidth_, horizontalPadding_);
}

- (NSSize)preferredSize {
  const CGFloat vertical_scale = [self verticalContentScale];
  const NSSize content = verticalWriting_
      ? NSMakeSize(verticalMetrics_.visual_width * vertical_scale,
                   verticalMetrics_.frame_height * vertical_scale)
      : horizontalTextSize_;
  CGFloat width = std::ceil(content.width + horizontalPadding_ * 2.0);
  CGFloat height = std::ceil(content.height + verticalPadding_ * 2.0);
  if (panel_) {
    width = std::ceil(std::max(content.width, detailSize_.width) + trailingReserve_ +
                      horizontalPadding_ * 2.0);
    width = std::max(width, std::ceil(minimumWidth_));
    if (detail_) height = std::ceil(height + kPanelDetailGap + detailSize_.height);
  }
  if (maximumWidth_ > 0.0) {
    width = std::min(width, maximumWidth_);
  }
  if (maximumHeight_ > 0.0) {
    height = std::min(height, maximumHeight_);
  }
  return NSMakeSize(std::max<CGFloat>(1.0, width),
                    std::max<CGFloat>(1.0, height));
}

- (void)drawRect:(NSRect)dirtyRect {
  [super drawRect:dirtyRect];
  NSRectFillUsingOperation(self.bounds, NSCompositingOperationClear);
  // Only the attached suggestions or candidates are shown.
  if (readingHidden_) return;

  const NSRect readingBounds = [self readingBounds];
  const NSRect pathBounds = NSInsetRect(readingBounds, 0.5, 0.5);
  const CGFloat maximumRadius =
      std::max<CGFloat>(
          0.0,
          std::min(NSWidth(pathBounds), NSHeight(pathBounds)) / 2.0);
  const CGFloat effectiveRadius =
      std::min(cornerRadius_, maximumRadius);

  NSBezierPath *background =
      joinEdge_ != 0 ? PanelPath(pathBounds, effectiveRadius, joinEdge_, true)
                     : [NSBezierPath bezierPathWithRoundedRect:pathBounds
                                                       xRadius:effectiveRadius
                                                       yRadius:effectiveRadius];

  [backgroundColor_ setFill];
  [background fill];

  if (borderColor_ != nil) {
    NSBezierPath *border =
        joinEdge_ != 0 ? PanelPath(pathBounds, effectiveRadius, joinEdge_, false) : background;
    [borderColor_ setStroke];
    [border setLineWidth:1.0];
    [border stroke];
  }

  if (verticalWriting_) {
    const CGFloat scale = [self verticalContentScale];
    if (scale < 1.0) {
      // Scale glyphs only; retain the unscaled pill and its padding.
      CGContextRef context = [[NSGraphicsContext currentContext] CGContext];
      if (context != nullptr) {
        CGContextSaveGState(context);
        CGContextTranslateCTM(
            context, NSMidX(self.bounds), verticalPadding_);
        CGContextScaleCTM(context, scale, scale);
        const NSRect original_rect = NSMakeRect(
            -verticalMetrics_.visual_width / 2.0, 0.0,
            verticalMetrics_.visual_width, verticalMetrics_.frame_height);
        DrawVerticalAttributedString(
            text_, original_rect, verticalMetrics_.frame_width);
        CGContextRestoreGState(context);
      }
    } else {
      const NSRect textRect =
          NSMakeRect(
              (NSWidth(self.bounds) - verticalMetrics_.visual_width) / 2.0,
              verticalPadding_,
              verticalMetrics_.visual_width,
              verticalMetrics_.frame_height);
      DrawVerticalAttributedString(
          text_, textRect, verticalMetrics_.frame_width);
    }
    return;
  }

  const NSSize textSize = horizontalTextSize_;
  if (panel_) {
    const NSRect readingRect =
        NSMakeRect(horizontalPadding_, NSMaxY(readingBounds) - verticalPadding_ - textSize.height,
                   textSize.width, textSize.height);
    DrawBands(text_, readingRect);
    [text_ drawInRect:readingRect];
    if (detail_) {
      const NSRect detailRect = NSMakeRect(horizontalPadding_, NSMinY(readingBounds) + verticalPadding_,
                                           detailSize_.width, detailSize_.height);
      DrawBands(detail_, detailRect);
      [detail_ drawInRect:detailRect];
    }
    return;
  }
  const NSRect textRect =
      NSMakeRect((NSWidth(self.bounds) - textSize.width) / 2.0,
                 (NSHeight(self.bounds) - textSize.height) / 2.0,
                 textSize.width,
                 textSize.height);
  DrawBands(text_, textRect);
  if (maximumWidth_ > 0.0) {
    [text_ drawWithRect:textRect
               options:NSStringDrawingUsesLineFragmentOrigin |
                       NSStringDrawingUsesFontLeading
               context:nil];
  } else {
    [text_ drawInRect:textRect];
  }
}
@end

namespace mozc {
namespace renderer {
namespace mac {

RubyWindow::RubyWindow() = default;

RubyWindow::~RubyWindow() = default;

void RubyWindow::SetWritingDirection(
    WritingDirection writing_direction) {
  writing_direction_ = writing_direction;
}

bool RubyWindow::Update(const LiveReading &reading,
                        const RendererStyleHandler::RubyWindowStyle &appearance) {
  if (reading.text.empty()) {
    return false;
  }

  if (!window_) {
    InitWindow();
  }

  // The suggestions are attached again after each update of the panel.
  DetachView();
  const auto layout =
      LayoutRubyContent(view_, reading.text, appearance, IsVerticalWriting(writing_direction_),
                        0, 0, reading.highlights,
                        reading.focus, reading.boundaries);
  text_top_offset_ = layout.text_top_offset;
  composition_gap_ = layout.composition_gap;
  if (panel_) {
    const NSSize size = SetRubyPanel(view_, appearance, panel_detail_, panel_trailing_reserve_,
                                     panel_minimum_width_);
    ResizeWindow(size.width, size.height);
  } else {
    [(RubyView *)view_ setPanel:NO detail:nil trailingReserve:0 minimumWidth:0];
    ResizeWindow(layout.body.size.width, layout.body.size.height);
  }
  SetWindowEffects(layout.body.opacity, layout.body.corner_radius, layout.body.shadow);
  return true;
}

NSSize SetRubyPanel(NSView *view, const RendererStyleHandler::RubyWindowStyle &appearance,
                    NSAttributedString *detail, CGFloat trailing_reserve,
                    CGFloat minimum_width) {
  RubyView *ruby_view = (RubyView *)view;
  NSAttributedString *label = nil;
  if (detail.length) {
    NSColor *normal = ToNSColor(appearance.text_color);
    label = CorrectionDetailLabel(detail, RubyFont(appearance), normal,
                                  [normal colorWithAlphaComponent:0.65],
                                  CorrectedBandColor(ToNSColor(appearance.background_color)));
  }
  [ruby_view setPanel:YES detail:label trailingReserve:trailing_reserve minimumWidth:minimum_width];
  const NSSize size = [ruby_view preferredSize];
  return NSMakeSize(std::ceil(size.width), std::ceil(size.height));
}

NSSize AttachToRubyPanel(NSView *view, NSView *list, NSSize size, bool below) {
  RubyView *ruby_view = (RubyView *)view;
  const CGFloat height = std::ceil(size.height);
  const NSSize reading = [ruby_view readingHidden] ? NSZeroSize : [ruby_view preferredSize];
  const CGFloat width = std::ceil(std::max(reading.width, size.width));
  const CGFloat reading_height = std::ceil(reading.height);
  [ruby_view setFrameSize:NSMakeSize(width, reading_height + height)];
  [list removeFromSuperview];
  [list setAutoresizingMask:NSViewNotSizable];
  [list setFrame:NSMakeRect(0, below ? 0 : reading_height, width, height)];
  [ruby_view setAttachedHeight:height below:below];
  [ruby_view addSubview:list];
  return NSMakeSize(width, reading_height + height);
}

void DetachFromRubyPanel(NSView *view, NSView *list) {
  if (list.superview == view) [list removeFromSuperview];
  [(RubyView *)view setAttachedHeight:0 below:YES];
}

void SetRubyPanelJoinEdge(NSView *view, int join_edge) { [(RubyView *)view setJoinEdge:join_edge]; }

CGFloat PanelLeadingInset(const RendererStyleHandler::RubyWindowStyle &appearance) {
  return ScaleWindowsRubySpacingToCocoaPoints(appearance.horizontal_padding,
                                              appearance.size_percent);
}

NSFont *RubyFont(const RendererStyleHandler::RubyWindowStyle &appearance) {
  RendererStyle::TextStyle text_style;
  text_style.set_font_size(ScaleFontSize(appearance.size_percent));
  text_style.set_font_weight(appearance.font_weight);
  if (!appearance.font_name.empty()) {
    text_style.set_font_name(appearance.font_name);
  }
  return MacViewUtil::ToNSFont(text_style);
}

void DrawReadingBands(NSAttributedString *text, NSRect rect) { DrawBands(text, rect); }

NSColor *CorrectedBandColor(NSColor *background) {
  NSColor *srgb = [background colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
  const auto linear = [](CGFloat component) {
    return component <= 0.04045 ? component / 12.92 : std::pow((component + 0.055) / 1.055, 2.4);
  };
  const CGFloat luminance = 0.2126 * linear(srgb.redComponent) +
                            0.7152 * linear(srgb.greenComponent) +
                            0.0722 * linear(srgb.blueComponent);
  // The blue of the selected candidate. On a dark panel that blue is too
  // close to the panel for two kana, so a deeper one of the same hue.
  if (luminance < 0.18) {
    return [NSColor colorWithSRGBRed:0x2c / 255.0 green:0x4a / 255.0 blue:0x6e / 255.0 alpha:1];
  }
  RendererStyle style;
  if (!RendererStyleHandler::GetRendererStyleForWindowType(
          RendererStyleHandler::RendererStyleType::kCandidate, &style)) {
    RendererStyleHandler::GetDefaultRendererStyle(&style);
  }
  return MacViewUtil::ToNSColor(style.focused_background_color());
}

NSColor *CorrectionBandColor(NSColor *background) {
  NSColor *srgb = [background colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
  const auto linear = [](CGFloat component) {
    return component <= 0.04045 ? component / 12.92 : std::pow((component + 0.055) / 1.055, 2.4);
  };
  const CGFloat luminance = 0.2126 * linear(srgb.redComponent) +
                            0.7152 * linear(srgb.greenComponent) +
                            0.0722 * linear(srgb.blueComponent);
  // The light theme's pale red, or the dark theme's deep one: the kana keep
  // the panel's ink on either.
  const auto rgb = [](int r, int g, int b) {
    return [NSColor colorWithSRGBRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:1];
  };
  return luminance < 0.18 ? rgb(0x6e, 0x2b, 0x32) : rgb(0xff, 0xd5, 0xd1);
}

NSColor *CorrectionTextColor(NSColor *background) {
  NSColor *srgb = [background colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
  const auto linear = [](CGFloat component) {
    return component <= 0.04045 ? component / 12.92 : std::pow((component + 0.055) / 1.055, 2.4);
  };
  const CGFloat luminance = 0.2126 * linear(srgb.redComponent) +
                            0.7152 * linear(srgb.greenComponent) +
                            0.0722 * linear(srgb.blueComponent);
  // Start with burnt or bright orange. On mid-tone backgrounds use a deeper
  // or paler shade until the small text reaches a 4.5:1 contrast ratio.
  const bool dark = luminance < 0.18;
  for (CGFloat mix : {0.0, 0.4, 0.7, 0.92, 0.99}) {
    const auto shade = [dark, mix](CGFloat channel) {
      return channel * (1 - mix) + (dark ? mix : 0);
    };
    const CGFloat r = shade(dark ? 1.0 : 0.70);
    const CGFloat g = shade(dark ? 0.66 : 0.27);
    const CGFloat b = shade(dark ? 0.36 : 0.0);
    const CGFloat ink = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b);
    if (std::max(ink, luminance) + 0.05 >= 4.5 * (std::min(ink, luminance) + 0.05)) {
      return [NSColor colorWithSRGBRed:r green:g blue:b alpha:1];
    }
  }
  return dark ? NSColor.whiteColor : NSColor.blackColor;
}

RubyContentLayout LayoutRubyContent(NSView *view, const std::string &reading,
                                    const RendererStyleHandler::RubyWindowStyle &appearance,
                                    bool vertical_writing, int maximum_width, int maximum_height,
                                    const std::vector<NSRange> &highlights, NSRange focus,
                                    const std::vector<NSUInteger> &boundaries) {
  RubyView *ruby_view = (RubyView *)view;
  [ruby_view setVerticalWriting:vertical_writing];

  const CGFloat horizontal_padding =
      vertical_writing
          ? ScaleMetric(
                appearance.vertical_padding,
                appearance.size_percent)
          : ScaleWindowsRubySpacingToCocoaPoints(
                appearance.horizontal_padding,
                appearance.size_percent);
  const CGFloat vertical_padding =
      vertical_writing
          ? ScaleWindowsRubySpacingToCocoaPoints(
                appearance.horizontal_padding,
                appearance.size_percent)
          : ScaleMetric(
                appearance.vertical_padding,
                appearance.size_percent);

  const CGFloat corner_radius =
      ScaleMetric(appearance.corner_radius, appearance.size_percent);
  NSColor *background = ToNSColor(appearance.background_color);
  [ruby_view setBackgroundColor:background
                    borderColor:ToNSColor(appearance.border_color)
                   cornerRadius:corner_radius
              horizontalPadding:horizontal_padding
                verticalPadding:vertical_padding];
  [ruby_view setFixedLayoutBoundsWithWidth:maximum_width
                                   height:maximum_height];

  NSColor *normalColor = ToNSColor(appearance.text_color);
  NSAttributedString *text =
      [[NSAttributedString alloc] initWithString:[NSString stringWithUTF8String:reading.c_str()]
                                      attributes:@{
                                        NSFontAttributeName : RubyFont(appearance),
                                        NSForegroundColorAttributeName : normalColor
                                      }];
  if (!highlights.empty()) {
    NSMutableAttributedString *marked = [text mutableCopy];
    NSColor *accent = CorrectionTextColor(background);
    for (NSRange range : highlights) {
      if (range.location <= marked.length && range.length <= marked.length - range.location) {
        if (vertical_writing) {
          // Core Text draws vertical ruby and has no band.
          [marked addAttribute:NSForegroundColorAttributeName value:accent range:range];
        } else {
          // A light red band behind the mistyped kana: a shape as well as a
          // color, and the kana stay in the normal ink.
          [marked addAttribute:kReadingCorrectionAttributeName
                         value:CorrectionBandColor(background)
                         range:range];
        }
      }
    }
    text = marked;
  }
  if (focus.location != NSNotFound && focus.length != 0 &&
      focus.location <= text.length && focus.length <= text.length - focus.location) {
    // The reading the candidates are for sits on the color of the selected
    // candidate, so the two read as one; the rest of the reading steps back.
    RendererStyle candidate_style;
    if (!RendererStyleHandler::GetRendererStyleForWindowType(
            RendererStyleHandler::RendererStyleType::kCandidate, &candidate_style)) {
      RendererStyleHandler::GetDefaultRendererStyle(&candidate_style);
    }
    NSMutableAttributedString *focused = [text mutableCopy];
    [focused addAttribute:NSForegroundColorAttributeName
                    value:[normalColor colorWithAlphaComponent:kDimmedReadingAlpha]
                    range:NSMakeRange(0, focused.length)];
    [focused addAttributes:@{
      NSForegroundColorAttributeName : normalColor,
      kReadingFocusAttributeName :
          MacViewUtil::ToNSColor(candidate_style.focused_background_color())
    }
                     range:focus];
    text = focused;
  }
  if (!vertical_writing && !boundaries.empty()) {
    // A gap before each segment with a thin line in it (see DrawBands). The
    // gap is kerning after the last character of the segment before.
    NSMutableAttributedString *divided = [text mutableCopy];
    const CGFloat gap = std::round(RubyFont(appearance).pointSize * kReadingDividerGap);
    NSColor *line = [normalColor colorWithAlphaComponent:kReadingDividerAlpha];
    for (const NSUInteger boundary : boundaries) {
      if (boundary == 0 || boundary >= divided.length) continue;
      const NSRange before = [divided.string rangeOfComposedCharacterSequenceAtIndex:boundary - 1];
      const NSRange after = [divided.string rangeOfComposedCharacterSequenceAtIndex:boundary];
      if (NSMaxRange(before) != boundary || after.location != boundary) continue;
      [divided addAttribute:NSKernAttributeName value:@(gap) range:before];
      [divided addAttribute:kReadingDividerAttributeName value:line range:after];
    }
    text = divided;
  }
  [ruby_view setRubyText:text normalColor:normalColor];

  const int text_top_offset =
      vertical_writing
          ? static_cast<int32_t>(ceil(vertical_padding))
          : 0;

  const int composition_gap = static_cast<int32_t>(
      ScaleMetric(
          appearance.composition_gap,
          appearance.size_percent));

  const NSSize size = [ruby_view preferredSize];
  return {{{ceil(size.width), ceil(size.height)}, corner_radius, appearance.opacity_percent,
           appearance.shadow}, composition_gap, text_top_offset};
}

void RubyWindow::SetPanel(NSAttributedString *detail, CGFloat trailing_reserve,
                          CGFloat minimum_width) {
  panel_ = true;
  panel_detail_ = detail;
  panel_trailing_reserve_ = trailing_reserve;
  panel_minimum_width_ = minimum_width;
}

void RubyWindow::ClearPanel() {
  DetachView();
  panel_ = false;
  panel_detail_ = nil;
  panel_trailing_reserve_ = 0;
  panel_minimum_width_ = 0;
}

void RubyWindow::AttachView(NSView *view, NSSize size, bool below) {
  DetachView();
  const CGFloat height = std::ceil(size.height);
  if (!panel_ || view == nil || view_ == nil || !window_ || height <= 0) return;
  // The window (and so its view) grows by the suggestions' height; the reading keeps its
  // part and the suggestions take the rest, so the two are one window.
  const NSSize whole = AttachToRubyPanel(view_, view, size, below);
  ResizeWindow(whole.width, whole.height);
  attached_view_ = view;
  // The suggestions can be clicked, as in their own window.
  [window_ setIgnoresMouseEvents:NO];
}

void RubyWindow::ShowListOnly(const RendererStyleHandler::RubyWindowStyle &appearance,
                              uint32_t opacity_percent, CGFloat corner_radius,
                              const RendererStyleHandler::WindowShadowStyle &shadow) {
  if (!window_) InitWindow();
  DetachView();
  panel_ = true;
  panel_detail_ = nil;
  panel_trailing_reserve_ = 0;
  panel_minimum_width_ = 0;
  RubyView *ruby_view = (RubyView *)view_;
  [ruby_view setPanel:YES detail:nil trailingReserve:0 minimumWidth:0];
  [ruby_view setReadingHidden:YES];
  [ruby_view setJoinEdge:0];
  // The same distance from the composition as the panel with a reading.
  composition_gap_ =
      static_cast<int32_t>(ScaleMetric(appearance.composition_gap, appearance.size_percent));
  SetWindowEffects(opacity_percent, corner_radius, shadow);
}

void RubyWindow::DetachView() {
  if (view_ != nil) DetachFromRubyPanel(view_, attached_view_);
  attached_view_ = nil;
  if (window_) [window_ setIgnoresMouseEvents:YES];
}

void RubyWindow::SetJoinEdge(int join_edge) {
  if (view_ != nil) [(RubyView *)view_ setJoinEdge:join_edge];
}

int32_t RubyWindow::GetCompositionGap() const {
  return composition_gap_;
}

int32_t RubyWindow::GetTextTopOffset() const {
  return text_top_offset_;
}

void RubyWindow::InitWindow() {
  RendererBaseWindow::InitWindow();
  [window_ setOpaque:NO];
  [window_ setHasShadow:NO];
  [window_ setBackgroundColor:NSColor.clearColor];
  [window_ setIgnoresMouseEvents:YES];
}

void RubyWindow::ResetView() { view_ = CreateRubyView(); }

NSView *CreateRubyView() {
  return [[RubyView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
}

}  // namespace mac
}  // namespace renderer
}  // namespace mozc
