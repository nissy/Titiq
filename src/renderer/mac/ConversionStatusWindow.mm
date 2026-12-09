#include "renderer/mac/ConversionStatusWindow.h"
#include "renderer/mac/WindowContent.h"
#include "renderer/mac/mac_view_util.h"
#include "renderer/renderer_style_config.h"

#import <Cocoa/Cocoa.h>

#include <algorithm>
#include <cmath>

#include "config/config_handler.h"
#include "protocol/renderer_command.pb.h"

using mozc::renderer::ConversionDisplayStatus;
using mozc::renderer::ConversionStatusColor;
using mozc::renderer::ConversionStatusVerticalFullLabelFontReduction;
namespace config = mozc::config;
using mozc::renderer::RendererStyleHandler;
namespace {
// The panel tag follows the number keys of the list (CandidateView).
constexpr CGFloat kPanelTagHeight = 16;
constexpr CGFloat kPanelTagRadius = 4;
constexpr CGFloat kPanelTagPadding = 6;
constexpr CGFloat kPanelTagDot = 6;
constexpr CGFloat kPanelTagGap = 4;

NSColor* Color(uint32_t rgb) {
  return [NSColor colorWithCalibratedRed:((rgb >> 16) & 255) / 255.0
                                  green:((rgb >> 8) & 255) / 255.0
                                   blue:(rgb & 255) / 255.0 alpha:1.0];
}
NSFont* StatusFont(
    const config::Config::ConversionStatusIndicatorStyle& style,
    bool vertical) {
  // Cocoa sizes are in logical points; do not modify the stored font size.
  const CGFloat size = std::max<CGFloat>(
      8, std::clamp<CGFloat>(style.font_size(), 8, 24) -
             ConversionStatusVerticalFullLabelFontReduction(style, vertical));
  if (!style.font_family().empty()) {
    NSString* family = [NSString stringWithUTF8String:style.font_family().c_str()];
    if (family != nil) {
      NSFont* selected = [[NSFontManager sharedFontManager]
          fontWithFamily:family traits:0 weight:5 size:size];
      if (selected != nil) return selected;
    }
  }
  return [NSFont systemFontOfSize:size weight:NSFontWeightMedium];
}

NSString* Label(ConversionDisplayStatus status,
                config::Config::ConversionStatusIndicatorLabel mode) {
  if (mode == config::Config::CONVERSION_STATUS_COLOR_ONLY) return @"";
  if (mode == config::Config::CONVERSION_STATUS_SYMBOL) {
    switch (status) {
      case ConversionDisplayStatus::kMozc: return @"M";
      case ConversionDisplayStatus::kZenzPending: return @"…";
      case ConversionDisplayStatus::kZenz: return @"Z";
      case ConversionDisplayStatus::kReading: return @"あ";
      default: return @"";
    }
  }
  switch (status) {
    case ConversionDisplayStatus::kMozc: return @"Mozc";
    case ConversionDisplayStatus::kZenzPending: return @"Zenz…";
    case ConversionDisplayStatus::kZenz: return @"Zenz";
    case ConversionDisplayStatus::kReading: return @"入力中";
    default: return @"";
  }
}
}  // namespace

@interface MozcotStatusView : NSView
- (void)configure:(NSString*)title
       background:(NSColor*)background
       foreground:(NSColor*)foreground
           border:(NSColor*)border
           radius:(CGFloat)radius
      borderWidth:(CGFloat)borderWidth
        font:(NSFont*)font
      vertical:(BOOL)vertical;
// The panel tag: an outlined key in |ink| with a dot in |state|. The dot is
// a ring while the text may still change.
- (void)configurePanelTag:(NSString*)title
                      ink:(NSColor*)ink
                    state:(NSColor*)state
                     ring:(BOOL)ring
                     font:(NSFont*)font
                    scale:(CGFloat)scale;
