// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "mac/settings/AppearancePreview.h"

#include <algorithm>
#include <cmath>
#include <string>
#include <utility>

#include "google/protobuf/json/json.h"
#include "renderer/mac/CandidateView.h"
#include "renderer/mac/RendererShadowWindow.h"
#include "renderer/mac/WindowContent.h"
#include "renderer/renderer_style_config.h"

namespace {
namespace commands = mozc::commands;
namespace config = mozc::config;
using mozc::renderer::ComputeWindowShadowGeometry;
using mozc::renderer::ConversionDisplayStatus;
using mozc::renderer::RendererWindowStyles;
using mozc::renderer::ApplyInputPanelDesign;
using mozc::renderer::ResolveRendererWindowStyles;
using mozc::renderer::SystemColorTheme;
using mozc::renderer::WindowShadowGeometry;
using mozc::renderer::mac::CreateRubyView;
using mozc::renderer::mac::AttachToRubyPanel;
using mozc::renderer::mac::CreateShadowImage;
using mozc::renderer::mac::CreateStatusView;
using mozc::renderer::mac::DetachFromRubyPanel;
using mozc::renderer::mac::LayoutRubyContent;
using mozc::renderer::mac::LayoutStatusContent;
using mozc::renderer::mac::PanelLeadingInset;
using mozc::renderer::mac::RubyPanelFirstLineMiddle;
using mozc::renderer::mac::RubyPanelHorizontalPadding;
using mozc::renderer::mac::SetRubyPanel;
using mozc::renderer::mac::SetRubyPanelJoinEdge;
using Layout = mozc::renderer::mac::WindowContentLayout;

// The list of an example panel: one suggestion while typing, or the
// candidates being chosen, with their number keys.
commands::CandidateWindow ExampleList(bool choosing, bool live,
                                    config::Config::SelectionShortcut shortcuts) {
  commands::CandidateWindow list;
  list.set_position(0);
  if (!choosing) {
    list.set_category(commands::SUGGESTION);
    list.set_size(1);
    auto *row = list.add_candidate();
    row->set_index(0);
    row->set_id(0);
    // With live conversion the text already reads 会場の雰囲気.
    row->set_value(live ? "会場の雰囲気がいい" : "会場の雰囲気");
    return list;
  }
  list.set_category(commands::CONVERSION);
  list.set_focused_index(1);
  const char *values[] = {"会場の雰囲気", "海上の雰囲気", "開場の雰囲気"};
  list.set_size(3);
  for (int i = 0; i < 3; ++i) {
    auto *row = list.add_candidate();
    row->set_index(i);
    row->set_id(i);
    row->set_value(values[i]);
    if (shortcuts != config::Config::NO_SHORTCUT) {
      row->mutable_annotation()->set_shortcut(
          std::string(1, shortcuts == config::Config::SHORTCUT_123456789 ? '1' + i : "asd"[i]));
    }
  }
  return list;
}

// The space the state tag keeps clear of the reading, as in the renderer.
constexpr CGFloat kStatusSpacing = 8;
constexpr CGFloat kMargin = 16;
constexpr CGFloat kCaptionGap = 6;

}  // namespace

// A preview body and its shadow share the renderer's backing-pixel geometry.
// The preview never creates an IME panel or sends commands to a text client.
@interface MKPreviewBody : NSView
- (void)show:(NSView *)body rect:(mozc::Rect)rect layout:(Layout)layout scale:(CGFloat)scale;
@end
@implementation MKPreviewBody {
  NSView *_body;
  NSImageView *_shadow;
  WindowShadowGeometry _geometry;
  uint32_t _shadowOpacity;
  CGFloat _backingScale;
}
- (BOOL)isFlipped { return YES; }
- (void)show:(NSView *)body rect:(mozc::Rect)rect layout:(Layout)layout scale:(CGFloat)scale {
  if (!_shadow) {
    _shadow = [[NSImageView alloc] initWithFrame:NSZeroRect];
    _shadow.imageScaling = NSImageScaleAxesIndependently;
    [self addSubview:_shadow];
  }
  if (_body != body) {
    [_body removeFromSuperview];
    _body = body;
    [self addSubview:body];
  }
  body.frame = NSMakeRect(rect.Left(), rect.Top(), rect.Width(), rect.Height());
  body.alphaValue = layout.opacity / 100.0;
  body.needsDisplay = YES;
  const auto &s = layout.shadow;
  auto pixels = [scale](CGFloat v) { return static_cast<int>(std::lround(v * scale)); };
  auto g = ComputeWindowShadowGeometry(pixels(rect.Width()), pixels(rect.Height()),
      pixels(s.size), pixels(s.distance), s.angle_degrees, pixels(layout.corner_radius));
  _shadow.hidden = !g.enabled() || s.opacity_percent == 0;
  if (_shadow.hidden) return;
  if (_geometry != g || _shadowOpacity != s.opacity_percent || _backingScale != scale) {
    _shadow.image = CreateShadowImage(g, s.opacity_percent, scale);
    _geometry = g;
    _shadowOpacity = s.opacity_percent;
    _backingScale = scale;
  }
  _shadow.frame = NSMakeRect(rect.Left() - g.left_margin / scale, rect.Top() - g.top_margin / scale,
                             g.width / scale, g.height / scale);
}
@end

