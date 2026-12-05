// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "renderer/mac/live_reading.h"
#import <CoreText/CoreText.h>
#include <algorithm>
#include <cmath>
#import "renderer/mac/WindowContent.h"
#include "testing/gunit.h"

namespace mozc::renderer::mac {
namespace {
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

TEST(LiveReadingTest, MarksOnlyEditedRubyOnAnyBackground) {
  [NSApplication sharedApplication];
  NSRange range;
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

TEST(LiveReadingTest, OnlyChangedKanaAreStruckUntilCommit) {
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
  // The mistyped kana are struck out and the corrected kana follow them.
  EXPECT_EQ(reading.text, "📅かいじょうのふいんんいき");
  ASSERT_EQ(reading.highlights.size(), 1);
  EXPECT_TRUE(NSEqualRanges(reading.highlights[0], NSMakeRange([@"📅かいじょうのふ" length], 2)));
  ASSERT_EQ(reading.insertions.size(), 1);
  EXPECT_TRUE(
      NSEqualRanges(reading.insertions[0], NSMakeRange([@"📅かいじょうのふいん" length], 2)));
  preedit->add_segment()->set_key("をきろくした");
  reading = BuildLiveReading(output);
  EXPECT_EQ(reading.text, "📅かいじょうのふいんんいきをきろくした");
  EXPECT_EQ(reading.highlights.size(), 1);
  output.Clear();
  EXPECT_TRUE(BuildLiveReading(output).text.empty());
}

TEST(LiveReadingTest, DoesNotSplitComposedCharactersOrStrikeInsertedCharacters) {
  commands::Output output;
  output.set_live_conversion(true);
  auto* word = output.mutable_preedit()->add_segment();
  word->set_key("か\u3099");
  word->set_corrected_reading("か");
  word->set_reading_correction_type(commands::TYPING_CORRECTION);
  auto reading = BuildLiveReading(output);
  ASSERT_EQ(reading.highlights.size(), 1);
  EXPECT_TRUE(NSEqualRanges(reading.highlights[0], NSMakeRange(0, 2)));
  ASSERT_EQ(reading.insertions.size(), 1);
  EXPECT_TRUE(NSEqualRanges(reading.insertions[0], NSMakeRange(2, 1)));
  word->set_key("か");
  word->set_corrected_reading("かい");
  reading = BuildLiveReading(output);
  EXPECT_TRUE(reading.highlights.empty());
  EXPECT_EQ(reading.text, "かい");
  ASSERT_EQ(reading.insertions.size(), 1);
  EXPECT_TRUE(NSEqualRanges(reading.insertions[0], NSMakeRange(1, 1)));
  word->set_key("かい");
  word->set_corrected_reading("か");
  reading = BuildLiveReading(output);
  EXPECT_EQ(reading.text, "かい");
  ASSERT_EQ(reading.highlights.size(), 1);
  EXPECT_TRUE(NSEqualRanges(reading.highlights[0], NSMakeRange(1, 1)));
  EXPECT_TRUE(reading.insertions.empty());
}

TEST(LiveReadingTest, PreservesUnchangedKanaBetweenTwoEdits) {
  commands::Output output;
  output.set_live_conversion(true);
  auto* word = output.mutable_preedit()->add_segment();
  word->set_key("ばんかきょう");
  word->set_corrected_reading("まんげきょう");
  word->set_reading_correction_type(commands::SPELLING_CORRECTION);
  const auto reading = BuildLiveReading(output);
  EXPECT_EQ(reading.text, "ばまんかげきょう");
  ASSERT_EQ(reading.highlights.size(), 2);
  EXPECT_TRUE(NSEqualRanges(reading.highlights[0], NSMakeRange(0, 1)));
  EXPECT_TRUE(NSEqualRanges(reading.highlights[1], NSMakeRange(3, 1)));
  ASSERT_EQ(reading.insertions.size(), 2);
  EXPECT_TRUE(NSEqualRanges(reading.insertions[0], NSMakeRange(1, 1)));
  EXPECT_TRUE(NSEqualRanges(reading.insertions[1], NSMakeRange(4, 1)));
}

TEST(LiveReadingTest, DoesNotAttributePendingRomanOrCandidates) {
  commands::Output output;
  output.set_live_conversion(true);
  auto* word = output.mutable_preedit()->add_segment();
  word->set_key("くだしあ");
  word->set_corrected_reading("ください");
  word->set_reading_correction_type(commands::TYPING_CORRECTION);
  word->set_is_pending_roman(true);
  EXPECT_TRUE(BuildLiveReading(output).highlights.empty());
  word->clear_is_pending_roman();
  output.mutable_candidate_window()->set_focused_index(0);
  EXPECT_TRUE(BuildLiveReading(output).highlights.empty());
  output.clear_candidate_window();
  output.set_live_conversion(false);
  output.set_pre_live_conversion_reading(true);
  EXPECT_EQ(BuildLiveReading(output).text, "くだしあ");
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
  EXPECT_EQ(reading.text, "いいふいんんいき");
  ASSERT_EQ(reading.highlights.size(), 1);
  EXPECT_TRUE(NSEqualRanges(reading.highlights[0], NSMakeRange(3, 2)));
}
}  // namespace
}  // namespace mozc::renderer::mac