@end
@implementation MozcotStatusView {
  NSString* title_;
  NSColor* background_;
  NSColor* foreground_;
  NSColor* border_;
  CGFloat radius_;
  CGFloat borderWidth_;
  NSFont* font_;
  BOOL vertical_;
  BOOL panelTag_;
  NSColor* state_;
  BOOL ring_;
  CGFloat scale_;
}
- (void)configure:(NSString*)title background:(NSColor*)background
       foreground:(NSColor*)foreground border:(NSColor*)border
           radius:(CGFloat)radius borderWidth:(CGFloat)borderWidth
         font:(NSFont*)font vertical:(BOOL)vertical {
  title_ = [title copy];
  background_ = background;
  foreground_ = foreground;
  border_ = border;
  radius_ = radius;
  borderWidth_ = borderWidth;
  font_ = font;
  vertical_ = vertical;
  panelTag_ = NO;
  [self setNeedsDisplay:YES];
}
- (void)configurePanelTag:(NSString*)title ink:(NSColor*)ink
                    state:(NSColor*)state ring:(BOOL)ring font:(NSFont*)font
                    scale:(CGFloat)scale {
  title_ = [title copy];
  scale_ = scale;
  foreground_ = ink;
  state_ = state;
  ring_ = ring;
  font_ = font;
  vertical_ = NO;
  panelTag_ = YES;
  [self setNeedsDisplay:YES];
}
- (void)drawPanelTag {
  const NSRect r = [self bounds];
  NSBezierPath* path = [NSBezierPath
      bezierPathWithRoundedRect:NSInsetRect(r, 0.5, 0.5)
                        xRadius:kPanelTagRadius * scale_
                        yRadius:kPanelTagRadius * scale_];
  [[foreground_ colorWithAlphaComponent:0.08] setFill];
  [path fill];
  [[foreground_ colorWithAlphaComponent:0.45] setStroke];
  [path setLineWidth:1.0];
  [path stroke];
  const CGFloat dotSize = std::round(kPanelTagDot * scale_);
  const NSRect dot = NSMakeRect(std::round(kPanelTagPadding * scale_),
                                std::round((r.size.height - dotSize) / 2),
                                dotSize, dotSize);
  if (ring_) {
    NSBezierPath* ring = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(dot, 0.75, 0.75)];
    [ring setLineWidth:1.5];
    [state_ setStroke];
    [ring stroke];
  } else {
    [state_ setFill];
    [[NSBezierPath bezierPathWithOvalInRect:dot] fill];
  }
  if ([title_ length] == 0) return;
  NSAttributedString* label = [[NSAttributedString alloc]
      initWithString:title_
          attributes:@{NSFontAttributeName: font_,
                       NSForegroundColorAttributeName: foreground_}];
  const NSSize size = label.size;
  [label drawAtPoint:NSMakePoint(NSMaxX(dot) + std::round(kPanelTagGap * scale_),
                                 (r.size.height - size.height) / 2)];
}
- (void)drawRect:(NSRect)dirtyRect {
  (void)dirtyRect;
  if (panelTag_) {
    [self drawPanelTag];
    return;
  }
  NSRect r = [self bounds];
  NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect:r
                                              xRadius:radius_ yRadius:radius_];
  NSGradient* gradient = [[NSGradient alloc]
      initWithStartingColor:[background_ blendedColorWithFraction:0.11
                                                       ofColor:NSColor.whiteColor]
                endingColor:background_];
  if (radius_ >= r.size.height / 2 &&
      r.size.width <= r.size.height + 1) {
    [background_ setFill];
    [path fill];
  } else {
    [gradient drawInBezierPath:path angle:270.0];
  }
  if (borderWidth_ > 0) {
    [border_ setStroke];
    [path setLineWidth:borderWidth_];
    [path stroke];
  }
  if ([title_ length] > 0) {
    NSMutableParagraphStyle* paragraph = [[NSMutableParagraphStyle alloc] init];
    [paragraph setAlignment:NSTextAlignmentCenter];
    NSDictionary* attributes = @{
      NSFontAttributeName: font_,
      NSForegroundColorAttributeName: foreground_,
      NSParagraphStyleAttributeName: paragraph,
    };
    NSSize textSize = [title_ sizeWithAttributes:attributes];
    const BOOL usesDot = vertical_
        ? (r.size.height > r.size.width + 4 && [title_ length] > 1)
        : (r.size.width > r.size.height + 4 && [title_ length] > 1);
    if (vertical_ && r.size.height > r.size.width + 4) {
      const CGFloat step = std::ceil([font_ ascender] - [font_ descender] + 3);
      const CGFloat dotGap = usesDot ? 18 : 0;
      const CGFloat textHeight = [title_ length] * step;
      const CGFloat top = std::max<CGFloat>(0,
          (r.size.height - textHeight - dotGap) / 2);
      if (usesDot) {
        NSRect dot = NSMakeRect((r.size.width - 5) / 2,
            r.size.height - top - 12, 5, 5);
        [[foreground_ colorWithAlphaComponent:0.85] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:dot] fill];
      }
      for (NSUInteger i = 0; i < [title_ length]; ++i) {
        NSString* glyph = [title_ substringWithRange:NSMakeRange(i, 1)];
        NSSize glyphSize = [glyph sizeWithAttributes:attributes];
        const CGFloat y = r.size.height - top - dotGap - (i + 1) * step;
        NSRect glyphRect = NSMakeRect(
            (r.size.width - glyphSize.width) / 2,
            y + (step - glyphSize.height) / 2,
            glyphSize.width, glyphSize.height);
        [glyph drawInRect:glyphRect withAttributes:attributes];
      }
    } else {
      NSRect labelRect = NSMakeRect(0, (r.size.height - textSize.height) / 2,
                                   r.size.width, textSize.height);
      if (usesDot) {
        NSRect dot = NSMakeRect(9, (r.size.height - 5) / 2, 5, 5);
        [[foreground_ colorWithAlphaComponent:0.85] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:dot] fill];
        labelRect.origin.x += 17;
        labelRect.size.width -= 20;
      }
      [title_ drawInRect:labelRect withAttributes:attributes];
    }
  }
}
@end