// One example: a caption, the text being typed and the panel under it.
@interface MKPreviewExample : NSView
- (void)show:(BOOL)choosing config:(const config::Config &)config
      styles:(const RendererWindowStyles &)styles scale:(CGFloat)scale;
@end
@implementation MKPreviewExample {
  NSTextField *_caption;
  NSTextField *_preedit;
  MKPreviewBody *_body;
  NSView *_ruby;
  NSView *_tag;
  CandidateView *_list;
}
- (instancetype)initWithFrame:(NSRect)frame {
  if ((self = [super initWithFrame:frame])) {
    _caption = [NSTextField labelWithString:@""];
    _caption.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    _caption.textColor = NSColor.secondaryLabelColor;
    _preedit = [NSTextField labelWithString:@""];
    _body = [[MKPreviewBody alloc] initWithFrame:NSZeroRect];
    _ruby = CreateRubyView();
    _tag = CreateStatusView();
    _list = [[CandidateView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
    // The renderer's views clear their own corners, as in a window of their
    // own: each gets its own layer, so that this does not cut into the page.
    _ruby.wantsLayer = YES;
    _list.wantsLayer = YES;
    _tag.wantsLayer = YES;
    [self addSubview:_caption];
    [self addSubview:_preedit];
    [self addSubview:_body];
    [self addSubview:_tag];
  }
  return self;
}
- (BOOL)isFlipped { return YES; }
- (void)show:(BOOL)choosing config:(const config::Config &)config
      styles:(const RendererWindowStyles &)styles scale:(CGFloat)scale {
  // Without live conversion the text stays as typed until it is converted.
  const bool live = config.use_live_conversion();
  // While typing the list holds the suggestions. A conversion result comes
  // with the dictionary suggestions. One that only repeats the text is not
  // shown, so with live conversion the example is a phrase typed before.
  const bool listed = choosing || config.use_history_suggest() ||
                      (!live && config.use_dictionary_suggest());
  _caption.stringValue = choosing ? @"候補を選ぶとき" : @"入力中";
  [_caption sizeToFit];
  _caption.frameOrigin = NSMakePoint(0, 0);
  // The text in the application: converted, and underlined while composed.
  _preedit.attributedStringValue = [[NSAttributedString alloc]
      initWithString:choosing ? @"海上の雰囲気" : live ? @"会場の雰囲気" : @"かいじょうのふいんき"
          attributes:@{
            NSUnderlineStyleAttributeName : @(choosing ? NSUnderlineStyleThick : NSUnderlineStyleSingle),
            NSForegroundColorAttributeName : NSColor.textColor,
            NSFontAttributeName : [NSFont systemFontOfSize:15]
          }];
  [_preedit sizeToFit];
  _preedit.frameOrigin = NSMakePoint(0, NSMaxY(_caption.frame) + kCaptionGap);

  // The panel, put together as the renderer does (CandidateController::ShowPanel).
  const bool corrected = !choosing && live && config.use_spelling_correction();
  DetachFromRubyPanel(_ruby, _list);
  std::vector<NSRange> highlights;
  if (corrected) highlights.push_back(NSMakeRange(7, 2));
  const auto layout = LayoutRubyContent(_ruby, "かいじょうのふいんき", styles.ruby, false, 0, 0, highlights);
  NSSize tag = NSZeroSize;
  _tag.hidden = choosing || !config.show_conversion_status_indicator();
  if (!_tag.hidden) {
    tag = LayoutStatusContent(_tag, ConversionDisplayStatus::kZenz,
                              config.conversion_status_indicator_style(), false, true,
                              &styles.candidate).size;
  }
  const auto list = ExampleList(choosing, live, config.selection_shortcut());
  const CGFloat inset = PanelLeadingInset(styles.ruby);
  const auto arrange = [&](CGFloat minimum) {
    [_list setCandidateWindow:&list
                        style:(choosing ? styles.candidate : styles.suggestion)
                 cornerRadius:(choosing ? styles.candidate_radius : styles.suggestion_radius)];
    [_list setJoinEdge:1];
    [_list setPanelLookWithLeadingInset:inset background:styles.ruby.background_color];
    return [_list updateLayoutWithMinimumWidth:minimum];
  };
  NSSize list_size = listed ? arrange(0) : NSZeroSize;
  const NSSize reading = SetRubyPanel(
      _ruby, styles.ruby, corrected ? @"もしかして　入力 いん　補正後 んい" : nil,
      _tag.hidden ? 0 : tag.width + kStatusSpacing, list_size.width);
  NSSize whole = reading;
  if (listed) {
    if (reading.width > list_size.width) list_size = arrange(reading.width);
    SetRubyPanelJoinEdge(_ruby, 1);
    whole = AttachToRubyPanel(_ruby, _list, list_size, true);
    _list.needsDisplay = YES;
  } else {
    SetRubyPanelJoinEdge(_ruby, 0);
  }

  const CGFloat top = NSMaxY(_preedit.frame) + layout.composition_gap;
  const mozc::Rect panel(0, top, whole.width, whole.height);
  Layout body = layout.body;
  body.size = whole;
  // The body draws in the example's own coordinates.
  _body.frame = NSMakeRect(0, 0, std::max<CGFloat>(whole.width, NSMaxX(_preedit.frame)) + 40,
                           top + whole.height + 40);
  [_body show:_ruby rect:panel layout:body scale:scale];
  if (!_tag.hidden) {
    const CGFloat padding = std::ceil(RubyPanelHorizontalPadding(_ruby));
    const CGFloat middle = std::round(RubyPanelFirstLineMiddle(_ruby));
    _tag.frame = NSMakeRect(reading.width - padding - tag.width,
                            top + middle - std::floor(tag.height / 2), tag.width, tag.height);
    _tag.needsDisplay = YES;
  }
  self.frameSize = NSMakeSize(std::max({whole.width, NSMaxX(_preedit.frame), NSMaxX(_caption.frame)}),
                              top + whole.height);
}
@end

@implementation MKAppearancePreview {
  NSDictionary *_values;
  BOOL _dark;
  BOOL _resolved;
  config::Config _config;
  RendererWindowStyles _styles;
  MKPreviewExample *_typing;
  MKPreviewExample *_choosing;
}
- (instancetype)initWithFrame:(NSRect)frame {
  if ((self = [super initWithFrame:frame])) {
    self.wantsLayer = YES;
    self.layer.masksToBounds = YES;
    _typing = [[MKPreviewExample alloc] initWithFrame:NSZeroRect];
    _choosing = [[MKPreviewExample alloc] initWithFrame:NSZeroRect];
    [self addSubview:_typing];
    [self addSubview:_choosing];
  }
  return self;
}
- (BOOL)isFlipped { return YES; }
- (NSView *)hitTest:(NSPoint)point { return nil; }
- (void)viewDidChangeBackingProperties {
  [super viewDidChangeBackingProperties];
  self.needsLayout = YES;
}
- (void)updateWithValues:(NSDictionary<NSString *, id> *)values dark:(BOOL)dark {
  if ([_values isEqual:values] && dark == _dark) return;
  NSData *json = [NSJSONSerialization dataWithJSONObject:values options:0 error:nil];
  config::Config stored;
  if (!json || !google::protobuf::json::JsonStringToMessage(
          {static_cast<const char *>(json.bytes), json.length}, &stored).ok()) return;
  // What the renderer makes of these settings.
  _config = ApplyInputPanelDesign(stored);
  _styles = ResolveRendererWindowStyles(_config, dark ? SystemColorTheme::kDark : SystemColorTheme::kLight);
  _values = [values copy];
  _dark = dark;
  _resolved = YES;
  self.needsLayout = YES;
}
- (void)layout {
  [super layout];
  if (!_resolved || NSIsEmptyRect(self.bounds)) return;
  const CGFloat scale = self.window.backingScaleFactor ?: 1;
  [_typing show:NO config:_config styles:_styles scale:scale];
  [_choosing show:YES config:_config styles:_styles scale:scale];
  // Two columns, each starting at the same place whatever the other holds.
  _typing.frameOrigin = NSMakePoint(kMargin, kMargin);
  _choosing.frameOrigin = NSMakePoint(
      std::max(NSMaxX(_typing.frame) + kMargin * 2, std::floor(NSWidth(self.bounds) / 2)), kMargin);
}
@end
