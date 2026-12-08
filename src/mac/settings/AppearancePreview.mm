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
#include "renderer/window_util.h"

namespace {
namespace commands = mozc::commands;
namespace config = mozc::config;
using mozc::renderer::ComputeWindowShadowGeometry;
using mozc::renderer::ConversionDisplayStatus;
using mozc::renderer::PlaceConversionStatusIndicator;
using mozc::renderer::RendererWindowStyles;
using mozc::renderer::ResolveRendererWindowStyles;
using mozc::renderer::SystemColorTheme;
using mozc::renderer::WindowShadowGeometry;
using mozc::renderer::WindowUtil;
using mozc::renderer::mac::CreateRubyView;
using mozc::renderer::mac::CreateShadowImage;
using mozc::renderer::mac::CreateStatusView;
using mozc::renderer::mac::LayoutRubyContent;
using mozc::renderer::mac::LayoutStatusContent;
using Layout = mozc::renderer::mac::WindowContentLayout;

commands::CandidateWindow ExampleCandidates(commands::Category category,
                                             config::Config::SelectionShortcut shortcuts) {
  commands::CandidateWindow list;
  list.set_category(category);
  list.set_size(12);
  list.set_position(0);
  if (category == commands::SUGGESTION) {
    list.mutable_footer()->set_label("Tabキーで選択");
  } else {
    list.set_focused_index(0);
    list.mutable_footer()->set_index_visible(true);
  }
  const char *values[] = {"今日", "京", "きょう"};
  const char *predictions[] = {"今日は", "今日の予定", "今日も"};
  for (int i = 0; i < 3; ++i) {
    auto *row = list.add_candidate();
    row->set_index(i);
    row->set_id(i);
    row->set_value(category == commands::CONVERSION ? values[i] : predictions[i]);
    if (category != commands::SUGGESTION && shortcuts != config::Config::NO_SHORTCUT) {
      row->mutable_annotation()->set_shortcut(
          std::string(1, shortcuts == config::Config::SHORTCUT_123456789 ? '1' + i : "asd"[i]));
    }
    if (category == commands::CONVERSION && i == 2) row->mutable_annotation()->set_description("ひらがな");
  }
  return list;
}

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

@implementation MKAppearancePreview {
  NSDictionary *_values;
  NSString *_kind;
  NSString *_state;
  BOOL _dark;
  config::Config _config;
  RendererWindowStyles _styles;
  MKPreviewBody *_mainBody;
  MKPreviewBody *_rubyBody;
  CandidateView *_candidates;
  NSView *_ruby;
  NSView *_indicator;
  NSTextField *_preedit;
}
- (instancetype)initWithFrame:(NSRect)frame {
  if ((self = [super initWithFrame:frame])) {
    self.wantsLayer = YES;
    self.layer.masksToBounds = YES;
    _mainBody = [[MKPreviewBody alloc] initWithFrame:NSZeroRect];
    _rubyBody = [[MKPreviewBody alloc] initWithFrame:NSZeroRect];
    _preedit = [NSTextField labelWithString:@""];
    [self addSubview:_preedit];
    [self addSubview:_rubyBody];
    [self addSubview:_mainBody];
  }
  return self;
}
- (BOOL)isFlipped { return YES; }
- (NSView *)hitTest:(NSPoint)point { return nil; }
- (void)viewDidChangeBackingProperties {
  [super viewDidChangeBackingProperties];
  self.needsLayout = YES;
}
- (void)updateWithValues:(NSDictionary<NSString *, id> *)values kind:(NSString *)kind
                   state:(NSString *)state dark:(BOOL)dark {
  if ([_values isEqual:values] && [_kind isEqual:kind] && [_state isEqual:state] && dark == _dark) return;
  NSMutableDictionary *fields = [NSMutableDictionary dictionary];
  for (NSString *key in values) {
    NSArray<NSString *> *path = [key componentsSeparatedByString:@"."];
    if (path.count == 1) fields[key] = values[key];
    else {
      NSMutableDictionary *nested = fields[path.firstObject];
      if (!nested) fields[path.firstObject] = nested = [NSMutableDictionary dictionary];
      nested[path.lastObject] = values[key];
    }
  }
  NSData *json = [NSJSONSerialization dataWithJSONObject:fields options:0 error:nil];
  config::Config config;
  if (!json || !google::protobuf::json::JsonStringToMessage(
          {static_cast<const char *>(json.bytes), json.length}, &config).ok()) return;
  _config = std::move(config);
  if (![kind isEqual:@"statusSample"]) {
    _styles = ResolveRendererWindowStyles(_config, dark ? SystemColorTheme::kDark : SystemColorTheme::kLight);
  }
  _values = [values copy];
  _kind = [kind copy];
  _state = [state copy];
  _dark = dark;
  self.needsLayout = YES;
}
- (void)layout {
  [super layout];
  if (!_kind || NSIsEmptyRect(self.bounds)) return;
  const int width = NSWidth(self.bounds), height = NSHeight(self.bounds);
  const mozc::Rect area(0, 0, width, height);
  const CGFloat scale = self.window.backingScaleFactor ?: 1;
  const bool status = [_kind isEqual:@"status"];
  const bool sample = [_kind isEqual:@"statusSample"];
  const bool ruby = [_kind isEqual:@"ruby"];
  // The offer after a commit: a ruby window above the caret, after text
  // that is no longer being composed.
  const bool continuation = [_kind isEqual:@"continuation"];
  const bool suggest = [_kind isEqual:@"suggest"];
  const bool fixed = _config.ruby_window_placement_mode() == config::Config::RUBY_WINDOW_FIXED_SCREEN;
  _preedit.hidden = sample;
  NSString *composition = @"今日";
  if (ruby || status) {
    composition = ruby && fixed ? @"今日はいい天気なので、公園まで歩いていきます" : @"今日はいい天気です";
    if (status && [_state isEqual:@"reading"]) composition = @"きょうはいいてんきです";
  } else if (suggest) {
    composition = [_state isEqual:@"prediction"] ? @"今日は" : @"きょう";
  } else if (continuation) {
    composition = @"いつもお世話に";
  }
  _preedit.attributedStringValue = [[NSAttributedString alloc]
      initWithString:composition attributes:@{NSUnderlineStyleAttributeName:
                                                  @(continuation ? NSUnderlineStyleNone : NSUnderlineStyleSingle),
                                              NSForegroundColorAttributeName: NSColor.textColor,
                                              NSFontAttributeName: [NSFont systemFontOfSize:NSFont.systemFontSize]}];
  [_preedit sizeToFit];
  const int text_width = std::ceil(NSWidth(_preedit.frame));
  const mozc::Rect preedit(std::clamp(width - text_width, 0, width / 3),
                           ruby || status || continuation ? height / 2 : 14,
                           text_width, std::ceil(NSHeight(_preedit.frame)));
  _preedit.frameOrigin = NSMakePoint(preedit.Left(), preedit.Top());
  _mainBody.frame = _rubyBody.frame = self.bounds;
  _mainBody.bounds = self.bounds;
  _rubyBody.hidden = YES;
  _mainBody.hidden = YES;
  mozc::Rect ruby_rect;
  if (continuation) {
    if (!_ruby) _ruby = CreateRubyView();
    const auto layout = LayoutRubyContent(_ruby, "なっております。", _styles.continuation, false, 0, 0);
    const mozc::Rect caret(preedit.Right(), preedit.Top(), 0, preedit.Height());
    // Under the caret, as the renderer places it in horizontal writing.
    bool below = true;
    if (WindowUtil::GetPanelWindowRect(caret, mozc::Size(layout.body.size.width, layout.body.size.height),
                                       layout.composition_gap, area, &ruby_rect, &below)) {
      _rubyBody.hidden = NO;
      [_rubyBody show:_ruby rect:ruby_rect layout:layout.body scale:scale];
    }
    return;
  }
  if (ruby || (status && _config.show_live_conversion_ruby_window())) {
    if (!_ruby) _ruby = CreateRubyView();
    const int wrap = fixed ? std::max(1, int(width * std::clamp(
        _config.ruby_window_fixed_wrap_width_percent(), 40u, 100u) / 100.0)) : 0;
    const auto layout = LayoutRubyContent(_ruby, ruby && fixed
        ? "きょうはいいてんきなので、こうえんまであるいていきます" : "きょうはいいてんきです", _styles.ruby,
                                          false, wrap, fixed ? int(height * .9) : 0);
    const mozc::Size size(layout.body.size.width, layout.body.size.height);
    const bool placed = fixed ? WindowUtil::GetFixedRubyWindowRect(area, size,
        _config.ruby_window_fixed_x_percent(), _config.ruby_window_fixed_y_percent(),
        mozc::Point(_config.ruby_window_fixed_offset_x(), _config.ruby_window_fixed_offset_y()), &ruby_rect)
        : WindowUtil::GetRubyWindowRect(preedit, size, layout.composition_gap, area, nullptr, &ruby_rect);
    if (placed) {
      _rubyBody.hidden = NO;
      [_rubyBody show:_ruby rect:ruby_rect layout:layout.body scale:scale];
    }
    if (ruby) return;
  }
  if (status || sample) {
    if (!sample && !_config.show_conversion_status_indicator()) return;
    if (!_indicator) _indicator = CreateStatusView();
    ConversionDisplayStatus state = ConversionDisplayStatus::kReading;
    if ([_state isEqual:@"mozc"]) state = ConversionDisplayStatus::kMozc;
    if ([_state isEqual:@"pending"]) state = ConversionDisplayStatus::kZenzPending;
    if ([_state isEqual:@"zenz"]) state = ConversionDisplayStatus::kZenz;
    const auto &style = _config.conversion_status_indicator_style();
    const auto layout = LayoutStatusContent(_indicator, state, style, false);
    if (sample) {
      const auto &s = layout.shadow;
      const auto g = ComputeWindowShadowGeometry(layout.size.width, layout.size.height,
          s.opacity_percent ? s.size : 0, s.distance, s.angle_degrees, layout.corner_radius);
      const CGFloat w = layout.size.width + g.left_margin + g.right_margin;
      const CGFloat h = layout.size.height + g.top_margin + g.bottom_margin;
      const CGFloat zoom = std::min({CGFloat(1), width / w, height / h});
      if (zoom <= 0) return;
      _mainBody.bounds = NSMakeRect(0, 0, width / zoom, height / zoom);
      mozc::Rect rect((width / zoom - w) / 2 + g.left_margin, (height / zoom - h) / 2 + g.top_margin,
                      layout.size.width, layout.size.height);
      _mainBody.hidden = NO;
      [_mainBody show:_indicator rect:rect layout:layout scale:scale];
      return;
    }
    mozc::Rect target;
    if (PlaceConversionStatusIndicator(preedit, _rubyBody.hidden ? nullptr : &ruby_rect, nullptr,
        area, mozc::Size(layout.size.width, layout.size.height), false, style, &target)) {
      _mainBody.hidden = NO;
      [_mainBody show:_indicator rect:target layout:layout scale:scale];
    }
    return;
  }
  commands::Category category = commands::CONVERSION;
  if (suggest) category = [_state isEqual:@"prediction"] ? commands::PREDICTION : commands::SUGGESTION;
  const auto list = ExampleCandidates(category, _config.selection_shortcut());
  const auto &effect = suggest ? _styles.suggestion_effect : _styles.candidate_effect;
  const CGFloat radius = suggest ? _styles.suggestion_radius : _styles.candidate_radius;
  if (!_candidates) _candidates = [[CandidateView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
  [_candidates setCandidateWindow:&list style:(suggest ? _styles.suggestion : _styles.candidate)
                     cornerRadius:radius];
  const NSSize size = [_candidates updateLayout];
  mozc::Rect target = WindowUtil::GetWindowRectForMainWindowFromTargetPointAndPreedit(
      mozc::Point(preedit.Left(), preedit.Bottom()), preedit, mozc::Size(size.width, size.height),
      [_candidates candidateAnchorOffset], area, false);
  _mainBody.hidden = NO;
  [_mainBody show:_candidates rect:target layout:Layout{size, radius, effect.opacity_percent, effect.shadow}
            scale:scale];
}
@end