namespace mozc::renderer::mac {
namespace {
WindowContentLayout LayoutPanelTag(NSView *view, ConversionDisplayStatus state,
    const config::Config::ConversionStatusIndicatorStyle &style,
    const mozc::renderer::RendererStyle *panel_style) {
  mozc::renderer::RendererStyle candidate;
  if (panel_style != nullptr) {
    candidate = *panel_style;
  } else if (!RendererStyleHandler::GetRendererStyleForWindowType(
                 RendererStyleHandler::RendererStyleType::kCandidate, &candidate)) {
    RendererStyleHandler::GetDefaultRendererStyle(&candidate);
  }
  const auto &ink_rgb = candidate.description_style().foreground_color();
  NSColor* ink = [NSColor colorWithCalibratedRed:ink_rgb.r() / 255.0
                                           green:ink_rgb.g() / 255.0
                                            blue:ink_rgb.b() / 255.0
                                           alpha:1.0];
  // Light notes mean a dark panel, where the state colors sink: lift them.
  const bool dark = (ink_rgb.r() + ink_rgb.g() + ink_rgb.b()) / 3 > 128;
  NSColor* dot = Color(ConversionStatusColor(state, style));
  if (dark) dot = [dot blendedColorWithFraction:0.3 ofColor:NSColor.whiteColor];
  // The tag grows and shrinks with the display size, as the number keys do.
  const CGFloat scale = MacViewUtil::PanelScale(candidate);
  const CGFloat font_size =
      std::max<CGFloat>(std::min<CGFloat>(9.0, 9.0 * scale),
                        candidate.description_style().font_size() * 0.8);
  NSFont* font = [NSFont systemFontOfSize:font_size weight:NSFontWeightMedium];
  NSString* title = Label(state, style.label());
  CGFloat w = std::round(kPanelTagPadding * scale) * 2 + std::round(kPanelTagDot * scale);
  if ([title length] > 0) {
    w += std::round(kPanelTagGap * scale) +
         [title sizeWithAttributes:@{NSFontAttributeName: font}].width;
  }
  [(MozcotStatusView*)view configurePanelTag:title ink:ink state:dot
      ring:state == ConversionDisplayStatus::kZenzPending font:font scale:scale];
  RendererStyleHandler::WindowShadowStyle no_shadow;
  no_shadow.size = 0;
  no_shadow.opacity_percent = 0;
  no_shadow.distance = 0;
  return {{std::ceil(w), std::round(kPanelTagHeight * scale)}, kPanelTagRadius * scale, 100u,
          no_shadow};
}
}  // namespace

WindowContentLayout LayoutStatusContent(NSView *view, ConversionDisplayStatus state,
    const config::Config::ConversionStatusIndicatorStyle &style, bool vertical,
    bool in_panel, const RendererStyle *panel_style) {
  if (in_panel && !vertical) return LayoutPanelTag(view, state, style, panel_style);
  const CGFloat thickness = std::clamp<CGFloat>(style.height(), 12, 100);
  CGFloat h = thickness;
  CGFloat w = style.shape() == config::Config::CONVERSION_STATUS_CIRCLE
      ? thickness : std::clamp<CGFloat>(style.width(), 12, 240);
  const auto display_mode =
      style.shape() == config::Config::CONVERSION_STATUS_CIRCLE &&
      style.label() == config::Config::CONVERSION_STATUS_FULL_LABEL
          ? config::Config::CONVERSION_STATUS_SYMBOL : style.label();
  NSString* displayed_title = Label(state, display_mode);
  NSFont* display_font = StatusFont(style, vertical);
  if (style.shape() != config::Config::CONVERSION_STATUS_CIRCLE &&
      [displayed_title length] > 0) {
    NSDictionary* attrs = @{
      NSFontAttributeName: display_font,
    };
    const CGFloat padding = display_mode == config::Config::CONVERSION_STATUS_FULL_LABEL
                                ? 28 : 16;
    w = std::min<CGFloat>(360, std::max(w,
        [displayed_title sizeWithAttributes:attrs].width + padding));
  }
  if (vertical && style.shape() != config::Config::CONVERSION_STATUS_CIRCLE) {
    h = std::clamp<CGFloat>(style.width(), 12, 240);
    w = thickness;
    if ([displayed_title length] > 0) {
      const CGFloat step = std::ceil([display_font ascender] -
                                     [display_font descender] + 3);
      const CGFloat padding = display_mode == config::Config::CONVERSION_STATUS_FULL_LABEL
                                  ? 30 : 12;
      h = std::min<CGFloat>(360, std::max(h,
          [displayed_title length] * step + padding));
    }
  }
  CGFloat radius = style.shape() == config::Config::CONVERSION_STATUS_CIRCLE ||
                   style.shape() == config::Config::CONVERSION_STATUS_PILL
      ? std::min(w, h) / 2
      : std::clamp<CGFloat>(style.corner_radius(), 0, std::min(w, h) / 2);
  [(MozcotStatusView*)view configure:displayed_title
        background:Color(ConversionStatusColor(state, style))
        foreground:Color(style.text_color()) border:Color(style.border_color())
        radius:radius borderWidth:std::clamp<CGFloat>(style.border_width(), 0, 5)
        font:display_font vertical:vertical];
  RendererStyleHandler::WindowShadowStyle shadow;
  shadow.size = std::clamp(style.shadow_size(), 0u, 24u);
  shadow.opacity_percent = std::clamp(style.shadow_opacity_percent(), 0u, 100u);
  shadow.angle_degrees = style.shadow_angle_degrees() % 360u;
  shadow.distance = std::clamp(style.shadow_distance(), 0u, 24u);
  return {{std::ceil(w), std::ceil(h)}, radius, std::clamp(style.opacity_percent(), 20u, 100u), shadow};
}

void ConversionStatusWindow::ResetView() { view_ = CreateStatusView(); }

NSView *CreateStatusView() {
  return [[MozcotStatusView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
}
bool ConversionStatusWindow::Update(const commands::RendererCommand& command,
                                   bool vertical, bool in_panel) {
  const auto settings = mozc::renderer::GetRendererConfig();
  if (!command.visible() || !command.has_output() ||
      !settings->show_conversion_status_indicator()) return false;
  ConversionDisplayStatus state = ResolveConversionDisplayStatus(command.output());
  if (state == ConversionDisplayStatus::kHidden) return false;
  const auto& style = settings->conversion_status_indicator_style();
  if (!window_) InitWindow();
  if (!window_) return false;
  // The panel tag takes its ink from the candidate theme, which follows the
  // system appearance: lay it out each time.
  if (!in_panel && last_status_ == state && last_vertical_ == vertical &&
      last_in_panel_ == in_panel &&
      last_style_.SerializeAsString() == style.SerializeAsString()) {
    return true;
  }
  [window_ setOpaque:NO];
  [window_ setBackgroundColor:NSColor.clearColor];
  const auto layout = LayoutStatusContent(view_, state, style, vertical, in_panel);
  ResizeWindow(layout.size.width, layout.size.height);
  SetWindowEffects(layout.opacity, layout.corner_radius, layout.shadow);
  last_status_ = state;
  last_style_.CopyFrom(style);
  last_vertical_ = vertical;
  last_in_panel_ = in_panel;
  return true;
}
}  // namespace mozc::renderer::mac
