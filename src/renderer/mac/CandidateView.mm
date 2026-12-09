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

#import "renderer/mac/CandidateView.h"

#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <optional>
#include <set>
#include <string>
#include <vector>

#include "absl/log/log.h"
#include "absl/strings/str_format.h"
#include "client/client_interface.h"
#include "protocol/commands.pb.h"
#include "protocol/renderer_style.pb.h"
#include "renderer/mac/mac_candidate_interaction.h"
#include "renderer/mac/mac_vertical_candidate_layout.h"
#include "renderer/mac/mac_view_util.h"
#include "renderer/renderer_style_handler.h"
#include "renderer/table_layout.h"

using mozc::client::SendCommandInterface;
using mozc::commands::CandidateWindow;
using mozc::commands::Output;
using mozc::commands::SessionCommand;
using mozc::renderer::RendererStyleHandler;
using mozc::renderer::ColumnType;
using mozc::renderer::kColumnShortcut;
using mozc::renderer::kColumnGap1;
using mozc::renderer::kColumnCandidate;
using mozc::renderer::kColumnDescription;
using mozc::renderer::kNumberOfColumns;
using mozc::renderer::TableLayout;
using mozc::renderer::mac::ContainsPassiveSuggestionCandidateIdentity;
using mozc::renderer::mac::GetPassiveSuggestionCandidateIdentity;
using mozc::renderer::mac::IsPassiveSuggestionCandidateWindow;
using mozc::renderer::mac::MacVerticalCandidateLayout;
using mozc::renderer::mac::PassiveSuggestionCandidateIdentity;
using mozc::renderer::mac::MacViewUtil;
using mozc::renderer::mac::WritingDirection;

