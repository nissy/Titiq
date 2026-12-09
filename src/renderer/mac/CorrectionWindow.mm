// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "renderer/mac/CorrectionWindow.h"
#import "renderer/mac/WindowContent.h"

#include <algorithm>
#include <cmath>

namespace {
constexpr CGFloat kTip = 5;
constexpr CGFloat kInset = 8;
constexpr CGFloat kGap = 2;
}  // namespace

@interface MozcotCorrectionView : NSView
@property(nonatomic, copy) NSAttributedString* label;
@property(nonatomic) NSSize labelSize;
@property(nonatomic) CGFloat tipX;
@property(nonatomic) BOOL above;
@end

@implementation MozcotCorrectionView
- (void)drawRect:(NSRect)dirtyRect {
  const NSRect rect = NSInsetRect(self.bounds, 0.5, 0.5);
  NSRect body = rect;
  body.size.height -= kTip;
  if (self.above) body.origin.y += kTip;
  NSBezierPath* outline = [NSBezierPath bezierPathWithRoundedRect:body xRadius:4 yRadius:4];
  [NSColor.windowBackgroundColor setFill];
  [outline fill];
  [NSColor.separatorColor setStroke];
  [outline stroke];

  const CGFloat sign = self.above ? -1 : 1;
  const CGFloat base = self.above ? NSMinY(body) : NSMaxY(body);
  NSBezierPath* tip = [NSBezierPath bezierPath];
  [tip moveToPoint:NSMakePoint(self.tipX - kTip, base - sign * 0.75)];
  [tip lineToPoint:NSMakePoint(self.tipX, base + sign * kTip)];
  [tip lineToPoint:NSMakePoint(self.tipX + kTip, base - sign * 0.75)];
  [tip fill];
  [tip stroke];
  [self.label drawAtPoint:NSMakePoint(kInset, NSMidY(body) - self.labelSize.height / 2)];
}
@end

namespace mozc::renderer::mac {
NSAttributedString* CorrectionDetailLabel(NSString* detail, NSFont* font, NSColor* normal,
                                          NSColor* secondary, NSColor* accent) {
  NSMutableAttributedString* label = [[NSMutableAttributedString alloc]
      initWithString:detail
          attributes:@{NSFontAttributeName : font, NSForegroundColorAttributeName : normal}];
  // Only the replacement is accented.
  NSRange before = [detail rangeOfString:@"　入力 "];
  NSRange after = [detail rangeOfString:@"　補正後 " options:NSBackwardsSearch];
  if (before.location != NSNotFound && after.location != NSNotFound) {
    [label addAttribute:NSForegroundColorAttributeName
                  value:secondary
                  range:NSMakeRange(0, NSMaxRange(before))];
    [label addAttribute:NSForegroundColorAttributeName value:secondary range:after];
    [label addAttribute:NSForegroundColorAttributeName
                  value:accent
                  range:NSMakeRange(NSMaxRange(after), detail.length - NSMaxRange(after))];
  }
  return label;
}

void CorrectionWindow::ResetView() {
  view_ = [[MozcotCorrectionView alloc] initWithFrame:NSZeroRect];
}

void CorrectionWindow::Update(NSString* detail,
                              const RendererStyleHandler::RubyWindowStyle& ruby_style, NSRect word,
                              NSRect work, const std::array<NSRect, 4>& obstacles) {
  if (!detail.length || NSIsEmptyRect(word) || !NSIntersectsRect(word, work)) {
    if (IsVisible()) Hide();
    return;
  }
  if (!window_) {
    InitPanel(false);
    [window_ setOpaque:NO];
    [window_ setBackgroundColor:NSColor.clearColor];
    [window_ setIgnoresMouseEvents:YES];
    [window_ setHasShadow:NO];
  }
  auto* view = (MozcotCorrectionView*)view_;
  if (![view.label.string isEqualToString:detail] || font_name_ != ruby_style.font_name ||
      font_weight_ != ruby_style.font_weight || size_percent_ != ruby_style.size_percent) {
    NSColor* accent = [NSColor colorWithName:nil
                             dynamicProvider:^NSColor*(NSAppearance* appearance) {
                               __block NSColor* color;
                               [appearance performAsCurrentDrawingAppearance:^{
                                 color = CorrectionTextColor(NSColor.windowBackgroundColor);
                               }];
                               return color;
                             }];
    // Resolve the accent again if the system appearance changes while the
    // cached label is visible.
    NSAttributedString* label =
        CorrectionDetailLabel(detail, RubyFont(ruby_style), NSColor.labelColor,
                              NSColor.secondaryLabelColor, accent);
    view.label = label;
    view.labelSize = label.size;
    font_name_ = ruby_style.font_name;
    font_weight_ = ruby_style.font_weight;
    size_percent_ = ruby_style.size_percent;
    [view setNeedsDisplay:YES];
  }
  const CGFloat width = std::ceil(view.labelSize.width) + kInset * 2;
  const CGFloat height = std::ceil(view.labelSize.height) + kTip + 8;
  if (width > NSWidth(work) || height > NSHeight(work)) {
    Hide();
    return;
  }
  const CGFloat target = NSMidX(word);
  for (bool above : {false, true}) {
    const CGFloat y = above ? NSMaxY(word) + kGap : NSMinY(word) - height - kGap;
    for (CGFloat offset : {width / 2, kInset + kTip, width - kInset - kTip}) {
      const CGFloat x = std::clamp(target - offset, NSMinX(work), NSMaxX(work) - width);
      const CGFloat tip = target - x;
      const NSRect frame = NSMakeRect(x, y, width, height);
      if (tip < kInset || tip > width - kInset || !NSContainsRect(work, frame) ||
          std::any_of(obstacles.begin(), obstacles.end(),
                      [&](NSRect other) { return NSIntersectsRect(frame, other); }))
        continue;
      if (view.above != above || view.tipX != tip) {
        view.above = above;
        view.tipX = tip;
        [view setNeedsDisplay:YES];
      }
      if (!NSEqualRects(window_.frame, frame)) [window_ setFrame:frame display:YES];
      if (!IsVisible()) Show();
      return;
    }
  }
  Hide();
}
}  // namespace mozc::renderer::mac
