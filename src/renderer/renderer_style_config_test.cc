// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "renderer/renderer_style_config.h"

#include "config/config_handler.h"
#include "protocol/config.pb.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc::renderer {
namespace {

using config::Config;

class RendererStyleConfigTest : public testing::TestWithTempUserProfile {};

TEST_F(RendererStyleConfigTest, SizesSnapToTheThreeChoices) {
  EXPECT_EQ(85u, SnapInputPanelSizePercent(0));
  EXPECT_EQ(85u, SnapInputPanelSizePercent(92));
  EXPECT_EQ(100u, SnapInputPanelSizePercent(93));
  EXPECT_EQ(100u, SnapInputPanelSizePercent(112));
  EXPECT_EQ(125u, SnapInputPanelSizePercent(113));
  EXPECT_EQ(125u, SnapInputPanelSizePercent(300));
  for (const uint32_t choice : kInputPanelSizePercents) {
    EXPECT_EQ(choice, SnapInputPanelSizePercent(choice));
  }
}

TEST_F(RendererStyleConfigTest, OneThemeSizeAndFontForEveryWindow) {
  Config stored = config::ConfigHandler::DefaultConfig();
  stored.set_candidate_window_color_theme(Config::RENDERER_WINDOW_COLOR_DARK);
  stored.set_suggest_window_color_theme(Config::RENDERER_WINDOW_COLOR_LIGHT);
  stored.set_ruby_window_color_theme(Config::RENDERER_WINDOW_COLOR_CUSTOM);
  stored.set_candidate_window_size_percent(150);
  stored.set_suggest_window_size_percent(70);
  stored.set_ruby_window_size_percent(200);
  stored.set_candidate_window_font_name("Hiragino Mincho ProN");
  stored.set_suggest_window_font_name("Other");
  stored.set_ruby_window_font_name("Another");

  const Config design = ApplyInputPanelDesign(stored);
  EXPECT_EQ(Config::RENDERER_WINDOW_COLOR_DARK, design.candidate_window_color_theme());
  EXPECT_EQ(Config::RENDERER_WINDOW_COLOR_DARK, design.suggest_window_color_theme());
  EXPECT_EQ(Config::RENDERER_WINDOW_COLOR_DARK, design.ruby_window_color_theme());
  EXPECT_FALSE(design.has_continuation_window_color_theme());
  for (const uint32_t size :
       {design.candidate_window_size_percent(), design.suggest_window_size_percent(),
        design.ruby_window_size_percent(), design.continuation_window_size_percent()}) {
    EXPECT_EQ(125u, size);
  }
  for (const std::string& font :
       {design.candidate_window_font_name(), design.suggest_window_font_name(),
        design.ruby_window_font_name(), design.continuation_window_font_name()}) {
    EXPECT_EQ("Hiragino Mincho ProN", font);
  }
  // What is stored is left as it is.
  EXPECT_EQ(150u, stored.candidate_window_size_percent());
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
  stored.mutable_conversion_status_indicator_style()->set_placement(
      Config::CONVERSION_STATUS_PREEDIT_BELOW);

  const Config design = ApplyInputPanelDesign(stored);
  EXPECT_EQ(Config::RENDERER_WINDOW_COLOR_AUTO, design.candidate_window_color_theme());
  EXPECT_FALSE(design.has_candidate_window_custom_color_palette());
  EXPECT_EQ("Inherited", design.candidate_window_font_name());
  EXPECT_NE(Config::RUBY_WINDOW_FIXED_SCREEN, design.ruby_window_placement_mode());
  EXPECT_EQ(100u, design.candidate_window_opacity_percent());
  EXPECT_FALSE(design.has_conversion_status_indicator_style());
}

TEST_F(RendererStyleConfigTest, DisplaysFollowTheirFeatures) {
  Config stored = config::ConfigHandler::DefaultConfig();
  stored.set_show_live_conversion_ruby_window(false);
  stored.set_show_live_correction_window(false);
  for (const bool live : {false, true}) {
    for (const bool zenz : {false, true}) {
      for (const bool shown : {false, true}) {
        stored.set_use_live_conversion(live);
        stored.set_use_zenz_live_correction(zenz);
        stored.set_show_conversion_status_indicator(shown);
        const Config design = ApplyInputPanelDesign(stored);
        EXPECT_TRUE(design.show_live_conversion_ruby_window());
        EXPECT_TRUE(design.show_live_correction_window());
        EXPECT_EQ(live && zenz, design.show_conversion_status_indicator());
      }
    }
  }
}

TEST_F(RendererStyleConfigTest, TheTagOfVerticalWritingFollowsTheSize) {
  Config stored = config::ConfigHandler::DefaultConfig();
  const auto standard = Config::ConversionStatusIndicatorStyle::default_instance();
  stored.set_candidate_window_size_percent(125);
  const auto large = ApplyInputPanelDesign(stored).conversion_status_indicator_style();
  EXPECT_EQ(70u, large.width());
  EXPECT_EQ(28u, large.height());
  EXPECT_EQ(14u, large.font_size());
  stored.set_candidate_window_size_percent(85);
  const auto small = ApplyInputPanelDesign(stored).conversion_status_indicator_style();
  EXPECT_LT(small.height(), standard.height());
  EXPECT_LT(small.font_size(), standard.font_size());
}

TEST_F(RendererStyleConfigTest, TheRendererSeesAChangedConfig) {
  Config stored = config::ConfigHandler::DefaultConfig();
  stored.set_candidate_window_size_percent(150);
  config::ConfigHandler::SetConfig(stored);
  const auto first = GetRendererConfig();
  ASSERT_NE(nullptr, first);
#ifdef __APPLE__
  EXPECT_EQ(125u, first->candidate_window_size_percent());
  // The same stored config gives the same object.
  EXPECT_EQ(first, GetRendererConfig());
#else
  EXPECT_EQ(150u, first->candidate_window_size_percent());
#endif
  stored.set_candidate_window_size_percent(85);
  config::ConfigHandler::SetConfig(stored);
  EXPECT_EQ(85u, GetRendererConfig()->candidate_window_size_percent());
}

}  // namespace
}  // namespace mozc::renderer