namespace {

// A reading correction offered among the candidates comes as the prefix
// "→ " and the description "<もしかして: ふんいき>" (or "<もしかして>").
bool IsDidYouMean(const std::string &description) {
  constexpr char kHead[] = "<もしかして";
  return description.size() >= sizeof(kHead) && description.compare(0, sizeof(kHead) - 1, kHead) == 0 &&
         description.back() == '>';
}

// The panel names it plainly in the gray of the notes, like the other notes:
// "もしかして ふんいき".
std::string PanelDescription(const std::string &description) {
  if (!IsDidYouMean(description)) return description;
  std::string plain = description.substr(1, description.size() - 2);
  const size_t colon = plain.find(": ");
  if (colon != std::string::npos) plain.replace(colon, 2, " ");
  return plain;
}

// The number key at the right end of a panel row: a small rounded key, the
// space kept for it after the note, and its distance from the row's end
// (clear of the usages marker).
constexpr CGFloat kPanelKeySize = 15.0;
constexpr CGFloat kPanelKeyGap = 10.0;
constexpr CGFloat kPanelKeyTrailing = 10.0;
constexpr CGFloat kPanelKeyRadius = 4.0;

// The key grows and shrinks with the display size, as the text beside it does.
CGFloat PanelKeySize(CGFloat scale) { return std::round(kPanelKeySize * scale); }

// The line height of the system font at the size of |style|.
CGFloat SystemLineHeight(const mozc::renderer::RendererStyle::TextStyle &style) {
  NSFont *font = [NSFont systemFontOfSize:std::max<CGFloat>(1.0, style.font_size())];
  return std::ceil([@"あ" sizeWithAttributes:@{NSFontAttributeName : font}].height);
}

constexpr int kVerticalCrossAxisEdgePadding = 2;
constexpr int kVerticalCandidateGap = 1;
constexpr int kVerticalCardHorizontalPadding = 2;
constexpr int kVerticalCardVerticalPadding = 7;
constexpr int kVerticalShortcutBodyGap = 5;
constexpr int kVerticalValueDescriptionGap = 12;

constexpr int kVerticalSuggestionCrossAxisEdgePadding = 2;
constexpr int kVerticalSuggestionCandidateGap = 1;
constexpr int kVerticalSuggestionCardVerticalPadding = 4;
constexpr int kVerticalSuggestionShortcutBodyGap = 3;
constexpr int kVerticalSuggestionValueDescriptionGap = 7;

constexpr int kVerticalCoreTextSafety = 4;
constexpr int kVerticalInformationMarkerGap = 2;
constexpr int kVerticalInformationMarkerWidth = 14;
constexpr int kVerticalInformationMarkerHeight = 2;

NSDictionary *VerticalFrameAttributes() {
  return @{
    (__bridge id)kCTFrameProgressionAttributeName :
        @(kCTFrameProgressionRightToLeft)
  };
}

// The space under the last row of the panel's list, in points.
constexpr int kPanelListBottomPadding = 4;

bool ShouldRenderFooterText(const std::string &text) {
  return text != "Tabキーで選択";
}

// Preserve the history-deletion wording, but render that long instruction
// slightly smaller in the native vertical footer so it does not dominate the
// candidate window's cross-axis width. Scale relative to the configured
// footer size so renderer style preferences remain effective.
bool IsHistoryDeletionFooterText(const std::string &text) {
  return text == "control+fn+deleteで履歴から削除";
}

CGFloat VerticalHistoryFooterLabelIndexGap(
    const mozc::renderer::RendererStyle::TextStyle &style) {
  return std::max<CGFloat>(
      0.0, static_cast<CGFloat>(style.right_padding()) * 2.0);
}

mozc::renderer::RendererStyle::TextStyle VerticalFooterTextStyle(
    const std::string &text,
    const mozc::renderer::RendererStyle::TextStyle &style) {
  auto result = style;
  if (IsHistoryDeletionFooterText(text) && result.has_font_size()) {
    result.set_font_size(result.font_size() * 6.0 / 7.0);
  }
  return result;
}

NSAttributedString *MakeVerticalAttributedString(
    const std::string &text,
    const mozc::renderer::RendererStyle::TextStyle &style) {
  NSAttributedString *base =
      MacViewUtil::ToNSAttributedString(text, style);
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

  NSColor *foreground = [base attribute:NSForegroundColorAttributeName
                                atIndex:0
                         effectiveRange:nullptr];
  if (foreground != nil) {
    NSColor *rgb = [foreground colorUsingColorSpace:
        [NSColorSpace deviceRGBColorSpace]];
    if (rgb != nil && [rgb CGColor] != nullptr) {
      [vertical addAttribute:(__bridge id)kCTForegroundColorAttributeName
                       value:(__bridge id)[rgb CGColor]
                       range:full_range];
    }
  }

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

struct VerticalTextMeasurement {
  mozc::Size layout_size;
  int frame_width = 0;
};

VerticalTextMeasurement MeasureVerticalAttributedString(
    const NSAttributedString *text) {
  if (text == nil || [text length] == 0) {
    return VerticalTextMeasurement();
  }

  CTFramesetterRef framesetter = CTFramesetterCreateWithAttributedString(
      (__bridge CFAttributedStringRef)text);
  if (framesetter == nullptr) {
    return VerticalTextMeasurement();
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

  // Core Text needs this technical frame width for reliable vertical
  // full-fit. Keep it independent from the visible candidate-card width.
  const CGFloat frame_width = std::ceil(std::max<CGFloat>(
      line_floor, std::max<CGFloat>(1.0, suggested.width) + 1.0));

  CGFloat low = 1.0;
  CGFloat high = std::max({
      std::ceil(std::max<CGFloat>(1.0, suggested.height)) + 4.0,
      line_floor + 4.0,
      point_size * std::max<NSUInteger>(1, [text length]) * 2.5 + 32.0,
  });

  const CFIndex total_length = static_cast<CFIndex>([text length]);
  while (VisibleVerticalStringLength(framesetter, frame_width, high) <
         total_length) {
    high *= 2.0;
    if (high > 20000.0) {
      break;
    }
  }

  for (int iteration = 0; iteration < 24; ++iteration) {
    const CGFloat middle = (low + high) / 2.0;
    if (VisibleVerticalStringLength(framesetter, frame_width, middle) >=
        total_length) {
      high = middle;
    } else {
      low = middle;
    }
  }

  const CGFloat visible_fit_height = std::ceil(high + 1.0);
  const CGFloat frame_height = std::ceil(std::max({
      std::max<CGFloat>(1.0, suggested.height),
      visible_fit_height,
      line_floor,
  }));

  const CFIndex visible_length =
      VisibleVerticalStringLength(framesetter, frame_width, frame_height);

  // Keep the visible card width independent from Core Text's technical
  // typographic cross-axis.  In vertical mode ASCII can report about twice the
  // nominal CJK cross-axis even though its rasterized glyph ink is much
  // narrower.  Use one normal line box as the floor and expand only when the
  // actual glyph-path ink really exceeds it.  The full-fit technical frame
  // width above remains unchanged.
  CGFloat visual_width = line_floor;
  CTLineRef line = CTLineCreateWithAttributedString(
      (__bridge CFAttributedStringRef)text);
  if (line != nullptr) {
    const CGRect glyph_bounds =
        CTLineGetBoundsWithOptions(line, kCTLineBoundsUseGlyphPathBounds);
    if (std::isfinite(glyph_bounds.size.height)) {
      visual_width = std::ceil(std::max<CGFloat>(
          line_floor, std::max<CGFloat>(1.0, glyph_bounds.size.height)));
    }
    CFRelease(line);
  }

  CFRelease(framesetter);

  if (fit_range.location != 0 ||
      fit_range.length != total_length ||
      visible_length != total_length) {
    LOG(WARNING) << "Core Text vertical measurement mismatch: suggested="
                 << fit_range.location << "+" << fit_range.length
                 << " visible=" << visible_length
                 << " total=" << total_length;
  }

  return VerticalTextMeasurement{
      mozc::Size(
          std::max(1, static_cast<int>(visual_width)),
          std::max(1, static_cast<int>(frame_height))),
      std::max(1, static_cast<int>(frame_width)),
  };
}

void DrawVerticalAttributedString(const NSAttributedString *text,
                                  const NSRect &rect,
                                  CGFloat frame_width) {
  if (text == nil || [text length] == 0 ||
      rect.size.width <= 0 || rect.size.height <= 0) {
    return;
  }

  CTFramesetterRef framesetter = CTFramesetterCreateWithAttributedString(
      (__bridge CFAttributedStringRef)text);
  if (framesetter == nullptr) {
    return;
  }

  // Keep the proven full-fit Core Text frame width even when the visible
  // layout/card is narrower. Center that technical frame over the visual rect,
  // then apply the existing direct CTFrame line-origin correction.
  const CGFloat draw_width =
      std::max<CGFloat>(1.0, frame_width) + kVerticalCoreTextSafety;
  const NSRect draw_rect = NSMakeRect(
      NSMidX(rect) - draw_width / 2.0, rect.origin.y,
      draw_width, rect.size.height);
  const CGRect local_rect =
      CGRectMake(0, 0, draw_rect.size.width, draw_rect.size.height);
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

      // kCTFrameProgressionRightToLeft places the vertical line off the
      // geometric center of the frame.  Center the actual CTFrame line origin
      // directly; adding or subtracting half a glyph width over-corrects it.
      correction_x = draw_rect.size.width / 2.0 - origins[0].x;
    }
    if (line_count != 1) {
      LOG(WARNING) << "Unexpected vertical CTFrame line count: "
                   << line_count;
    }
  }

  CGContextRef context = [[NSGraphicsContext currentContext] CGContext];
  if (context != nullptr && frame != nullptr) {
    // CandidateView is flipped. Core Text draws in Quartz coordinates, so
    // compensate locally rather than changing the NSView's global geometry.
    CGContextSaveGState(context);
    CGContextSetTextMatrix(context, CGAffineTransformIdentity);
    CGContextTranslateCTM(
        context, NSMinX(draw_rect) + correction_x, NSMaxY(draw_rect));
    CGContextScaleCTM(context, 1.0, -1.0);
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

// Those constants and most rendering logic is as same as Windows
// native candidate window.
// TODO(mukai): integrate and share the code among Win and Mac.

// Private method declarations.
@interface CandidateView ()
- (void)initializeDefaultStyle;
- (void)updateStyleDependentResources;
- (NSSize)updateVerticalLayout;
- (NSSize)verticalFooterSizeForAvailableWidth:(CGFloat)availableWidth;
- (void)drawVerticalRect:(NSRect)rect;
- (void)drawVerticalCandidate:(int)row;
- (void)drawVerticalFooter;

// Draw the |row|-th row.
- (void)drawRow:(int)row;
- (void)drawPanelKey:(const std::string &)key row:(int)row;

// Draw footer
- (void)drawFooter;

// Draw scroll bar
- (void)drawVScrollBar;

// Returns the candidate row under |localPos|, or -1 outside all rows.
- (int)candidateRowAtPoint:(mozc::Point)localPos;
@end

@implementation CandidateView {
  const NSImage *logoImage_;
  int columnMinimumWidth_;
  // While positive, the candidate and description columns together are at
  // least this wide (see updateLayoutWithMinimumWidth:).
  int panelColumnsWidth_;
  // See setJoinEdge:.
  int joinEdge_;
  // See setPanelLookWithLeadingInset:.
  BOOL panelLook_;

  mozc::commands::CandidateWindow candidate_window_;
  mozc::renderer::TableLayout tableLayout_;
  mozc::renderer::mac::MacVerticalCandidateLayout verticalLayout_;
  mozc::renderer::RendererStyle style_;
  mozc::renderer::mac::WritingDirection writingDirection_;
  CGFloat cornerRadius_;
  bool verticalFooterLogoVisible_;

  // The row which has focused background.
  int focusedRow_;

  // Cache of attributed strings which is allocated at updateLayout.
  NSArray *candidateStringsCache_;

  // Panel look: the number key of each row, drawn as a small key at the
  // right end of the row ("" for none).
  std::vector<std::string> panelKeys_;

  // Core Text's technical vertical frame widths are intentionally wider than
  // the visual card widths. Keep them per candidate so drawing can preserve
  // full-fit while MacVerticalCandidateLayout stays purely visual.
  std::vector<int> verticalValueFrameWidths_;
  std::vector<int> verticalDescriptionFrameWidths_;

  // |command_sender_| holds a callback for mouse clicks.
  mozc::client::SendCommandInterface *command_sender_;

  // Passive suggestions are generated from a cloned Session context. Keep the
  // exact ID selected during the mouse gesture so an asynchronous renderer
  // refresh cannot reinterpret mouse-up against an unrelated candidate list.
  bool suggestionMouseGestureActive_;
  std::optional<PassiveSuggestionCandidateIdentity>
      pressedSuggestionCandidate_;

  // Captured identity for the synchronous native context menu.
  int32_t pinMenuCandidateId_;
  std::string pinMenuCandidateValue_;
  std::string pinMenuReading_;
  bool pinMenuWasPinned_;
}

#pragma mark initialization

- (id)initWithFrame:(NSRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    [self initializeDefaultStyle];
    focusedRow_ = -1;
    verticalFooterLogoVisible_ = false;
    writingDirection_ = WritingDirection::kHorizontal;
    suggestionMouseGestureActive_ = false;
    panelColumnsWidth_ = 0;
    joinEdge_ = 0;
    panelLook_ = NO;
  }
  return self;
}

- (void)initializeDefaultStyle {
  if (!RendererStyleHandler::GetRendererStyleForWindowType(
          RendererStyleHandler::RendererStyleType::kCandidate, &style_)) {
    RendererStyleHandler::GetDefaultRendererStyle(&style_);
  }
  cornerRadius_ = static_cast<CGFloat>(
      RendererStyleHandler::GetCandidateWindowCornerRadius(
          RendererStyleHandler::RendererStyleType::kCandidate));
  [self updateStyleDependentResources];

  // Default line width is specified as 1.0 pt, but the renderer expects
  // a one-pixel logical border.
  [NSBezierPath setDefaultLineWidth:1.0];
  [NSBezierPath setDefaultLineJoinStyle:NSLineJoinStyleMiter];
}

- (void)updateStyleDependentResources {
  const std::string &logo_file_name = style_.logo_file_name();
  logoImage_ =
      [NSImage imageNamed:[NSString stringWithUTF8String:logo_file_name.c_str()]];

  if (logoImage_) {
    // Fix the image size. Sometimes the logical size can be smaller than the
    // underlying representation because of transparent margins.
    const NSArray *logoReps = [logoImage_ representations];
    if (logoReps && [logoReps count] > 0) {
      const NSImageRep *representation = [logoReps objectAtIndex:0];
      [logoImage_
          setSize:NSMakeSize([representation pixelsWide],
                             [representation pixelsHigh])];
    }
  }

  const NSAttributedString *minimumWidthText =
      MacViewUtil::ToNSAttributedString(
          style_.column_minimum_width_string(), style_.candidate_style());
  columnMinimumWidth_ =
      std::max(1, static_cast<int>([minimumWidthText size].width));
}

- (void)setCandidateWindow:(const CandidateWindow *)candidate_window {
  const auto type = RendererStyleHandler::GetRendererStyleTypeForCandidateWindow(*candidate_window);
  mozc::renderer::RendererStyle style;
  if (!RendererStyleHandler::GetRendererStyleForWindowType(type, &style)) {
    RendererStyleHandler::GetDefaultRendererStyle(&style);
  }
  [self setCandidateWindow:candidate_window style:style
              cornerRadius:RendererStyleHandler::GetCandidateWindowCornerRadius(type)];
}

- (void)setCandidateWindow:(const CandidateWindow *)candidate_window
                     style:(const mozc::renderer::RendererStyle &)style
              cornerRadius:(CGFloat)cornerRadius {
  if (suggestionMouseGestureActive_ &&
      pressedSuggestionCandidate_.has_value() &&
      !ContainsPassiveSuggestionCandidateIdentity(
          *candidate_window, *pressedSuggestionCandidate_)) {
    pressedSuggestionCandidate_.reset();
  }

  candidate_window_ = *candidate_window;
  style_ = style;
  cornerRadius_ = cornerRadius;
  panelLook_ = NO;
  [self updateStyleDependentResources];
}

- (void)setWritingDirection:(WritingDirection)writing_direction {
  if (writingDirection_ == writing_direction) {
    return;
  }
  writingDirection_ = writing_direction;
  candidateStringsCache_ = nil;
}

- (void)setSendCommandInterface:(SendCommandInterface *)command_sender {
  command_sender_ = command_sender;
}

// Override of NSView.
- (BOOL)isFlipped {
  return YES;
}

- (void)dealloc {
  candidateStringsCache_ = nil;
}

- (const TableLayout *)tableLayout {
  return &tableLayout_;
}

- (mozc::Point)candidateAnchorOffset {
  if (writingDirection_ == WritingDirection::kVertical) {
    if (verticalLayout_.candidate_count() == 0) {
      return mozc::Point();
    }
    const mozc::Rect value_rect = verticalLayout_.GetValueRect(0);
    if (!value_rect.IsRectEmpty()) {
      return mozc::Point(value_rect.Left(), value_rect.Top());
    }
    const mozc::Rect candidate_rect = verticalLayout_.GetCandidateRect(0);
    return mozc::Point(candidate_rect.Left(), candidate_rect.Top());
  }

  return mozc::Point(
      tableLayout_.GetColumnRect(kColumnCandidate).Left(), 0);
}

- (mozc::Rect)cascadingAnchorRectForRow:(size_t)row {
  if (writingDirection_ == WritingDirection::kVertical) {
    return verticalLayout_.GetCandidateRect(row);
  }

  if (row >= static_cast<size_t>(tableLayout_.number_of_rows())) {
    return mozc::Rect();
  }
  mozc::Rect rect = tableLayout_.GetRowRect(static_cast<int>(row));
  // Preserve CandidateController's historical behavior: cascading placement
  // treats the scrollbar as part of the selected horizontal row.
  rect.size.width += tableLayout_.GetVScrollBarRect().Width();
  return rect;
}

#pragma mark drawing

- (NSSize)updateLayout {
  if (writingDirection_ == WritingDirection::kVertical) {
    return [self updateVerticalLayout];
  }

  candidateStringsCache_ = nil;
  verticalValueFrameWidths_.clear();
  verticalDescriptionFrameWidths_.clear();
  tableLayout_.Initialize(candidate_window_.candidate_size(), kNumberOfColumns);
  tableLayout_.SetWindowBorder(style_.window_border());

  // calculating focusedRow_
  if (candidate_window_.has_focused_index() && candidate_window_.candidate_size() > 0) {
    const int focusedIndex = candidate_window_.focused_index();
    focusedRow_ = focusedIndex - candidate_window_.candidate(0).index();
  } else {
    focusedRow_ = -1;
  }

  // Reserve footer space. The panel has no footer: its lists look alike
  // whether they are suggestions or conversion candidates.
  if (!panelLook_ && candidate_window_.has_footer()) {
    NSSize footerSize = NSZeroSize;

    const mozc::commands::Footer &footer = candidate_window_.footer();

    if (footer.has_label() && ShouldRenderFooterText(footer.label())) {
      const NSAttributedString *footerLabel =
          MacViewUtil::ToNSAttributedString(footer.label(), style_.footer_style());
      const NSSize footerLabelSize =
          MacViewUtil::applyTheme([footerLabel size], style_.footer_style());
      footerSize.width += footerLabelSize.width;
      footerSize.height = std::max(footerSize.height, footerLabelSize.height);
    }

    if (footer.has_sub_label() &&
        ShouldRenderFooterText(footer.sub_label())) {
      const NSAttributedString *footerSubLabel =
          MacViewUtil::ToNSAttributedString(footer.sub_label(), style_.footer_sub_label_style());
      const NSSize footerSubLabelSize =
          MacViewUtil::applyTheme([footerSubLabel size], style_.footer_sub_label_style());
      footerSize.width += footerSubLabelSize.width;
      footerSize.height = std::max(footerSize.height, footerSubLabelSize.height);
    }

    if (footer.logo_visible() && logoImage_) {
      const NSSize logoSize = [logoImage_ size];
      footerSize.width += logoSize.width;
      footerSize.height = std::max(footerSize.height, logoSize.height);
    }

    if (footer.index_visible()) {
      const int focusedIndex = candidate_window_.focused_index();
      const int totalItems = candidate_window_.size();
      const NSString *footerIndex =
          [NSString stringWithFormat:@"%d/%d", focusedIndex + 1, totalItems];
      const NSAttributedString *footerAttributedIndex =
          MacViewUtil::ToNSAttributedString([footerIndex UTF8String], style_.footer_style());
      const NSSize footerIndexSize =
          MacViewUtil::applyTheme([footerAttributedIndex size], style_.footer_style());
      footerSize.width += footerIndexSize.width;
      footerSize.height = std::max(footerSize.height, footerIndexSize.height);
    }

    if (footerSize.height > 0) {
      footerSize.height += style_.footer_border_colors_size();
      tableLayout_.EnsureFooterSize(MacViewUtil::ToSize(footerSize));
    }
  }

  if (panelLook_) {
    // Without a footer the last row would touch the panel's edge.
    tableLayout_.EnsureFooterSize(mozc::Size(0, kPanelListBottomPadding));
  }

  tableLayout_.SetRowRectPadding(style_.row_rect_padding());
  // The panel shows no scroll bar either.
  if (!panelLook_ && candidate_window_.candidate_size() < candidate_window_.size()) {
    tableLayout_.SetVScrollBar(style_.scrollbar_width());
  }

  const NSAttributedString *gap1 =
      MacViewUtil::ToNSAttributedString(" ", style_.gap1_style());
  // Without shortcuts the panel's text starts at its leading inset.
  if (!panelLook_ || [self hasShortcuts]) {
    tableLayout_.EnsureCellSize(kColumnGap1, MacViewUtil::ToSize([gap1 size]));
  }

  NSMutableArray *newCache = [[NSMutableArray array] init];
  panelKeys_.clear();
  const CGFloat systemLineHeight = SystemLineHeight(style_.candidate_style());
  for (int i = 0; i < candidate_window_.candidate_size(); ++i) {
    const CandidateWindow::Candidate &candidate = candidate_window_.candidate(i);
    // The panel shows the number keys at the right end of the rows, so the
    // candidates keep the reading's left edge.
    if (panelLook_) panelKeys_.push_back(candidate.annotation().shortcut());
    const NSAttributedString *shortcut = MacViewUtil::ToNSAttributedString(
        (candidate.pinned() ? "固" : panelLook_ ? "" : candidate.annotation().shortcut()),
        style_.shortcut_style());
    std::string value = candidate.value();
    const bool plain_correction = panelLook_ && IsDidYouMean(candidate.annotation().description());
    if (candidate.annotation().has_prefix() && !plain_correction) {
      value.insert(0, candidate.annotation().prefix());  // Prepend the prefix() to value.
    }
    if (candidate.annotation().has_suffix()) {
      value.append(candidate.annotation().suffix());
    }
    if (!value.empty()) {
      value.append("  ");
    }

    const NSAttributedString *candidateValue =
        MacViewUtil::ToNSAttributedString(value, style_.candidate_style());
    const NSAttributedString *description = MacViewUtil::ToNSAttributedString(
        plain_correction ? PanelDescription(candidate.annotation().description())
                         : candidate.annotation().description(),
        style_.description_style());
    if ([shortcut length] > 0) {
      const NSSize shortcutSize =
          MacViewUtil::applyTheme([shortcut size], style_.shortcut_style());
      tableLayout_.EnsureCellSize(kColumnShortcut, MacViewUtil::ToSize(shortcutSize));
    }
    if ([candidateValue length] > 0) {
      NSSize valueSize =
          MacViewUtil::applyTheme([candidateValue size], style_.candidate_style());
      // Fonts differ in line height. The rows keep that of the system font,
      // so that a chosen font does not pack them together.
      valueSize.height = std::max(valueSize.height, systemLineHeight);
      tableLayout_.EnsureCellSize(kColumnCandidate, MacViewUtil::ToSize(valueSize));
    }
    NSSize descriptionSize = NSZeroSize;
    if ([description length] > 0) {
      descriptionSize = MacViewUtil::applyTheme([description size], style_.description_style());
    }
    if (panelLook_ && !panelKeys_.back().empty()) {
      // Room for the key after the note.
      const CGFloat scale = MacViewUtil::PanelScale(style_);
      descriptionSize.width += std::round(kPanelKeyGap * scale) + PanelKeySize(scale) +
                               std::round(kPanelKeyTrailing * scale);
    }
    if (descriptionSize.width > 0) {
      tableLayout_.EnsureCellSize(kColumnDescription, MacViewUtil::ToSize(descriptionSize));
    }

    [newCache
        addObject:[NSArray arrayWithObjects:shortcut, gap1, candidateValue, description, nil]];
  }

  tableLayout_.EnsureColumnsWidth(kColumnCandidate, kColumnDescription,
                                  std::max(columnMinimumWidth_, panelColumnsWidth_));

  candidateStringsCache_ = newCache;
  tableLayout_.FreezeLayout();
  return MacViewUtil::ToNSSize(tableLayout_.GetTotalSize());
}

- (void)setJoinEdge:(int)joinEdge {
  joinEdge_ = joinEdge;
  [self setNeedsDisplay:YES];
}

- (BOOL)hasShortcuts {
  for (const auto &candidate : candidate_window_.candidate()) {
    if (candidate.pinned()) return YES;
    if (!panelLook_ && !candidate.annotation().shortcut().empty()) return YES;
  }
  return NO;
}

- (void)setPanelLookWithLeadingInset:(CGFloat)leadingInset {
  [self setPanelLookWithLeadingInset:leadingInset
                          background:RendererStyleHandler::GetRubyWindowStyle().background_color];
}

- (void)setPanelLookWithLeadingInset:(CGFloat)leadingInset background:(uint32_t)background {
  if (writingDirection_ == WritingDirection::kVertical) return;
  panelLook_ = YES;
  // The first text of a row starts where the reading does.
  const int leading =
      std::max(0, static_cast<int>(std::lround(leadingInset)) - style_.window_border());
  auto *shortcut = style_.mutable_shortcut_style();
  shortcut->clear_background_color();
  if (style_.description_style().has_foreground_color()) {
    *shortcut->mutable_foreground_color() = style_.description_style().foreground_color();
  }
  if ([self hasShortcuts]) {
    shortcut->set_left_padding(leading);
  } else {
    style_.mutable_candidate_style()->set_left_padding(leading);
  }
  // The list is painted with the reading's background: one panel, one color.
  auto *panelBackground = style_.mutable_candidate_style()->mutable_background_color();
  panelBackground->set_r((background >> 16) & 0xff);
  panelBackground->set_g((background >> 8) & 0xff);
  panelBackground->set_b(background & 0xff);
  panelBackground->set_a(1.0);
  style_.mutable_description_style()->clear_background_color();
  style_.mutable_gap1_style()->clear_background_color();
  [self setNeedsDisplay:YES];
}

- (NSSize)updateLayoutWithMinimumWidth:(CGFloat)minimumWidth {
  NSSize size = [self updateLayout];
  if (writingDirection_ == WritingDirection::kVertical) return size;
  // The width of the cells of a row. A footer wider than them sets the
  // window's width, and then the rows (their focus and their cells) would
  // stop short of it.
  const auto cellsWidth = [&] {
    int width = 2 * style_.row_rect_padding();
    for (int column = 0; column < kNumberOfColumns; ++column) {
      width += tableLayout_.GetColumnRect(column).Width();
    }
    return width;
  };
  // In the panel the cells fill the window, also under a wider footer.
  minimumWidth = std::max<CGFloat>(minimumWidth, panelLook_ ? size.width : 0);
  const int wanted = static_cast<int>(std::ceil(minimumWidth)) - 2 * style_.window_border();
  const int missing = wanted - cellsWidth();
  if (missing <= 0) return size;
  // Widen the candidate and description columns by what is missing.
  panelColumnsWidth_ = tableLayout_.GetColumnRect(kColumnCandidate).Width() +
                       tableLayout_.GetColumnRect(kColumnDescription).Width() + missing;
  size = [self updateLayout];
  panelColumnsWidth_ = 0;
  return size;
}

- (NSSize)verticalFooterSizeForAvailableWidth:(CGFloat)availableWidth {
  verticalFooterLogoVisible_ = false;

  if (!candidate_window_.has_footer()) {
    return NSZeroSize;
  }

  const mozc::commands::Footer &footer = candidate_window_.footer();

  CGFloat textWidth = 0;
  CGFloat rightWidth = 0;
  CGFloat footerHeight = 0;
  bool hasOperationalText = false;

  if (footer.has_label() &&
      ShouldRenderFooterText(footer.label())) {
    const auto footerLabelStyle =
        VerticalFooterTextStyle(footer.label(), style_.footer_style());
    const NSAttributedString *footerLabel =
        MacViewUtil::ToNSAttributedString(footer.label(), footerLabelStyle);
    const NSSize labelSize = [footerLabel size];

    textWidth = std::max<CGFloat>(
        textWidth,
        std::max<CGFloat>(0.0, footerLabelStyle.left_padding()) +
            labelSize.width);
    footerHeight = std::max(footerHeight, labelSize.height);
    hasOperationalText = true;
  }

  if (footer.has_sub_label() &&
      ShouldRenderFooterText(footer.sub_label())) {
    const NSAttributedString *footerSubLabel =
        MacViewUtil::ToNSAttributedString(footer.sub_label(),
                                          style_.footer_sub_label_style());
    const NSSize subLabelSize = [footerSubLabel size];

    textWidth = std::max<CGFloat>(
        textWidth,
        std::max<CGFloat>(
            0.0, style_.footer_sub_label_style().left_padding()) +
            subLabelSize.width);
    footerHeight = std::max(footerHeight, subLabelSize.height);
    hasOperationalText = true;
  }

  if (footer.index_visible()) {
    const NSString *footerIndex = [NSString
        stringWithFormat:@"%d/%d", candidate_window_.focused_index() + 1,
                         candidate_window_.size()];
    const NSAttributedString *footerAttributedIndex =
        MacViewUtil::ToNSAttributedString([footerIndex UTF8String],
                                          style_.footer_style());
    const NSSize indexSize = [footerAttributedIndex size];

    rightWidth =
        indexSize.width +
        std::max<CGFloat>(0.0, style_.footer_style().right_padding());
    footerHeight = std::max(footerHeight, indexSize.height);
  }

  CGFloat logoWidth = 0;
  CGFloat logoHeight = 0;
  if (footer.logo_visible() && logoImage_) {
    const NSSize logoSize = [logoImage_ size];
    logoWidth = logoSize.width;
    logoHeight = logoSize.height;
  }

  // Match the actual one-line drawing footprint:
  // [optional logo][label] ... [right-aligned index].
  const CGFloat labelIndexGap =
      footer.index_visible() && footer.has_label() &&
              ShouldRenderFooterText(footer.label()) &&
              IsHistoryDeletionFooterText(footer.label())
          ? VerticalHistoryFooterLabelIndexGap(style_.footer_style())
          : 0.0;
  const CGFloat withoutLogoWidth = textWidth + labelIndexGap + rightWidth;
  const CGFloat withLogoWidth = logoWidth + withoutLogoWidth;

  if (logoWidth > 0) {
    if (!hasOperationalText || availableWidth <= 0 ||
        withLogoWidth <= availableWidth) {
      verticalFooterLogoVisible_ = true;
    } else {
      // Operational text has priority over the decorative logo. If the logo
      // alone would force the whole vertical window wider, reuse that slot for
      // the label and keep the page index anchored at the right edge.
      verticalFooterLogoVisible_ = false;
    }
  }

  const CGFloat requiredWidth =
      (verticalFooterLogoVisible_ ? logoWidth : 0) + withoutLogoWidth;

  if (footerHeight > 0 && logoHeight > 0) {
    footerHeight = std::max(footerHeight, logoHeight);
  }
  if (footerHeight > 0) {
    footerHeight += style_.footer_border_colors_size();
  }

  return NSMakeSize(requiredWidth, footerHeight);
}

- (NSSize)updateVerticalLayout {
  candidateStringsCache_ = nil;
  verticalValueFrameWidths_.clear();
  verticalDescriptionFrameWidths_.clear();
  verticalValueFrameWidths_.reserve(candidate_window_.candidate_size());
  verticalDescriptionFrameWidths_.reserve(candidate_window_.candidate_size());

  if (candidate_window_.has_focused_index() &&
      candidate_window_.candidate_size() > 0) {
    const int focusedIndex = candidate_window_.focused_index();
    focusedRow_ = focusedIndex - candidate_window_.candidate(0).index();
  } else {
    focusedRow_ = -1;
  }

  std::vector<MacVerticalCandidateLayout::CandidateMetrics> metrics;
  metrics.reserve(candidate_window_.candidate_size());

  NSMutableArray *newCache = [[NSMutableArray array] init];
  const NSAttributedString *empty =
      [[NSAttributedString alloc] initWithString:@""];

  for (int i = 0; i < candidate_window_.candidate_size(); ++i) {
    const CandidateWindow::Candidate &candidate = candidate_window_.candidate(i);

    const NSAttributedString *shortcut = MacViewUtil::ToNSAttributedString(
        (candidate.pinned() ? "固" : candidate.annotation().shortcut()),
        style_.shortcut_style());

    std::string value = candidate.value();
    if (candidate.annotation().has_prefix()) {
      value.insert(0, candidate.annotation().prefix());
    }
    if (candidate.annotation().has_suffix()) {
      value.append(candidate.annotation().suffix());
    }

    const NSAttributedString *candidateValue = MakeVerticalAttributedString(
        value, style_.candidate_style());
    const NSAttributedString *description = MakeVerticalAttributedString(
        candidate.annotation().description(), style_.description_style());

    const NSSize shortcutSize = [shortcut length] > 0
        ? MacViewUtil::applyTheme([shortcut size], style_.shortcut_style())
        : NSZeroSize;
    const VerticalTextMeasurement valueMeasurement =
        MeasureVerticalAttributedString(candidateValue);
    const VerticalTextMeasurement descriptionMeasurement =
        MeasureVerticalAttributedString(description);
    const mozc::Size informationMarkerSize =
        candidate.has_information_id()
            ? mozc::Size(kVerticalInformationMarkerWidth,
                         kVerticalInformationMarkerHeight)
            : mozc::Size();

    metrics.push_back(MacVerticalCandidateLayout::CandidateMetrics{
        MacViewUtil::ToSize(shortcutSize), valueMeasurement.layout_size,
        descriptionMeasurement.layout_size, informationMarkerSize});
    verticalValueFrameWidths_.push_back(valueMeasurement.frame_width);
    verticalDescriptionFrameWidths_.push_back(
        descriptionMeasurement.frame_width);

    // Preserve the existing four-column cache indexing so horizontal and
    // vertical drawing share the same semantic string slots. The gap entry is
    // intentionally empty because the vertical layout owns spacing as geometry.
    [newCache addObject:[NSArray arrayWithObjects:shortcut, empty, candidateValue,
                                                   description, nil]];
  }

  const bool isPassiveSuggestion =
      candidate_window_.category() == mozc::commands::SUGGESTION;

  MacVerticalCandidateLayout::Parameters parameters;
  parameters.window_border = style_.window_border();
  parameters.cross_axis_edge_padding =
      isPassiveSuggestion ? kVerticalSuggestionCrossAxisEdgePadding
                          : kVerticalCrossAxisEdgePadding;
  parameters.candidate_gap =
      isPassiveSuggestion ? kVerticalSuggestionCandidateGap
                          : kVerticalCandidateGap;
  parameters.card_horizontal_padding = kVerticalCardHorizontalPadding;
  parameters.card_vertical_padding =
      isPassiveSuggestion ? kVerticalSuggestionCardVerticalPadding
                          : kVerticalCardVerticalPadding;
  parameters.shortcut_body_gap =
      isPassiveSuggestion ? kVerticalSuggestionShortcutBodyGap
                          : kVerticalShortcutBodyGap;
  parameters.value_description_gap =
      isPassiveSuggestion ? kVerticalSuggestionValueDescriptionGap
                          : kVerticalValueDescriptionGap;
  parameters.information_marker_gap = kVerticalInformationMarkerGap;

  // Establish the candidate body's natural cross-axis width first. Footer
  // content reuses that width before it is allowed to enlarge the window.
  parameters.footer_size = mozc::Size();
  verticalLayout_.Initialize(metrics, parameters);

  const CGFloat naturalInnerWidth = std::max<CGFloat>(
      0.0, verticalLayout_.GetTotalSize().width -
               parameters.window_border * 2);

  parameters.footer_size = MacViewUtil::ToSize(
      [self verticalFooterSizeForAvailableWidth:naturalInnerWidth]);

  verticalLayout_.Initialize(metrics, parameters);
  candidateStringsCache_ = newCache;
  return MacViewUtil::ToNSSize(verticalLayout_.GetTotalSize());
}

- (void)drawRect:(NSRect)rect {
  if (!Category_IsValid(candidate_window_.category())) {
    LOG(WARNING) << "Unknown candidates category: "
                 << candidate_window_.category();
    return;
  }

  if (writingDirection_ == WritingDirection::kVertical) {
    [self drawVerticalRect:rect];
    return;
  }

  // The NSPanel is transparent so the rounded silhouette must explicitly
  // clear stale pixels before drawing a new frame.
  NSRectFillUsingOperation(self.bounds, NSCompositingOperationClear);

  const NSRect pathBounds = NSInsetRect(self.bounds, 0.5, 0.5);
  const CGFloat maximumRadius = std::max<CGFloat>(
      0.0, std::min(NSWidth(pathBounds), NSHeight(pathBounds)) / 2.0);
  const CGFloat effectiveRadius =
      std::min(std::max<CGFloat>(cornerRadius_, 0.0), maximumRadius);
  // Joined to the reading of the panel: that edge is square. The view is
  // flipped, so the top edge on screen is at the minimum y.
  const CGFloat minYRadius = joinEdge_ == 1 ? 0.0 : effectiveRadius;
  const CGFloat maxYRadius = joinEdge_ == 2 ? 0.0 : effectiveRadius;
  NSBezierPath *windowPath = [NSBezierPath bezierPath];
  [windowPath moveToPoint:NSMakePoint(NSMidX(pathBounds), NSMaxY(pathBounds))];
  [windowPath appendBezierPathWithArcFromPoint:NSMakePoint(NSMinX(pathBounds), NSMaxY(pathBounds))
                                       toPoint:NSMakePoint(NSMinX(pathBounds), NSMinY(pathBounds))
                                        radius:maxYRadius];
  [windowPath appendBezierPathWithArcFromPoint:NSMakePoint(NSMinX(pathBounds), NSMinY(pathBounds))
                                       toPoint:NSMakePoint(NSMaxX(pathBounds), NSMinY(pathBounds))
                                        radius:minYRadius];
  [windowPath appendBezierPathWithArcFromPoint:NSMakePoint(NSMaxX(pathBounds), NSMinY(pathBounds))
                                       toPoint:NSMakePoint(NSMaxX(pathBounds), NSMaxY(pathBounds))
                                        radius:minYRadius];
  [windowPath appendBezierPathWithArcFromPoint:NSMakePoint(NSMaxX(pathBounds), NSMaxY(pathBounds))
                                       toPoint:NSMakePoint(NSMinX(pathBounds), NSMaxY(pathBounds))
                                        radius:maxYRadius];
  [windowPath closePath];

  [NSGraphicsContext saveGraphicsState];
  [windowPath addClip];

  // Paint the complete view before drawing individual cells. Otherwise,
  // column gaps and unused layout regions would remain transparent.
  if (style_.candidate_style().has_background_color()) {
    [MacViewUtil::ToNSColor(
        style_.candidate_style().background_color()) set];
  } else {
    [NSColor.windowBackgroundColor set];
  }
  [NSBezierPath fillRect:self.bounds];

  for (int i = 0; i < candidate_window_.candidate_size(); ++i) {
    [self drawRow:i];
  }

  if (!panelLook_ && candidate_window_.candidate_size() < candidate_window_.size()) {
    [self drawVScrollBar];
  }
  [self drawFooter];

  [NSGraphicsContext restoreGraphicsState];

  // Draw the rounded outer border last so it remains crisp at the clip edge.
  [MacViewUtil::ToNSColor(style_.border_color()) setStroke];
  [windowPath setLineWidth:1.0];
  [windowPath stroke];
}

- (void)drawVerticalRect:(NSRect)rect {
  (void)rect;
  // The outer silhouette intentionally mirrors the proven horizontal path.
  NSRectFillUsingOperation(self.bounds, NSCompositingOperationClear);

  const NSRect pathBounds = NSInsetRect(self.bounds, 0.5, 0.5);
  const CGFloat maximumRadius = std::max<CGFloat>(
      0.0, std::min(NSWidth(pathBounds), NSHeight(pathBounds)) / 2.0);
  const CGFloat effectiveRadius =
      std::min(std::max<CGFloat>(cornerRadius_, 0.0), maximumRadius);
  NSBezierPath *windowPath =
      [NSBezierPath bezierPathWithRoundedRect:pathBounds
                                     xRadius:effectiveRadius
                                     yRadius:effectiveRadius];

  [NSGraphicsContext saveGraphicsState];
  [windowPath addClip];

  if (style_.candidate_style().has_background_color()) {
    [MacViewUtil::ToNSColor(
        style_.candidate_style().background_color()) set];
  } else {
    [NSColor.windowBackgroundColor set];
  }
  [NSBezierPath fillRect:self.bounds];

  for (int i = 0; i < candidate_window_.candidate_size(); ++i) {
    [self drawVerticalCandidate:i];
  }
  [self drawVerticalFooter];

  [NSGraphicsContext restoreGraphicsState];

  [MacViewUtil::ToNSColor(style_.border_color()) setStroke];
  [windowPath setLineWidth:1.0];
  [windowPath stroke];
}

- (void)drawVerticalCandidate:(int)row {
  if (row < 0 ||
      static_cast<size_t>(row) >= verticalLayout_.candidate_count()) {
    return;
  }

  NSRect candidateRect =
      MacViewUtil::ToNSRect(verticalLayout_.GetCandidateRect(row));

  if (row == focusedRow_) {
    [MacViewUtil::ToNSColor(style_.focused_background_color()) set];
    [NSBezierPath fillRect:candidateRect];
    [MacViewUtil::ToNSColor(style_.focused_border_color()) set];
    NSRect borderRect = candidateRect;
    borderRect.origin.x += 0.5;
    borderRect.origin.y += 0.5;
    borderRect.size.width -= 1.0;
    borderRect.size.height -= 1.0;
    if (borderRect.size.width > 0 && borderRect.size.height > 0) {
      [NSBezierPath strokeRect:borderRect];
    }
  } else {
    auto drawBackground = [&](const mozc::Rect &logical_rect,
                              const mozc::renderer::RendererStyle::TextStyle
                                  &text_style) {
      if (!logical_rect.IsRectEmpty() &&
          text_style.has_background_color()) {
        [MacViewUtil::ToNSColor(text_style.background_color()) set];
        [NSBezierPath fillRect:MacViewUtil::ToNSRect(logical_rect)];
      }
    };
    drawBackground(verticalLayout_.GetShortcutRect(row),
                   style_.shortcut_style());
    drawBackground(verticalLayout_.GetValueRect(row),
                   style_.candidate_style());
    drawBackground(verticalLayout_.GetDescriptionRect(row),
                   style_.description_style());
  }

  NSArray<NSAttributedString *> *candidate =
      [candidateStringsCache_ objectAtIndex:row];

  const NSAttributedString *shortcut =
      [candidate objectAtIndex:kColumnShortcut];
  const NSRect shortcutRect =
      MacViewUtil::ToNSRect(verticalLayout_.GetShortcutRect(row));
  if ([shortcut length] > 0 && shortcutRect.size.width > 0 &&
      shortcutRect.size.height > 0) {
    NSPoint position = shortcutRect.origin;
    position.x += style_.shortcut_style().left_padding();
    position.y += (shortcutRect.size.height - [shortcut size].height) / 2;
    [shortcut drawAtPoint:position];
  }

  const size_t verticalRow = static_cast<size_t>(row);
  const CGFloat valueFrameWidth =
      verticalRow < verticalValueFrameWidths_.size()
          ? verticalValueFrameWidths_[verticalRow]
          : verticalLayout_.GetValueRect(verticalRow).Width();
  const CGFloat descriptionFrameWidth =
      verticalRow < verticalDescriptionFrameWidths_.size()
          ? verticalDescriptionFrameWidths_[verticalRow]
          : verticalLayout_.GetDescriptionRect(verticalRow).Width();

  DrawVerticalAttributedString(
      [candidate objectAtIndex:kColumnCandidate],
      MacViewUtil::ToNSRect(verticalLayout_.GetValueRect(verticalRow)),
      valueFrameWidth);
  DrawVerticalAttributedString(
      [candidate objectAtIndex:kColumnDescription],
      MacViewUtil::ToNSRect(verticalLayout_.GetDescriptionRect(verticalRow)),
      descriptionFrameWidth);

  const mozc::Rect informationRect =
      verticalLayout_.GetInformationMarkerRect(row);
  if (!informationRect.IsRectEmpty()) {
    [MacViewUtil::ToNSColor(style_.focused_border_color()) set];
    [NSBezierPath fillRect:MacViewUtil::ToNSRect(informationRect)];
  }
}

- (void)drawVerticalFooter {
  const mozc::Rect footerLogicalRect = verticalLayout_.GetFooterRect();
  if (!candidate_window_.has_footer() || footerLogicalRect.IsRectEmpty()) {
    return;
  }
  const mozc::commands::Footer &footer = candidate_window_.footer();
  NSRect footerRect = MacViewUtil::ToNSRect(footerLogicalRect);

  for (int i = 0; i < style_.footer_border_colors_size(); ++i) {
    [MacViewUtil::ToNSColor(style_.footer_border_colors(i)) set];
    const NSPoint fromPoint =
        NSMakePoint(footerRect.origin.x, footerRect.origin.y + 0.5);
    const NSPoint toPoint =
        NSMakePoint(footerRect.origin.x + footerRect.size.width,
                    footerRect.origin.y + 0.5);
    [NSBezierPath strokeLineFromPoint:fromPoint toPoint:toPoint];
    footerRect.origin.y += 1;
  }

  const NSGradient *footerBackground = [[NSGradient alloc]
      initWithStartingColor:MacViewUtil::ToNSColor(style_.footer_top_color())
                endingColor:MacViewUtil::ToNSColor(style_.footer_bottom_color())];
  [footerBackground drawInRect:footerRect angle:90.0];

  if (verticalFooterLogoVisible_ && logoImage_) {
    const NSPoint logoPoint = footerRect.origin;
    const NSSize logoSize = logoImage_.size;
    const NSRect logoRect = NSMakeRect(
        logoPoint.x, logoPoint.y, logoSize.width, logoSize.height);
    [logoImage_ drawInRect:logoRect
                  fromRect:NSZeroRect
                 operation:NSCompositingOperationSourceOver
                  fraction:1.0
            respectFlipped:YES
                     hints:nil];
    footerRect.origin.x += logoSize.width;
    footerRect.size.width -= logoSize.width;
  }

  if (footer.has_label() &&
      ShouldRenderFooterText(footer.label())) {
    const auto footerLabelStyle =
        VerticalFooterTextStyle(footer.label(), style_.footer_style());
    const NSAttributedString *footerLabel =
        MacViewUtil::ToNSAttributedString(footer.label(), footerLabelStyle);
    const NSSize labelSize = [footerLabel size];

    if (IsHistoryDeletionFooterText(footer.label()) &&
        footer.index_visible()) {
      const std::string footerIndex =
          absl::StrFormat("%d/%d", candidate_window_.focused_index() + 1,
                          candidate_window_.size());
      const NSAttributedString *footerAttributedIndex =
          MacViewUtil::ToNSAttributedString(footerIndex, style_.footer_style());
      const NSSize indexSize = [footerAttributedIndex size];

      const CGFloat minimumLabelX =
          footerRect.origin.x +
          std::max<CGFloat>(0.0, footerLabelStyle.left_padding());
      const CGFloat indexLeft =
          footerRect.origin.x + footerRect.size.width - indexSize.width -
          std::max<CGFloat>(0.0, style_.footer_style().right_padding());
      const CGFloat preferredLabelX =
          indexLeft -
          VerticalHistoryFooterLabelIndexGap(style_.footer_style()) -
          labelSize.width;

      NSPoint labelPosition = footerRect.origin;
      labelPosition.x = std::max(minimumLabelX, preferredLabelX);
      labelPosition.y += (footerRect.size.height - labelSize.height) / 2;
      [footerLabel drawAtPoint:labelPosition];
    } else {
      footerRect.origin.x += footerLabelStyle.left_padding();
      const NSPoint labelPosition =
          NSMakePoint(footerRect.origin.x,
                      footerRect.origin.y +
                          (footerRect.size.height - labelSize.height) / 2);
      [footerLabel drawAtPoint:labelPosition];
    }
  }

  if (footer.has_sub_label() &&
      ShouldRenderFooterText(footer.sub_label())) {
    const NSAttributedString *footerSubLabel =
        MacViewUtil::ToNSAttributedString(footer.sub_label(),
                                          style_.footer_sub_label_style());
    footerRect.origin.x += style_.footer_sub_label_style().left_padding();
    const NSSize subLabelSize = [footerSubLabel size];
    NSPoint subLabelPosition = footerRect.origin;
    subLabelPosition.y +=
        (footerRect.size.height - subLabelSize.height) / 2;
    [footerSubLabel drawAtPoint:subLabelPosition];
  }

  if (footer.index_visible()) {
    const std::string footerIndex =
        absl::StrFormat("%d/%d", candidate_window_.focused_index() + 1,
                        candidate_window_.size());
    const NSAttributedString *footerAttributedIndex =
        MacViewUtil::ToNSAttributedString(footerIndex, style_.footer_style());
    const NSSize footerSize = [footerAttributedIndex size];
    NSPoint footerPosition = footerRect.origin;
    footerPosition.x = footerPosition.x + footerRect.size.width -
                       footerSize.width -
                       style_.footer_style().right_padding();
    [footerAttributedIndex drawAtPoint:footerPosition];
  }
}

#pragma mark drawing aux methods

- (void)drawRow:(int)row {
  if (panelLook_ && row == focusedRow_) {
    // A rounded band inside the panel.
    const NSRect rowRect = MacViewUtil::ToNSRect(tableLayout_.GetRowRect(focusedRow_));
    const NSRect band = NSInsetRect(rowRect, 3.0, 0.5);
    [MacViewUtil::ToNSColor(style_.focused_background_color()) set];
    [[NSBezierPath bezierPathWithRoundedRect:band xRadius:5.0 yRadius:5.0] fill];
  } else if (panelLook_) {
    // The panel's background shows through the rows.
  } else if (row == focusedRow_) {
    // Draw focused background
    NSRect focusedRect = MacViewUtil::ToNSRect(tableLayout_.GetRowRect(focusedRow_));
    [MacViewUtil::ToNSColor(style_.focused_background_color()) set];
    [NSBezierPath fillRect:focusedRect];
    [MacViewUtil::ToNSColor(style_.focused_border_color()) set];
    // Fix the border position.  Because a line should be drawn at the
    // middle point of the pixel, origin should be shifted by 0.5 unit
    // and the size should be shrinked by 1.0 unit.
    focusedRect.origin.x += 0.5;
    focusedRect.origin.y += 0.5;
    focusedRect.size.width -= 1.0;
    focusedRect.size.height -= 1.0;
    [NSBezierPath strokeRect:focusedRect];
  } else {
    // Draw normal background
    const mozc::Rect rowRect = tableLayout_.GetRowRect(row);
    auto drawBackground = [&](ColumnType type,
                              const mozc::renderer::RendererStyle::TextStyle &text_style) {
      mozc::Rect cellRect = tableLayout_.GetCellRect(row, type);
      cellRect.origin.y = rowRect.origin.y;
      cellRect.size.height = rowRect.size.height;
      if (cellRect.size.width > 0 && cellRect.size.height > 0 &&
          text_style.has_background_color()) {
        [MacViewUtil::ToNSColor(text_style.background_color()) set];
        [NSBezierPath fillRect:MacViewUtil::ToNSRect(cellRect)];
      }
    };
    drawBackground(kColumnShortcut, style_.shortcut_style());
    drawBackground(kColumnGap1, style_.gap1_style());
    drawBackground(kColumnCandidate, style_.candidate_style());
    drawBackground(kColumnDescription, style_.description_style());
  }

  NSArray<NSAttributedString *> *candidate = [candidateStringsCache_ objectAtIndex:row];

  auto drawText = [&](ColumnType type,
                      const mozc::renderer::RendererStyle::TextStyle& text_style) {
    const NSAttributedString *text = [candidate objectAtIndex:type];
    NSRect cellRect = MacViewUtil::ToNSRect(tableLayout_.GetCellRect(row, type));
    NSPoint position = cellRect.origin;
    position.x += text_style.left_padding();
    position.y += (cellRect.size.height - [text size].height) / 2;
    [text drawAtPoint:position];
  };

  drawText(kColumnShortcut, style_.shortcut_style());
  drawText(kColumnGap1, style_.gap1_style());
  drawText(kColumnCandidate, style_.candidate_style());
  drawText(kColumnDescription, style_.description_style());

  if (panelLook_ && row < static_cast<int>(panelKeys_.size()) && !panelKeys_[row].empty()) {
    [self drawPanelKey:panelKeys_[row] row:row];
  }

  if (candidate_window_.candidate(row).has_information_id()) {
    NSRect rect = MacViewUtil::ToNSRect(tableLayout_.GetRowRect(row));
    [MacViewUtil::ToNSColor(style_.focused_border_color()) set];
    rect.origin.x += rect.size.width - 6.0;
    rect.size.width = 4.0;
    rect.origin.y += 2.0;
    rect.size.height -= 4.0;
    [NSBezierPath fillRect:rect];
  }
}

// The number key of a panel row: a small rounded key in the gray of the
// notes, a little darker on the selected row.
- (void)drawPanelKey:(const std::string &)key row:(int)row {
  const NSRect rowRect = MacViewUtil::ToNSRect(tableLayout_.GetRowRect(row));
  const CGFloat scale = MacViewUtil::PanelScale(style_);
  const CGFloat keySize = PanelKeySize(scale);
  const NSRect cap = NSMakeRect(NSMaxX(rowRect) - std::round(kPanelKeyTrailing * scale) - keySize,
                                std::round(NSMidY(rowRect) - keySize / 2), keySize, keySize);
  NSColor *ink = MacViewUtil::ToNSColor(style_.description_style().foreground_color());
  if (row == focusedRow_) {
    ink = [MacViewUtil::ToNSColor(style_.candidate_style().foreground_color())
        colorWithAlphaComponent:0.7];
  }
  NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(cap, 0.5, 0.5)
                                                       xRadius:kPanelKeyRadius * scale
                                                       yRadius:kPanelKeyRadius * scale];
  [[ink colorWithAlphaComponent:0.08] setFill];
  [path fill];
  [[ink colorWithAlphaComponent:0.45] setStroke];
  [path setLineWidth:1.0];
  [path stroke];
  const CGFloat fontSize =
      std::max<CGFloat>(std::min<CGFloat>(9.0, 9.0 * scale),
                        style_.description_style().font_size() * 0.8);
  NSAttributedString *label = [[NSAttributedString alloc]
      initWithString:[NSString stringWithUTF8String:key.c_str()]
          attributes:@{
            NSFontAttributeName : [NSFont monospacedDigitSystemFontOfSize:fontSize
                                                                   weight:NSFontWeightMedium],
            NSForegroundColorAttributeName : ink
          }];
  const NSSize size = label.size;
  [label drawAtPoint:NSMakePoint(NSMidX(cap) - size.width / 2, NSMidY(cap) - size.height / 2)];
}

- (void)drawFooter {
  if (panelLook_ || !candidate_window_.has_footer()) {
    return;
  }
  const mozc::Rect footerLogicalRect = tableLayout_.GetFooterRect();
  if (footerLogicalRect.IsRectEmpty()) {
    return;
  }
  const mozc::commands::Footer &footer = candidate_window_.footer();
  NSRect footerRect = MacViewUtil::ToNSRect(footerLogicalRect);

  // Draw footer border
  for (int i = 0; i < style_.footer_border_colors_size(); ++i) {
    [MacViewUtil::ToNSColor(style_.footer_border_colors(i)) set];
    const NSPoint fromPoint = NSMakePoint(footerRect.origin.x, footerRect.origin.y + 0.5);
    const NSPoint toPoint =
        NSMakePoint(footerRect.origin.x + footerRect.size.width, footerRect.origin.y + 0.5);
    [NSBezierPath strokeLineFromPoint:fromPoint toPoint:toPoint];
    footerRect.origin.y += 1;
  }

  // Draw Footer background and data if necessary
  const NSGradient *footerBackground = [[NSGradient alloc]
      initWithStartingColor:MacViewUtil::ToNSColor(style_.footer_top_color())
                endingColor:MacViewUtil::ToNSColor(style_.footer_bottom_color())];
  [footerBackground drawInRect:footerRect angle:90.0];

  // Draw logo
  if (footer.logo_visible() && logoImage_) {
    const NSPoint logoPoint = footerRect.origin;
    const NSSize logoSize = logoImage_.size;
    const NSRect logoRect = NSMakeRect(logoPoint.x, logoPoint.y, logoSize.width, logoSize.height);
    [logoImage_ drawInRect:logoRect
                    fromRect:NSZeroRect   // Draw the entire image
                  operation:NSCompositingOperationSourceOver
                    fraction:1.0  // Opacity
              respectFlipped:YES
                      hints:nil];
    footerRect.origin.x += logoSize.width;
    footerRect.size.width -= logoSize.width;
  }

  // Draw label
  if (footer.has_label() && ShouldRenderFooterText(footer.label())) {
    const NSAttributedString *footerLabel =
        MacViewUtil::ToNSAttributedString(footer.label(), style_.footer_style());
    footerRect.origin.x += style_.footer_style().left_padding();
    const NSSize labelSize = [footerLabel size];
    NSPoint labelPosition = footerRect.origin;
    labelPosition.y += (footerRect.size.height - labelSize.height) / 2;
    [footerLabel drawAtPoint:labelPosition];
  }

  // Draw sub_label
  if (footer.has_sub_label() &&
      ShouldRenderFooterText(footer.sub_label())) {
    const NSAttributedString *footerSubLabel =
        MacViewUtil::ToNSAttributedString(footer.sub_label(), style_.footer_sub_label_style());
    footerRect.origin.x += style_.footer_sub_label_style().left_padding();
    const NSSize subLabelSize = [footerSubLabel size];
    NSPoint subLabelPosition = footerRect.origin;
    subLabelPosition.y += (footerRect.size.height - subLabelSize.height) / 2;
    [footerSubLabel drawAtPoint:subLabelPosition];
  }

  // Draw footer index (e.g. "10/120")
  if (footer.index_visible()) {
    const std::string footerIndex =
        absl::StrFormat("%d/%d",
                        candidate_window_.focused_index() + 1,  // +1 to 1-origin from 0-origin.
                        candidate_window_.size());
    const NSAttributedString *footerAttributedIndex =
        MacViewUtil::ToNSAttributedString(footerIndex, style_.footer_style());
    const NSSize footerSize = [footerAttributedIndex size];
    NSPoint footerPosition = footerRect.origin;
    footerPosition.x = footerPosition.x + footerRect.size.width - footerSize.width -
                        style_.footer_style().right_padding();
    [footerAttributedIndex drawAtPoint:footerPosition];
  }
}

- (void)drawVScrollBar {
  const mozc::Rect vscrollRect = tableLayout_.GetVScrollBarRect();
  if (vscrollRect.IsRectEmpty() || candidate_window_.candidate_size() <= 0) {
    return;
  }

  const int beginIndex = candidate_window_.candidate(0).index();
  const int candidatesTotal = candidate_window_.size();
  const int endIndex = candidate_window_.candidate(candidate_window_.candidate_size() - 1).index();

  [MacViewUtil::ToNSColor(style_.scrollbar_background_color()) set];
  [NSBezierPath fillRect:MacViewUtil::ToNSRect(vscrollRect)];

  const mozc::Rect indicatorRect =
      tableLayout_.GetVScrollIndicatorRect(beginIndex, endIndex, candidatesTotal);
  [MacViewUtil::ToNSColor(style_.scrollbar_indicator_color()) set];
  [NSBezierPath fillRect:MacViewUtil::ToNSRect(indicatorRect)];
}

- (int)candidateRowAtPoint:(mozc::Point)localPos {
  if (writingDirection_ == WritingDirection::kVertical) {
    if (candidate_window_.candidate_size() <
        static_cast<int>(verticalLayout_.candidate_count())) {
      return -1;
    }
    for (size_t i = 0; i < verticalLayout_.candidate_count(); ++i) {
      if (verticalLayout_.GetCandidateRect(i).PtrInRect(localPos)) {
        return static_cast<int>(i);
      }
    }
    return -1;
  }

  if (candidate_window_.candidate_size() < tableLayout_.number_of_rows()) {
    return -1;
  }
  for (int i = 0; i < tableLayout_.number_of_rows(); ++i) {
    if (tableLayout_.GetRowRect(i).PtrInRect(localPos)) {
      return i;
    }
  }
  return -1;
}

#pragma mark event handling callbacks

- (void)togglePinFromContextMenu:(id)sender {
  if (command_sender_ == nullptr || pinMenuCandidateValue_.empty()) return;
  SessionCommand command;
  command.set_type(pinMenuWasPinned_ ? SessionCommand::UNPIN_CANDIDATE
                                   : SessionCommand::PIN_CANDIDATE);
  command.set_id(pinMenuCandidateId_);
  command.set_text(pinMenuCandidateValue_);
  command.set_pin_reading(pinMenuReading_);
  Output output;
  command_sender_->SendCommand(command, &output);
}

- (void)rightMouseDown:(NSEvent *)event {
  if (command_sender_ == nullptr ||
      candidate_window_.category() != mozc::commands::CONVERSION) return;
  const NSPoint location = [self convertPoint:[event locationInWindow]
                                   fromView:nil];
  const int clicked = [self candidateRowAtPoint:MacViewUtil::ToPoint(location)];
  if (clicked < 0) return;
  const auto& candidate = candidate_window_.candidate(clicked);
  if (!candidate.has_id() || candidate.value().empty() ||
      (!candidate.pinned() && !candidate.pin_eligible())) return;

  pinMenuCandidateId_ = candidate.id();
  pinMenuCandidateValue_ = candidate.value();
  pinMenuReading_ = candidate_window_.pin_reading();
  if (pinMenuReading_.empty()) return;
  pinMenuWasPinned_ = candidate.pinned();
  NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
  NSMenuItem* item = [menu addItemWithTitle:(pinMenuWasPinned_
                       ? @"固定を解除" : @"先頭に固定")
                                      action:@selector(togglePinFromContextMenu:)
                               keyEquivalent:@""];
  [item setTarget:self];
  [menu popUpMenuPositioningItem:nil atLocation:location inView:self];
#if !__has_feature(objc_arc)
  [menu release];
#endif
}

- (void)mouseDown:(NSEvent *)event {
  const mozc::Point localPos =
      MacViewUtil::ToPoint([self convertPoint:[event locationInWindow]
                                     fromView:nil]);
  const int clickedRow = [self candidateRowAtPoint:localPos];

  if (IsPassiveSuggestionCandidateWindow(candidate_window_)) {
    suggestionMouseGestureActive_ = true;
    pressedSuggestionCandidate_ =
        GetPassiveSuggestionCandidateIdentity(candidate_window_, clickedRow);
  } else {
    suggestionMouseGestureActive_ = false;
    pressedSuggestionCandidate_.reset();
  }

  if (clickedRow >= 0 && clickedRow != focusedRow_) {
    focusedRow_ = clickedRow;
    [self setNeedsDisplay:YES];
  }
}

- (void)mouseUp:(NSEvent *)event {
  if (suggestionMouseGestureActive_) {
    suggestionMouseGestureActive_ = false;
    const std::optional<PassiveSuggestionCandidateIdentity> candidate =
        pressedSuggestionCandidate_;
    pressedSuggestionCandidate_.reset();

    if (command_sender_ != nullptr && candidate.has_value()) {
      SessionCommand command;
      command.set_type(SessionCommand::SUBMIT_CANDIDATE);
      command.set_id(candidate->id);
      Output dummy_output;
      command_sender_->SendCommand(command, &dummy_output);
    }
    return;
  }

  if (command_sender_ == nullptr) {
    return;
  }

  const mozc::Point localPos =
      MacViewUtil::ToPoint([self convertPoint:[event locationInWindow]
                                     fromView:nil]);
  const int clickedRow = [self candidateRowAtPoint:localPos];
  if (clickedRow < 0) {
    return;
  }

  SessionCommand command;
  command.set_type(SessionCommand::SELECT_CANDIDATE);
  command.set_id(candidate_window_.candidate(clickedRow).id());
  Output dummy_output;
  command_sender_->SendCommand(command, &dummy_output);
}

- (void)mouseDragged:(NSEvent *)event {
  if (!suggestionMouseGestureActive_) {
    [self mouseDown:event];
    return;
  }

  const mozc::Point localPos =
      MacViewUtil::ToPoint([self convertPoint:[event locationInWindow]
                                     fromView:nil]);

  if (!IsPassiveSuggestionCandidateWindow(candidate_window_)) {
    pressedSuggestionCandidate_.reset();
    return;
  }

  const int clickedRow = [self candidateRowAtPoint:localPos];
  pressedSuggestionCandidate_ =
      GetPassiveSuggestionCandidateIdentity(candidate_window_, clickedRow);
  if (pressedSuggestionCandidate_.has_value() &&
      clickedRow != focusedRow_) {
    focusedRow_ = clickedRow;
    [self setNeedsDisplay:YES];
  }
}
@end
