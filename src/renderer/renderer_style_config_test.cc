// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "renderer/renderer_style_config.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <string>
#include <utility>

#include "config/config_handler.h"
#include "protocol/config.pb.h"
#include "protocol/renderer_style.pb.h"
#include "renderer/renderer_style_handler.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc::renderer {
namespace {

using config::Config;

class RendererStyleConfigTest : public testing::TestWithTempUserProfile {};

TEST_F(RendererStyleConfigTest, FontSizesSnapToTheChoices) {
  EXPECT_EQ(11u, SnapInputPanelFontSize(0));
  EXPECT_EQ(11u, SnapInputPanelFontSize(11));
  // A tie goes to the larger size.
  EXPECT_EQ(16u, SnapInputPanelFontSize(15));
  EXPECT_EQ(20u, SnapInputPanelFontSize(21));
  EXPECT_EQ(24u, SnapInputPanelFontSize(22));
  EXPECT_EQ(24u, SnapInputPanelFontSize(300));
  for (const uint32_t choice : kInputPanelFontSizes) {
    EXPECT_EQ(choice, SnapInputPanelFontSize(choice));
  }
  // The default of the setting is one of them, the standard size.
  EXPECT_EQ(RendererStyleHandler::kStandardFontSize,
            config::ConfigHandler::DefaultConfig().input_panel_font_size());
}

TEST_F(RendererStyleConfigTest, OneThemeAndFontForEveryWindow) {
  Config stored = config::ConfigHandler::DefaultConfig();
  stored.set_candidate_window_color_theme(Config::RENDERER_WINDOW_COLOR_DARK);
  stored.set_suggest_window_color_theme(Config::RENDERER_WINDOW_COLOR_LIGHT);
  stored.set_ruby_window_color_theme(Config::RENDERER_WINDOW_COLOR_CUSTOM);
  stored.set_input_panel_font_size(15);
  stored.set_candidate_window_font_name("Hiragino Mincho ProN");
  stored.set_suggest_window_font_name("Other");
  stored.set_ruby_window_font_name("Another");

  const Config design = ApplyInputPanelDesign(stored);
  EXPECT_EQ(Config::RENDERER_WINDOW_COLOR_DARK, design.candidate_window_color_theme());
  EXPECT_EQ(Config::RENDERER_WINDOW_COLOR_DARK, design.suggest_window_color_theme());
  EXPECT_EQ(Config::RENDERER_WINDOW_COLOR_DARK, design.ruby_window_color_theme());
  EXPECT_EQ(16u, design.input_panel_font_size());
  for (const std::string& font :
       {design.candidate_window_font_name(), design.suggest_window_font_name(),
        design.ruby_window_font_name()}) {
    EXPECT_EQ("Hiragino Mincho ProN", font);
  }
  // What is stored is left as it is.
  EXPECT_EQ(15u, stored.input_panel_font_size());
}

// The chosen size is the text of every window of the panel; spacing, corners
// and shadows keep their proportion to it.
TEST_F(RendererStyleConfigTest, EveryWindowFollowsTheFontSize) {
  Config stored = config::ConfigHandler::DefaultConfig();
  const RendererWindowStyles standard =
      ResolveRendererWindowStyles(ApplyInputPanelDesign(stored), SystemColorTheme::kLight);
  EXPECT_DOUBLE_EQ(14, standard.candidate.candidate_style().font_size());
  EXPECT_EQ(14u, standard.ruby.font_size);

  for (const uint32_t points : kInputPanelFontSizes) {
    SCOPED_TRACE(points);
    stored.set_input_panel_font_size(points);
    const RendererWindowStyles styles =
        ResolveRendererWindowStyles(ApplyInputPanelDesign(stored), SystemColorTheme::kLight);
    const double scale = points / 14.0;
    const auto scaled = [scale](double value) {
      return value <= 0 ? 0.0 : std::max(1.0, std::round(value * scale));
    };
    for (const RendererStyle* style : {&styles.candidate, &styles.suggestion}) {
      EXPECT_DOUBLE_EQ(points, style->candidate_style().font_size());
      EXPECT_DOUBLE_EQ(standard.candidate.description_style().font_size() * scale,
                       style->description_style().font_size());
      EXPECT_EQ(scaled(standard.candidate.scrollbar_width()), style->scrollbar_width());
      EXPECT_EQ(scaled(standard.candidate.infolist_style().window_width()),
                style->infolist_style().window_width());
      EXPECT_EQ(scaled(standard.candidate.footer_style().left_padding()),
                style->footer_style().left_padding());
    }
    // The reading's text; its spacing is scaled by the window that draws it.
    EXPECT_EQ(points, styles.ruby.font_size);
    EXPECT_EQ(standard.ruby.horizontal_padding, styles.ruby.horizontal_padding);
    EXPECT_EQ(scaled(standard.candidate_radius), styles.candidate_radius);
    EXPECT_EQ(scaled(standard.suggestion_radius), styles.suggestion_radius);
    for (const auto& [shadow, base] :
         {std::pair{styles.candidate_effect.shadow, standard.candidate_effect.shadow},
          std::pair{styles.suggestion_effect.shadow, standard.suggestion_effect.shadow},
          std::pair{styles.ruby.shadow, standard.ruby.shadow}}) {
      EXPECT_EQ(std::round(base.size * scale), shadow.size);
      EXPECT_EQ(std::round(base.distance * scale), shadow.distance);
      EXPECT_EQ(base.opacity_percent, shadow.opacity_percent);
    }
  }
}

TEST_F(RendererStyleConfigTest, LargerTextMakesALargerPanel) {
  Config stored = config::ConfigHandler::DefaultConfig();
  uint32_t previous_radius = 0;
  double previous_size = 0;
  for (const uint32_t points : kInputPanelFontSizes) {
    stored.set_input_panel_font_size(points);
    const RendererWindowStyles styles =
        ResolveRendererWindowStyles(ApplyInputPanelDesign(stored), SystemColorTheme::kLight);
    EXPECT_GT(styles.candidate.candidate_style().font_size(), previous_size);
    EXPECT_GE(styles.candidate_radius, previous_radius);
    previous_size = styles.candidate.candidate_style().font_size();
    previous_radius = styles.candidate_radius;
  }
}

TEST_F(RendererStyleConfigTest, OlderChoicesBecomeTheNearestOnes) {
  Config stored = config::ConfigHandler::DefaultConfig();
  // A palette of the user's own is no longer a theme.
  stored.set_candidate_window_color_theme(Config::RENDERER_WINDOW_COLOR_CUSTOM);
  stored.mutable_candidate_window_custom_color_palette();
  // The font of the versions before each window had its own.
  stored.clear_candidate_window_font_name();
  stored.set_candidate_ruby_font_name("Inherited");
  stored.set_ruby_window_placement_mode(Config::RUBY_WINDOW_FIXED_SCREEN);
  stored.set_candidate_window_opacity_percent(40);

  const Config design = ApplyInputPanelDesign(stored);
  EXPECT_EQ(Config::RENDERER_WINDOW_COLOR_AUTO, design.candidate_window_color_theme());
  EXPECT_FALSE(design.has_candidate_window_custom_color_palette());
  EXPECT_EQ("Inherited", design.candidate_window_font_name());
  EXPECT_NE(Config::RUBY_WINDOW_FIXED_SCREEN, design.ruby_window_placement_mode());
  EXPECT_EQ(100u, design.candidate_window_opacity_percent());
}

TEST_F(RendererStyleConfigTest, DisplaysFollowTheirFeatures) {
  Config stored = config::ConfigHandler::DefaultConfig();
  stored.set_show_live_conversion_ruby_window(false);
  stored.set_show_live_correction_window(false);
  for (const bool live : {false, true}) {
    for (const bool zenz : {false, true}) {
      stored.set_use_live_conversion(live);
      stored.set_use_zenz_live_correction(zenz);
      const Config design = ApplyInputPanelDesign(stored);
      EXPECT_TRUE(design.show_live_conversion_ruby_window());
      EXPECT_TRUE(design.show_live_correction_window());
    }
  }
}

TEST_F(RendererStyleConfigTest, TheRendererSeesAChangedConfig) {
  Config stored = config::ConfigHandler::DefaultConfig();
  stored.set_input_panel_font_size(15);
  config::ConfigHandler::SetConfig(stored);
  const auto first = GetRendererConfig();
  ASSERT_NE(nullptr, first);
#ifdef __APPLE__
  EXPECT_EQ(16u, first->input_panel_font_size());
  // The same stored config gives the same object.
  EXPECT_EQ(first, GetRendererConfig());
#else
  EXPECT_EQ(15u, first->input_panel_font_size());
#endif
  stored.set_input_panel_font_size(11);
  config::ConfigHandler::SetConfig(stored);
  EXPECT_EQ(11u, GetRendererConfig()->input_panel_font_size());
}

}  // namespace
}  // namespace mozc::renderer
