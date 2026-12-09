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

#include "renderer/renderer_style_config.h"

#include <algorithm>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <utility>
#include <string>

#include "config/config_handler.h"
#include "protocol/config.pb.h"
#include "protocol/renderer_command.pb.h"
#include "renderer/renderer_color_theme.h"
#include "renderer/renderer_style_handler.h"
#include "renderer/window_effect_util.h"

namespace mozc {
namespace renderer {
namespace {

using ColorTheme = config::Config::RendererWindowColorTheme;
using CandidatePalette = config::Config::CandidateWindowColorPalette;
using RubyPalette = config::Config::RubyWindowColorPalette;

constexpr uint32_t kMaxCornerRadius = 24;
constexpr uint32_t kMinWindowSizePercent = 80;
constexpr uint32_t kMaxWindowSizePercent = 300;
constexpr uint32_t kMinWindowOpacityPercent = 20;
constexpr uint32_t kMaxWindowOpacityPercent = 100;
constexpr uint32_t kMaxRubyHorizontalPadding = 40;
constexpr uint32_t kMaxRubyVerticalPadding = 24;
constexpr uint32_t kMaxRubyCompositionGap = 32;
constexpr uint32_t kMinFontWeight = 100;
constexpr uint32_t kMaxFontWeight = 900;
constexpr uint32_t kFontWeightStep = 100;

ColorTheme GetConfiguredCandidateWindowColorTheme(
    const config::Config& config) {
  if (config.has_candidate_window_color_theme()) {
    return config.candidate_window_color_theme();
  }
  if (config.has_use_dark_mode_candidate_window()) {
    return config.use_dark_mode_candidate_window()
               ? config::Config::RENDERER_WINDOW_COLOR_DARK
               : config::Config::RENDERER_WINDOW_COLOR_LIGHT;
  }
  return config::Config::RENDERER_WINDOW_COLOR_AUTO;
}

uint32_t ClampCornerRadius(uint32_t radius) {
  return std::clamp(radius, 0u, kMaxCornerRadius);
}

uint32_t ClampWindowSizePercent(uint32_t percent) {
  return std::clamp(percent, kMinWindowSizePercent, kMaxWindowSizePercent);
}

uint32_t ClampWindowOpacityPercent(uint32_t percent) {
  return std::clamp(percent, kMinWindowOpacityPercent,
                    kMaxWindowOpacityPercent);
}

uint32_t ClampRubyHorizontalPadding(uint32_t padding) {
  return std::clamp(padding, 0u, kMaxRubyHorizontalPadding);
}

uint32_t ClampRubyVerticalPadding(uint32_t padding) {
  return std::clamp(padding, 0u, kMaxRubyVerticalPadding);
}

uint32_t ClampRubyCompositionGap(uint32_t gap) {
  return std::clamp(gap, 0u, kMaxRubyCompositionGap);
}

uint32_t NormalizeFontWeight(uint32_t weight) {
  const uint32_t clamped =
      std::clamp(weight, kMinFontWeight, kMaxFontWeight);
  return ((clamped + kFontWeightStep / 2) / kFontWeightStep) *
         kFontWeightStep;
}

RendererStyleHandler::WindowShadowStyle BuildShadowStyle(
    uint32_t size, uint32_t opacity_percent, uint32_t angle_degrees,
    uint32_t distance) {
  RendererStyleHandler::WindowShadowStyle style;
  style.size = std::clamp(size, 0u, kMaxWindowShadowSize);
  style.opacity_percent =
      std::clamp(opacity_percent, 0u, kMaxWindowShadowOpacityPercent);
  style.angle_degrees = angle_degrees % 360u;
  style.distance = std::clamp(distance, 0u, kMaxWindowShadowDistance);
  return style;
}

RendererStyleHandler::CandidateWindowEffectStyle BuildCandidateEffectStyle(
    uint32_t opacity_percent, uint32_t shadow_size,
    uint32_t shadow_opacity_percent, uint32_t shadow_angle_degrees,
    uint32_t shadow_distance) {
  RendererStyleHandler::CandidateWindowEffectStyle style;
  style.opacity_percent = ClampWindowOpacityPercent(opacity_percent);
  style.shadow = BuildShadowStyle(shadow_size, shadow_opacity_percent,
                                  shadow_angle_degrees, shadow_distance);
  return style;
}

void ApplyPaletteToCandidateStyle(const CandidatePalette& palette,
                                  RendererStyle* style) {
  RendererStyleHandler::ApplyCandidateWindowCustomColors(
      palette.background_color(), palette.text_color(),
      palette.selected_background_color(), palette.selected_border_color(),
      palette.border_color(), palette.shortcut_text_color(),
      palette.shortcut_background_color(), palette.description_text_color(),
      palette.footer_text_color(), palette.footer_background_color(),
      palette.footer_border_color(), palette.scrollbar_background_color(),
      palette.scrollbar_indicator_color(), style);
}

void BuildCandidateLikeStyle(ColorTheme theme, const CandidatePalette& palette,
                             const std::string& font_name,
                             uint32_t font_weight, uint32_t size_percent,
                             RendererStyle* style) {
  RendererStyleHandler::GetDefaultRendererStyle(style);
  RendererStyleHandler::ApplyCandidateWindowTheme(
      theme == config::Config::RENDERER_WINDOW_COLOR_DARK, style);
  if (theme == config::Config::RENDERER_WINDOW_COLOR_CUSTOM) {
    ApplyPaletteToCandidateStyle(palette, style);
  }
  RendererStyleHandler::ApplyCandidateRubyFont(font_name, style);
  style->mutable_candidate_style()->set_font_weight(
      static_cast<int32_t>(NormalizeFontWeight(font_weight)));
  RendererStyleHandler::ApplyCandidateWindowSize(
      ClampWindowSizePercent(size_percent), style);
}

uint32_t RgbFromColor(const RendererStyle::RGBAColor& color,
                      uint32_t fallback) {
  if (!color.IsInitialized()) {
    return fallback;
  }
  return ((static_cast<uint32_t>(color.r()) & 0xff) << 16) |
         ((static_cast<uint32_t>(color.g()) & 0xff) << 8) |
         (static_cast<uint32_t>(color.b()) & 0xff);
}

RendererStyleHandler::RubyWindowStyle RubyStyleFromCandidateStyle(
    const RendererStyle& style, uint32_t corner_radius, uint32_t size_percent) {
  RendererStyleHandler::RubyWindowStyle ruby_style;
  ruby_style.corner_radius = corner_radius;
  ruby_style.size_percent = ClampWindowSizePercent(size_percent);
  if (style.has_border_color()) {
    ruby_style.border_color = RgbFromColor(style.border_color(),
                                           ruby_style.border_color);
  }
  if (style.candidate_style().has_background_color()) {
    ruby_style.background_color = RgbFromColor(
        style.candidate_style().background_color(), ruby_style.background_color);
  }
  if (style.candidate_style().has_foreground_color()) {
    ruby_style.text_color = RgbFromColor(style.candidate_style().foreground_color(),
                                         ruby_style.text_color);
  }
  return ruby_style;
}

RendererStyleHandler::RubyWindowStyle BuildRubyStyle(
    ColorTheme theme, const RubyPalette& palette, const RendererStyle& candidate_style,
    uint32_t corner_radius, uint32_t size_percent) {
  const uint32_t clamped_size_percent = ClampWindowSizePercent(size_percent);
  if (theme == config::Config::RENDERER_WINDOW_COLOR_FOLLOW_CANDIDATE) {
    return RubyStyleFromCandidateStyle(candidate_style, corner_radius,
                                      clamped_size_percent);
  }

  if (theme == config::Config::RENDERER_WINDOW_COLOR_CUSTOM) {
    RendererStyleHandler::RubyWindowStyle ruby_style;
    ruby_style.background_color = palette.background_color();
    ruby_style.text_color = palette.text_color();
    ruby_style.border_color = palette.border_color();
    ruby_style.corner_radius = corner_radius;
    ruby_style.size_percent = clamped_size_percent;
    return ruby_style;
  }

  RendererStyle preset_style;
  RendererStyleHandler::GetDefaultRendererStyle(&preset_style);
  RendererStyleHandler::ApplyCandidateWindowTheme(
      theme == config::Config::RENDERER_WINDOW_COLOR_DARK, &preset_style);
  return RubyStyleFromCandidateStyle(preset_style, corner_radius,
                                    clamped_size_percent);
}

}  // namespace

RendererWindowStyles ResolveRendererWindowStyles(
    const config::Config& settings, std::optional<SystemColorTheme> platform_theme) {
  const ColorTheme candidate_configured_theme =
      GetConfiguredCandidateWindowColorTheme(settings);
  const ColorTheme suggest_configured_theme =
      settings.suggest_window_color_theme();
  const ColorTheme ruby_configured_theme =
      settings.ruby_window_color_theme();

  // Read the platform appearance at most once per renderer update, and only
  // when AUTO is selected. This gives candidate/suggestion/ruby one coherent
  // appearance snapshot.
  SystemColorTheme system_color_theme = SystemColorTheme::kLight;
  if (candidate_configured_theme ==
          config::Config::RENDERER_WINDOW_COLOR_AUTO ||
      suggest_configured_theme ==
          config::Config::RENDERER_WINDOW_COLOR_AUTO ||
      ruby_configured_theme == config::Config::RENDERER_WINDOW_COLOR_AUTO) {
    system_color_theme = platform_theme.has_value()
                             ? *platform_theme
                             : GetSystemColorTheme();
  }

  const ColorTheme candidate_color_theme = ResolveRendererWindowColorTheme(
      candidate_configured_theme, system_color_theme);
  const ColorTheme suggest_color_theme =
      ResolveDependentRendererWindowColorTheme(
          suggest_configured_theme, candidate_color_theme, system_color_theme);
  // Keep FOLLOW_CANDIDATE distinct here: ruby copies the already-built
  // candidate style, including a custom candidate palette.
  const ColorTheme ruby_color_theme =
      ruby_configured_theme ==
              config::Config::RENDERER_WINDOW_COLOR_FOLLOW_CANDIDATE
          ? ruby_configured_theme
          : ResolveRendererWindowColorTheme(ruby_configured_theme,
                                            system_color_theme);

  // Keep existing users' common font until they save independent choices.
  // A present but empty per-window font deliberately selects the system font.
  const std::string& legacy_font = settings.candidate_ruby_font_name();
  const std::string candidate_font =
      settings.has_candidate_window_font_name()
          ? settings.candidate_window_font_name()
          : legacy_font;
  const std::string suggest_font =
      settings.has_suggest_window_font_name()
          ? settings.suggest_window_font_name()
          : legacy_font;
  const std::string ruby_font =
      settings.has_ruby_window_font_name()
          ? settings.ruby_window_font_name()
          : legacy_font;

  RendererStyle candidate_style;
  BuildCandidateLikeStyle(candidate_color_theme,
                          settings.candidate_window_custom_color_palette(),
                          candidate_font,
                          settings.candidate_window_font_weight(),
                          settings.candidate_window_size_percent(),
                          &candidate_style);

  const bool suggest_follows_candidate =
      settings.suggest_window_color_theme() ==
      config::Config::RENDERER_WINDOW_COLOR_FOLLOW_CANDIDATE;
  RendererStyle suggestion_style;
  BuildCandidateLikeStyle(
      suggest_color_theme,
      suggest_follows_candidate
          ? settings.candidate_window_custom_color_palette()
          : settings.suggest_window_custom_color_palette(),
      suggest_font,
      settings.suggest_window_font_weight(),
      settings.suggest_window_size_percent(), &suggestion_style);

  const uint32_t candidate_corner_radius =
      ClampCornerRadius(settings.candidate_window_custom_corner_radius());
  const uint32_t suggestion_corner_radius =
      ClampCornerRadius(settings.suggest_window_custom_corner_radius());
  const uint32_t ruby_corner_radius =
      ClampCornerRadius(settings.ruby_window_custom_corner_radius());

  RendererStyleHandler::RubyWindowStyle ruby_style = BuildRubyStyle(
      ruby_color_theme, settings.ruby_window_custom_color_palette(),
      candidate_style, ruby_corner_radius,
      settings.ruby_window_size_percent());
  ruby_style.enabled =
      settings.show_live_conversion_ruby_window();
  ruby_style.corner_radius = ruby_corner_radius;
  ruby_style.size_percent =
      ClampWindowSizePercent(settings.ruby_window_size_percent());
  ruby_style.font_weight =
      NormalizeFontWeight(settings.ruby_window_font_weight());
  ruby_style.font_name = ruby_font;
  ruby_style.opacity_percent =
      ClampWindowOpacityPercent(settings.ruby_window_opacity_percent());
  ruby_style.horizontal_padding = ClampRubyHorizontalPadding(
      settings.ruby_window_horizontal_padding());
  ruby_style.vertical_padding = ClampRubyVerticalPadding(
      settings.ruby_window_vertical_padding());
  ruby_style.composition_gap = ClampRubyCompositionGap(
      settings.ruby_window_composition_gap());
  ruby_style.shadow = BuildShadowStyle(
      settings.ruby_window_shadow_size(),
      settings.ruby_window_shadow_opacity_percent(),
      settings.ruby_window_shadow_angle_degrees(),
      settings.ruby_window_shadow_distance());

  const RendererStyleHandler::CandidateWindowEffectStyle
      candidate_effect_style = BuildCandidateEffectStyle(
          settings.candidate_window_opacity_percent(),
          settings.candidate_window_shadow_size(),
          settings.candidate_window_shadow_opacity_percent(),
          settings.candidate_window_shadow_angle_degrees(),
          settings.candidate_window_shadow_distance());
  const RendererStyleHandler::CandidateWindowEffectStyle
      suggestion_effect_style = BuildCandidateEffectStyle(
          settings.suggest_window_opacity_percent(),
          settings.suggest_window_shadow_size(),
          settings.suggest_window_shadow_opacity_percent(),
          settings.suggest_window_shadow_angle_degrees(),
          settings.suggest_window_shadow_distance());

  // The continuation window is a ruby window with its own settings. A preset
  // theme is drawn fainter; custom colors are the user's as they are.
  const ColorTheme continuation_theme = settings.continuation_window_color_theme();
  RendererStyleHandler::RubyWindowStyle continuation_style;
  if (continuation_theme == config::Config::RENDERER_WINDOW_COLOR_FOLLOW_CANDIDATE) {
    continuation_style = RendererStyleHandler::FaintRubyWindowStyle(ruby_style);
  } else {
    continuation_style = BuildRubyStyle(
        ResolveRendererWindowColorTheme(
            continuation_theme,
            continuation_theme == config::Config::RENDERER_WINDOW_COLOR_AUTO
                ? (platform_theme.has_value() ? *platform_theme : GetSystemColorTheme())
                : SystemColorTheme::kLight),
        settings.continuation_window_custom_color_palette(), candidate_style, 0, 100);
    if (continuation_theme != config::Config::RENDERER_WINDOW_COLOR_CUSTOM) {
      continuation_style = RendererStyleHandler::FaintRubyWindowStyle(continuation_style);
    }
  }
  continuation_style.enabled = true;
  continuation_style.corner_radius =
      ClampCornerRadius(settings.continuation_window_custom_corner_radius());
  continuation_style.size_percent =
      ClampWindowSizePercent(settings.continuation_window_size_percent());
  continuation_style.font_weight =
      NormalizeFontWeight(settings.continuation_window_font_weight());
  continuation_style.font_name = settings.has_continuation_window_font_name()
                                     ? settings.continuation_window_font_name()
                                     : ruby_font;
  continuation_style.opacity_percent =
      ClampWindowOpacityPercent(settings.continuation_window_opacity_percent());
  continuation_style.horizontal_padding =
      ClampRubyHorizontalPadding(settings.continuation_window_horizontal_padding());
  continuation_style.vertical_padding =
      ClampRubyVerticalPadding(settings.continuation_window_vertical_padding());
  continuation_style.composition_gap =
      ClampRubyCompositionGap(settings.continuation_window_composition_gap());
  continuation_style.shadow = BuildShadowStyle(
      settings.continuation_window_shadow_size(),
      settings.continuation_window_shadow_opacity_percent(),
      settings.continuation_window_shadow_angle_degrees(),
      settings.continuation_window_shadow_distance());

  return {std::move(candidate_style), std::move(suggestion_style), std::move(ruby_style),
          candidate_corner_radius, suggestion_corner_radius, candidate_effect_style,
          suggestion_effect_style, std::move(continuation_style)};
}

uint32_t SnapInputPanelSizePercent(uint32_t percent) {
  uint32_t nearest = 100;
  uint32_t distance = UINT32_MAX;
  for (const uint32_t step : kInputPanelSizePercents) {
    const uint32_t d = step > percent ? step - percent : percent - step;
    // A tie goes to the larger size.
    if (d <= distance) {
      distance = d;
      nearest = step;
    }
  }
  return nearest;
}

config::Config ApplyInputPanelDesign(const config::Config& stored) {
  config::Config design = stored;
  // What remains a setting.
  ColorTheme theme = GetConfiguredCandidateWindowColorTheme(stored);
  if (theme != config::Config::RENDERER_WINDOW_COLOR_LIGHT &&
      theme != config::Config::RENDERER_WINDOW_COLOR_DARK) {
    theme = config::Config::RENDERER_WINDOW_COLOR_AUTO;
  }
  const uint32_t size = SnapInputPanelSizePercent(stored.candidate_window_size_percent());
  const std::string font = stored.has_candidate_window_font_name()
                               ? stored.candidate_window_font_name()
                               : stored.candidate_ruby_font_name();

  design.set_candidate_window_color_theme(theme);
  design.set_suggest_window_color_theme(theme);
  design.set_ruby_window_color_theme(theme);
  design.clear_continuation_window_color_theme();
  design.clear_candidate_window_custom_color_palette();
  design.clear_suggest_window_custom_color_palette();
  design.clear_ruby_window_custom_color_palette();
  design.clear_continuation_window_custom_color_palette();

  design.set_candidate_window_size_percent(size);
  design.set_suggest_window_size_percent(size);
  design.set_ruby_window_size_percent(size);
  design.set_continuation_window_size_percent(size);

  design.set_candidate_window_font_name(font);
  design.set_suggest_window_font_name(font);
  design.set_ruby_window_font_name(font);
  design.set_continuation_window_font_name(font);
  design.clear_candidate_window_font_weight();
  design.clear_suggest_window_font_weight();
  design.clear_ruby_window_font_weight();
  design.clear_continuation_window_font_weight();

  // The fixed design.
  design.clear_candidate_window_custom_corner_radius();
  design.clear_suggest_window_custom_corner_radius();
  design.clear_ruby_window_custom_corner_radius();
  design.clear_continuation_window_custom_corner_radius();
  design.set_candidate_window_opacity_percent(100);
  design.set_suggest_window_opacity_percent(100);
  design.set_ruby_window_opacity_percent(100);
  design.set_continuation_window_opacity_percent(100);
  design.clear_candidate_window_shadow_size();
  design.clear_candidate_window_shadow_opacity_percent();
  design.clear_candidate_window_shadow_angle_degrees();
  design.clear_candidate_window_shadow_distance();
  design.clear_suggest_window_shadow_size();
  design.clear_suggest_window_shadow_opacity_percent();
  design.clear_suggest_window_shadow_angle_degrees();
  design.clear_suggest_window_shadow_distance();
  design.clear_ruby_window_shadow_size();
  design.clear_ruby_window_shadow_opacity_percent();
  design.clear_ruby_window_shadow_angle_degrees();
  design.clear_ruby_window_shadow_distance();
  design.clear_continuation_window_shadow_size();
  design.clear_continuation_window_shadow_opacity_percent();
  design.clear_continuation_window_shadow_angle_degrees();
  design.clear_continuation_window_shadow_distance();
  design.clear_ruby_window_horizontal_padding();
  design.clear_ruby_window_vertical_padding();
  design.clear_ruby_window_composition_gap();
  design.clear_continuation_window_horizontal_padding();
  design.clear_continuation_window_vertical_padding();
  design.clear_continuation_window_composition_gap();
  design.clear_ruby_window_placement_mode();
  design.clear_ruby_window_fixed_x_percent();
  design.clear_ruby_window_fixed_y_percent();
  design.clear_ruby_window_fixed_offset_x();
  design.clear_ruby_window_fixed_offset_y();
  design.clear_ruby_window_fixed_wrap_width_percent();
  design.clear_conversion_status_indicator_style();
  if (size != 100) {
    // The state tag of vertical writing, a window of its own, grows and
    // shrinks with the rest. In the panel it follows the panel's text.
    auto* tag = design.mutable_conversion_status_indicator_style();
    const auto scaled = [size](uint32_t value) { return (value * size + 50) / 100; };
    tag->set_width(scaled(tag->width()));
    tag->set_height(scaled(tag->height()));
    tag->set_font_size(scaled(tag->font_size()));
    tag->set_corner_radius(scaled(tag->corner_radius()));
    tag->set_gap(scaled(tag->gap()));
  }

  // A display follows its feature.
  design.set_show_live_conversion_ruby_window(true);
  design.set_show_live_correction_window(true);
  design.set_show_conversion_status_indicator(stored.use_live_conversion() &&
                                              stored.use_zenz_live_correction());
  return design;
}

std::shared_ptr<const config::Config> GetRendererConfig() {
  std::shared_ptr<const config::Config> stored = config::ConfigHandler::GetSharedConfig();
#ifdef __APPLE__
  // The shared config is replaced, never changed in place: keep the design
  // made from the one last seen.
  static std::mutex mutex;
  static std::shared_ptr<const config::Config> source;
  static std::shared_ptr<const config::Config> design;
  std::lock_guard<std::mutex> lock(mutex);
  if (stored == nullptr) return stored;
  if (source != stored || design == nullptr) {
    design = std::make_shared<const config::Config>(ApplyInputPanelDesign(*stored));
    source = stored;
  }
  return design;
#else
  return stored;
#endif
}

static void UpdateRendererStyleFromConfigImpl(std::optional<SystemColorTheme> theme) {
  config::ConfigHandler::Reload();
  const auto styles = ResolveRendererWindowStyles(*GetRendererConfig(), theme);
  RendererStyleHandler::SetRendererWindowStyles(
      styles.candidate, styles.suggestion, styles.ruby, styles.candidate_radius,
      styles.suggestion_radius, styles.candidate_effect, styles.suggestion_effect);
  RendererStyleHandler::SetContinuationWindowStyle(styles.continuation);
}

void UpdateRendererStyleFromConfig() {
  UpdateRendererStyleFromConfigImpl(std::nullopt);
}

void UpdateRendererStyleFromConfig(SystemColorTheme system_color_theme) {
  UpdateRendererStyleFromConfigImpl(system_color_theme);
}

}  // namespace renderer
}  // namespace mozc
