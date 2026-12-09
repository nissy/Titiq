// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "renderer/mac/live_reading.h"
#import <CoreText/CoreText.h>
#include <algorithm>
#include <cmath>
#import "renderer/mac/CorrectionWindow.h"
#import "renderer/mac/WindowContent.h"
#include "testing/gunit.h"

namespace mozc::renderer::mac {
namespace {
// Exercise real panel sizing and placement without ordering a test window in
// front of the user's active application.
class TestPanel : public CorrectionWindow {
 public:
  void Show() override { shown = true; }
  void Hide() override { shown = false; }
  bool IsVisible() override { return shown; }
  NSAttributedString* label() { return [view_ valueForKey:@"label"]; }

 private:
  bool shown = false;
};

TEST(LiveReadingTest, PanelPointsToWrappedWordAndAvoidsOtherWindows) {
  [NSApplication sharedApplication];
  TestPanel panel;
  NSString* detail = @"もしかして　入力 いん　補正後 んい";
  const NSRect work = NSMakeRect(0, 0, 800, 600);
  const NSRect word = NSMakeRect(310, 230, 40, 18);
  panel.Update(detail, {}, word, work, {});
  ASSERT_TRUE(panel.IsVisible());
  const NSRect below = panel.GetWindowFrame();
  EXPECT_LT(NSMaxY(below), NSMinY(word));
  EXPECT_LT(NSMinX(below), NSMidX(word));
  EXPECT_GT(NSMaxX(below), NSMidX(word));
  const NSRect candidate = NSMakeRect(0, 0, 800, NSMaxY(below));
  panel.Update(detail, {}, word, work, {candidate});
  ASSERT_TRUE(panel.IsVisible());
  EXPECT_GT(NSMinY(panel.GetWindowFrame()), NSMaxY(word));
  panel.Update(detail, {}, word, work, {work});
  EXPECT_FALSE(panel.IsVisible());
}

TEST(LiveReadingTest, PanelFollowsRubyFontEvenWhenTheCorrectionIsUnchanged) {
  [NSApplication sharedApplication];
  TestPanel panel;
  NSView* ruby = CreateRubyView();
  RendererStyleHandler::RubyWindowStyle style;
  NSString* detail = @"もしかして　入力 いん　補正後 んい";
  const NSRect word = NSMakeRect(310, 230, 40, 18);
  const NSRect work = NSMakeRect(0, 0, 800, 600);
  const auto update = [&]() -> NSFont* {
    panel.Update(detail, style, word, work, {});
    LayoutRubyContent(ruby, "ふいんき", style, false, 0, 0);
    NSAttributedString* ruby_text = [ruby valueForKey:@"text_"];
    NSFont* expected = [ruby_text attribute:NSFontAttributeName atIndex:0 effectiveRange:nullptr];
    NSRange range;
    NSFont* font = [panel.label() attribute:NSFontAttributeName
                                    atIndex:0
                      longestEffectiveRange:&range
                                    inRange:NSMakeRange(0, detail.length)];
    EXPECT_TRUE([font isEqual:expected]);
    EXPECT_TRUE(NSEqualRanges(range, NSMakeRange(0, detail.length)));
    return font;
  };
  EXPECT_DOUBLE_EQ(update().pointSize, 14);  // the size of the candidate rows
  style.font_name = "Menlo";
  NSFont* regular = update();
  EXPECT_TRUE([regular.familyName isEqualToString:@"Menlo"]);
  style.font_weight = 700;
  NSFont* bold = update();
  EXPECT_FALSE([regular.fontName isEqualToString:bold.fontName]);
  const CGFloat width = NSWidth(panel.GetWindowFrame());
  style.size_percent = 150;
  EXPECT_DOUBLE_EQ(update().pointSize, 21);
  EXPECT_GT(NSWidth(panel.GetWindowFrame()), width);
  NSAttributedString* cached = panel.label();
  update();
  EXPECT_EQ(cached, panel.label());
}

CGFloat Luminance(NSColor* color) {
  NSColor* rgb = [color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
  const auto linear = [](CGFloat c) {
    return c <= 0.04045 ? c / 12.92 : std::pow((c + 0.055) / 1.055, 2.4);
  };
  return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) +
         0.0722 * linear(rgb.blueComponent);
}

void ExpectReadableOrange(NSColor* ink, NSColor* background) {
  NSColor* rgb = [ink colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
  EXPECT_GT(rgb.redComponent, rgb.greenComponent);
  EXPECT_GT(rgb.greenComponent, rgb.blueComponent);
  const CGFloat fg = Luminance(ink);
  const CGFloat bg = Luminance(background);
  EXPECT_GE((std::max(fg, bg) + 0.05) / (std::min(fg, bg) + 0.05), 4.5);
}

TEST(LiveReadingTest, PanelAccentsReplacementAndRubyStrikesOnlyTheEdit) {
  [NSApplication sharedApplication];
  TestPanel panel;
  NSString* detail = @"もしかして　入力 いん　補正後 んい";
  panel.Update(detail, {}, NSMakeRect(310, 230, 40, 18), NSMakeRect(0, 0, 800, 600), {});
  NSAttributedString* label = panel.label();
  NSUInteger value = NSMaxRange([detail rangeOfString:@"補正後 "]);
  NSRange range;
  NSColor* replacement = [label attribute:NSForegroundColorAttributeName
                                  atIndex:value
                           effectiveRange:&range];
  EXPECT_TRUE(NSEqualRanges(range, NSMakeRange(value, 2)));
  EXPECT_TRUE([[label attribute:NSForegroundColorAttributeName
                        atIndex:[detail rangeOfString:@"いん"].location
                 effectiveRange:nullptr] isEqual:NSColor.labelColor]);
  for (NSAppearanceName name in @[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]) {
    [[NSAppearance appearanceNamed:name] performAsCurrentDrawingAppearance:^{
      ExpectReadableOrange(replacement, NSColor.windowBackgroundColor);
    }];
  }

  NSView* ruby = CreateRubyView();
  RendererStyleHandler::RubyWindowStyle style;
  for (uint32_t color : {0xffffff, 0x202020, 0x777777}) {
    style.background_color = color;
    NSColor* background = [NSColor colorWithCalibratedRed:((color >> 16) & 255) / 255.0
                                                    green:((color >> 8) & 255) / 255.0
                                                     blue:(color & 255) / 255.0
                                                    alpha:1];
    // Horizontal ruby strikes the edit out in the normal ink.
    LayoutRubyContent(ruby, "ふいんき", style, false, 0, 0, {NSMakeRange(1, 2)});
    NSAttributedString* text = [ruby valueForKey:@"text_"];
    EXPECT_NE([text attribute:NSStrikethroughStyleAttributeName atIndex:1 effectiveRange:&range],
              nil);
    EXPECT_TRUE(NSEqualRanges(range, NSMakeRange(1, 2)));
    EXPECT_EQ([text attribute:NSStrikethroughStyleAttributeName atIndex:0 effectiveRange:nullptr],
              nil);
    EXPECT_TRUE([[text attribute:NSForegroundColorAttributeName atIndex:1
                  effectiveRange:nullptr] isEqual:[text attribute:NSForegroundColorAttributeName
                                                             atIndex:0
                                                      effectiveRange:nullptr]]);
    // Core Text draws vertical ruby without strikethrough, so it keeps the
    // orange ink.
    LayoutRubyContent(ruby, "ふいんき", style, true, 0, 0, {NSMakeRange(1, 2)});
    text = [ruby valueForKey:@"text_"];
    NSColor* edit = [text attribute:NSForegroundColorAttributeName atIndex:1 effectiveRange:&range];
    EXPECT_TRUE(NSEqualRanges(range, NSMakeRange(1, 2)));
    ExpectReadableOrange(edit, background);
  }
}

TEST(LiveReadingTest, TruncatedRubyLeavesEllipsisNeutralAndKeepsVisibleCorrection) {
  [NSApplication sharedApplication];
  NSView* ruby = CreateRubyView();
  NSString* reading = [@"つ" stringByPaddingToLength:100 withString:@"づき" startingAtIndex:0];
  const std::vector<NSRange> edits = {NSMakeRange(0, 1), NSMakeRange(reading.length - 1, 1)};
  for (bool vertical : {false, true}) {
    SCOPED_TRACE(vertical);
    LayoutRubyContent(ruby, reading.UTF8String, {}, vertical, 120, 90, edits);
    NSAttributedString* text = [ruby valueForKey:@"text_"];
    ASSERT_TRUE([text.string hasPrefix:@"…"]);
    ASSERT_GT(text.length, 2);
    EXPECT_LT(text.length, reading.length);
    const auto check = [&](NSString* attribute) {
      const auto ink = [&](NSUInteger i) {
        return [text attribute:attribute atIndex:i effectiveRange:nullptr];
      };
      EXPECT_TRUE([ink(0) isEqual:ink(1)]);
      EXPECT_FALSE([ink(1) isEqual:ink(text.length - 1)]);
    };
    if (vertical) {
      check(NSForegroundColorAttributeName);
      check((__bridge NSString*)kCTForegroundColorAttributeName);
    } else {
      EXPECT_EQ([text attribute:NSStrikethroughStyleAttributeName atIndex:0 effectiveRange:nullptr],
                nil);
      EXPECT_NE([text attribute:NSStrikethroughStyleAttributeName
                           atIndex:text.length - 1
                    effectiveRange:nullptr],
                nil);
    }
  }
}

TEST(LiveReadingTest, OnlyChangedKanaAreMarkedUntilCommit) {
  commands::Output output;
  output.set_live_conversion(true);
  auto* preedit = output.mutable_preedit();
  preedit->add_segment()->set_key("📅かいじょうの");
  auto* word = preedit->add_segment();
  word->set_key("ふいんき");
  word->set_value("雰囲気");
  word->set_corrected_reading("ふんいき");
  word->set_reading_correction_type(commands::SPELLING_CORRECTION);
  auto reading = BuildLiveReading(output);
  EXPECT_EQ(reading.text, "📅かいじょうのふいんき");
  ASSERT_EQ(reading.highlights.size(), 1);
  EXPECT_TRUE(NSEqualRanges(reading.highlights[0], NSMakeRange([@"📅かいじょうのふ" length], 2)));
  EXPECT_TRUE([reading.detail isEqualToString:@"もしかして　入力 いん　補正後 んい"]);
  EXPECT_EQ(ActiveLiveCorrection(output), word);
  preedit->add_segment()->set_key("をきろくした");
  reading = BuildLiveReading(output);
  EXPECT_EQ(reading.text, "📅かいじょうのふいんきをきろくした");
  EXPECT_EQ(reading.highlights.size(), 1);
  EXPECT_FALSE(reading.detail);
  EXPECT_EQ(ActiveLiveCorrection(output), nullptr);
  output.Clear();
  EXPECT_TRUE(BuildLiveReading(output).text.empty());
}

TEST(LiveReadingTest, DoesNotSplitComposedCharactersOrMarkInsertedCharacters) {
  commands::Output output;
  output.set_live_conversion(true);
  auto* word = output.mutable_preedit()->add_segment();
  word->set_key("か\u3099");
  word->set_corrected_reading("か");
  word->set_reading_correction_type(commands::TYPING_CORRECTION);
  auto reading = BuildLiveReading(output);
  ASSERT_EQ(reading.highlights.size(), 1);
  EXPECT_TRUE(NSEqualRanges(reading.highlights[0], NSMakeRange(0, 2)));
  word->set_key("か");
  word->set_corrected_reading("かい");
  reading = BuildLiveReading(output);
  EXPECT_TRUE(reading.highlights.empty());
  EXPECT_TRUE([reading.detail isEqualToString:@"打ち間違い　入力 なし　補正後 い"]);
  word->set_key("かい");
  word->set_corrected_reading("か");
  EXPECT_TRUE(
      [BuildLiveReading(output).detail isEqualToString:@"打ち間違い　入力 い　補正後 なし"]);
}

TEST(LiveReadingTest, PreservesUnchangedKanaBetweenTwoEdits) {
  commands::Output output;
  output.set_live_conversion(true);
  auto* word = output.mutable_preedit()->add_segment();
  word->set_key("ばんかきょう");
  word->set_corrected_reading("まんげきょう");
  word->set_reading_correction_type(commands::SPELLING_CORRECTION);
  const auto reading = BuildLiveReading(output);
  ASSERT_EQ(reading.highlights.size(), 2);
  EXPECT_TRUE(NSEqualRanges(reading.highlights[0], NSMakeRange(0, 1)));
  EXPECT_TRUE(NSEqualRanges(reading.highlights[1], NSMakeRange(2, 1)));
}

TEST(LiveReadingTest, DoesNotAttributePendingRomanOrCandidates) {
  commands::Output output;
  output.set_live_conversion(true);
  auto* word = output.mutable_preedit()->add_segment();
  word->set_key("くだしあ");
  word->set_corrected_reading("ください");
  word->set_reading_correction_type(commands::TYPING_CORRECTION);
  word->set_is_pending_roman(true);
  EXPECT_EQ(ActiveLiveCorrection(output), nullptr);
  word->clear_is_pending_roman();
  output.mutable_candidate_window()->set_focused_index(0);
  EXPECT_TRUE(BuildLiveReading(output).highlights.empty());
  output.clear_candidate_window();
  output.set_live_conversion(false);
  output.set_pre_live_conversion_reading(true);
  EXPECT_EQ(BuildLiveReading(output).text, "くだしあ");
  EXPECT_FALSE(BuildLiveReading(output).detail);
}

// Zenz keeps the correction in its own segment; the rest is Zenz's text.
TEST(LiveReadingTest, ShowsCorrectionKeptByZenz) {
  commands::Output output;
  output.set_live_conversion(true);
  output.set_zenz_live_correction_applied(true);
  auto* before = output.mutable_preedit()->add_segment();
  before->set_key("いい");
  before->set_value("良い");
  auto* word = output.mutable_preedit()->add_segment();
  word->set_key("ふいんき");
  word->set_value("雰囲気");
  word->set_corrected_reading("ふんいき");
  word->set_reading_correction_type(commands::SPELLING_CORRECTION);
  const auto reading = BuildLiveReading(output);
  EXPECT_EQ(reading.text, "いいふいんき");
  ASSERT_EQ(reading.highlights.size(), 1);
  EXPECT_TRUE(NSEqualRanges(reading.highlights[0], NSMakeRange(3, 2)));
  EXPECT_EQ(ActiveLiveCorrection(output), word);
}
}  // namespace
}  // namespace mozc::renderer::mac
