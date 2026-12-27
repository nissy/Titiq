// Copyright 2026 Titiq contributors.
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

// "もしかして ふんいき" with んい marked as changed, as BuildLiveReading makes it.
NSAttributedString* Detail() {
  NSMutableAttributedString* detail =
      [[NSMutableAttributedString alloc] initWithString:@"もしかして ふんいき"];
  [detail addAttribute:kCorrectionChangeAttributeName value:@YES range:NSMakeRange(7, 2)];
  return detail;
}

// The changed kana of a detail line, joined.
std::string Changes(NSAttributedString* detail) {
  NSMutableString* changed = [NSMutableString string];
  [detail enumerateAttribute:kCorrectionChangeAttributeName
                     inRange:NSMakeRange(0, detail.length)
                     options:0
                  usingBlock:^(id mark, NSRange range, BOOL*) {
                    if (mark) [changed appendString:[detail.string substringWithRange:range]];
                  }];
  return changed.UTF8String;
}

TEST(LiveReadingTest, PanelPointsToWrappedWordAndAvoidsOtherWindows) {
  [NSApplication sharedApplication];
  TestPanel panel;
  NSAttributedString* detail = Detail();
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
  NSAttributedString* detail = Detail();
  const NSRect word = NSMakeRect(310, 230, 40, 18);
  const NSRect work = NSMakeRect(0, 0, 800, 600);
  const auto update = [&]() -> NSFont* {
    panel.Update(detail, style, word, work, {});
    LayoutRubyContent(ruby, "ふいんき", style, false, 0);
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
  style.font_size = 21;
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

TEST(LiveReadingTest, PanelAccentsReplacementAndRubyMarksOnlyTheEdit) {
  [NSApplication sharedApplication];
  TestPanel panel;
  NSAttributedString* detail = Detail();
  panel.Update(detail, {}, NSMakeRect(310, 230, 40, 18), NSMakeRect(0, 0, 800, 600), {});
  NSAttributedString* label = panel.label();
  NSUInteger value = [detail.string rangeOfString:@"んい"].location;
  NSRange range;
  // The corrected kana sit on a blue band and keep the normal ink.
  NSColor* band = [label attribute:kReadingFocusAttributeName atIndex:value effectiveRange:&range];
  ASSERT_NE(band, nil);
  EXPECT_TRUE(NSEqualRanges(range, NSMakeRange(value, 2)));
  EXPECT_EQ([label attribute:kReadingFocusAttributeName
                     atIndex:[detail.string rangeOfString:@"ふ"].location
              effectiveRange:nullptr],
            nil);
  EXPECT_TRUE([[label attribute:NSForegroundColorAttributeName
                        atIndex:value
                 effectiveRange:nullptr] isEqual:NSColor.labelColor]);
  for (NSAppearanceName name in @[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]) {
    [[NSAppearance appearanceNamed:name] performAsCurrentDrawingAppearance:^{
      NSColor* rgb = [band colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
      EXPECT_GT(rgb.blueComponent, rgb.redComponent);
      // Seen apart from the panel, unlike the dark selection blue.
      const CGFloat fg = Luminance(band);
      const CGFloat bg = Luminance(NSColor.windowBackgroundColor);
      EXPECT_GE((std::max(fg, bg) + 0.05) / (std::min(fg, bg) + 0.05), 1.1);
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
    // Horizontal ruby puts a red band behind the edit; the kana keep the
    // normal ink.
    LayoutRubyContent(ruby, "ふいんき", style, false, 0, {NSMakeRange(1, 2)});
    NSAttributedString* text = [ruby valueForKey:@"text_"];
    EXPECT_TRUE([[text attribute:kReadingCorrectionAttributeName atIndex:1 effectiveRange:&range]
        isEqual:CorrectionBandColor(background)]);
    EXPECT_TRUE(NSEqualRanges(range, NSMakeRange(1, 2)));
    EXPECT_EQ([text attribute:kReadingCorrectionAttributeName atIndex:0 effectiveRange:nullptr], nil);
    EXPECT_EQ([text attribute:NSStrikethroughStyleAttributeName atIndex:1 effectiveRange:nullptr],
              nil);
    EXPECT_TRUE([[text attribute:NSForegroundColorAttributeName atIndex:1
                  effectiveRange:nullptr] isEqual:[text attribute:NSForegroundColorAttributeName
                                                             atIndex:0
                                                      effectiveRange:nullptr]]);
    // Core Text draws vertical ruby without the band, so it keeps the
    // orange ink.
    LayoutRubyContent(ruby, "ふいんき", style, true, 0, {NSMakeRange(1, 2)});
    text = [ruby valueForKey:@"text_"];
    NSColor* edit = [text attribute:NSForegroundColorAttributeName atIndex:1 effectiveRange:&range];
    EXPECT_TRUE(NSEqualRanges(range, NSMakeRange(1, 2)));
    ExpectReadableOrange(edit, background);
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
  EXPECT_TRUE([reading.detail.string isEqualToString:@"もしかして ふんいき"]);
  EXPECT_EQ(Changes(reading.detail), "んい");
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
  EXPECT_TRUE([reading.detail.string isEqualToString:@"打ち間違い かい"]);
  EXPECT_EQ(Changes(reading.detail), "い");
  word->set_key("かい");
  word->set_corrected_reading("か");
  reading = BuildLiveReading(output);
  EXPECT_TRUE([reading.detail.string isEqualToString:@"打ち間違い か"]);
  EXPECT_EQ(Changes(reading.detail), "");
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
  // The detail marks the kana that replaced them: ま and げ.
  EXPECT_TRUE([reading.detail.string isEqualToString:@"もしかして まんげきょう"]);
  EXPECT_EQ(Changes(reading.detail), "まげ");
}

// The retry key: the ruby itself reads as corrected.
TEST(LiveReadingTest, ReadingAskedForIsShownCorrected) {
  commands::Output output;
  output.set_live_conversion(true);
  auto* before = output.mutable_preedit()->add_segment();
  before->set_key("かいぎの");
  before->set_value("会議の");
  auto* word = output.mutable_preedit()->add_segment();
  word->set_key("しちょうを");
  word->set_value("資料を");
  word->set_corrected_reading("しりょうを");
  word->set_reading_correction_type(commands::TYPING_CORRECTION);
  word->set_shows_corrected_reading(true);
  LiveReading reading = BuildLiveReading(output);
  EXPECT_EQ(reading.text, "かいぎのしりょうを");
  ASSERT_EQ(reading.highlights.size(), 1);
  EXPECT_TRUE(NSEqualRanges(reading.highlights[0], NSMakeRange(5, 1)));
  // No line under the text names it, and no word is measured for one.
  EXPECT_FALSE(reading.detail);
  EXPECT_EQ(ActiveLiveCorrection(output), nullptr);
  // The segments after it are where the reading shown puts them.
  word->set_corrected_reading("しりょうしつを");
  auto* after = output.mutable_preedit()->add_segment();
  after->set_key("おくる");
  output.mutable_preedit()->add_segment()->set_key("ひと");
  reading = BuildLiveReading(output);
  EXPECT_EQ(reading.text, "かいぎのしりょうしつをおくるひと");
  EXPECT_EQ(reading.boundaries, (std::vector<NSUInteger>{4, 11}));
  // A key too many leaves nothing to mark.
  word->set_key("しりょううを");
  word->set_corrected_reading("しりょうを");
  reading = BuildLiveReading(output);
  EXPECT_EQ(reading.text, "かいぎのしりょうをおくるひと");
  EXPECT_TRUE(reading.highlights.empty());
  // Back to the reading as typed.
  word->clear_corrected_reading();
  EXPECT_EQ(BuildLiveReading(output).text, "かいぎのしりょううをおくるひと");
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
// A composition of segments, the one at |highlight| being converted (-1: none).
commands::Output Segments(const std::vector<std::string>& keys, int highlight) {
  commands::Output output;
  for (size_t i = 0; i < keys.size(); ++i) {
    auto* segment = output.mutable_preedit()->add_segment();
    segment->set_key(keys[i]);
    segment->set_value(keys[i]);
    segment->set_annotation(static_cast<int>(i) == highlight
                                ? commands::Preedit::Segment::HIGHLIGHT
                                : commands::Preedit::Segment::UNDERLINE);
  }
  return output;
}

TEST(LiveReadingTest, ConversionReadingDividesItsSegments) {
  // ことし|はじめての|こうかいは: the middle one is being converted.
  LiveReading reading = BuildConversionReading(Segments({"ことし", "はじめての", "こうかいは"}, 1));
  EXPECT_EQ(reading.text, "ことしはじめてのこうかいは");
  EXPECT_TRUE(NSEqualRanges(reading.focus, NSMakeRange(3, 5)));
  EXPECT_EQ(reading.boundaries, (std::vector<NSUInteger>{3, 8}));
  // Counted in UTF-16 units, as the ruby text is.
  reading = BuildConversionReading(Segments({"𠮷の", "ひと"}, 0));
  EXPECT_TRUE(NSEqualRanges(reading.focus, NSMakeRange(0, 3)));
  EXPECT_EQ(reading.boundaries, (std::vector<NSUInteger>{3}));
  // One segment, or none being converted: one piece, as without the band.
  reading = BuildConversionReading(Segments({"はじめての"}, 0));
  EXPECT_EQ(reading.focus.location, NSNotFound);
  EXPECT_TRUE(reading.boundaries.empty());
  reading = BuildConversionReading(Segments({"ことし", "はじめての"}, -1));
  EXPECT_EQ(reading.focus.location, NSNotFound);
  EXPECT_TRUE(reading.boundaries.empty());
}

TEST(LiveReadingTest, LiveReadingDividesTheSegmentsOfLiveConversion) {
  // ことし|はじめての|こうかいは while typing: divided, with no segment
  // focused and no line before the last segment, which is still being typed.
  commands::Output output = Segments({"ことし", "はじめての", "こうかいは"}, -1);
  output.set_live_conversion(true);
  LiveReading reading = BuildLiveReading(output);
  EXPECT_EQ(reading.text, "ことしはじめてのこうかいは");
  EXPECT_EQ(reading.focus.location, NSNotFound);
  EXPECT_EQ(reading.boundaries, (std::vector<NSUInteger>{3}));
  // A retry leaves live conversion on, but hides even the earlier boundaries.
  output.set_retry_whole_text(true);
  const LiveReading whole = BuildLiveReading(output);
  EXPECT_EQ(whole.text, reading.text);
  EXPECT_TRUE(whole.boundaries.empty());
  // Counted in UTF-16 units; an empty segment adds no line.
  output = Segments({"𠮷の", "", "ひと", "が"}, -1);
  output.set_live_conversion(true);
  EXPECT_EQ(BuildLiveReading(output).boundaries, (std::vector<NSUInteger>{3}));
  // Two segments: the last one is being typed, so one piece.
  output = Segments({"ことし", "はじめての"}, -1);
  output.set_live_conversion(true);
  EXPECT_TRUE(BuildLiveReading(output).boundaries.empty());
  // Before live conversion starts the reading is one piece.
  output = Segments({"ことし", "はじめての", "こうかいは"}, -1);
  output.set_pre_live_conversion_reading(true);
  reading = BuildLiveReading(output);
  EXPECT_EQ(reading.text, "ことしはじめてのこうかいは");
  EXPECT_TRUE(reading.boundaries.empty());
}

TEST(LiveReadingTest, LiveReadingKeepsPendingRomanWithTheLastSegment) {
  // ことし|はじめての|こうかいはk: the "k" is split off only to be dimmed.
  commands::Output output = Segments({"ことし", "はじめての", "こうかいは", "k"}, -1);
  output.set_live_conversion(true);
  output.mutable_preedit()->mutable_segment(3)->set_is_pending_roman(true);
  const LiveReading reading = BuildLiveReading(output);
  EXPECT_EQ(reading.text, "ことしはじめてのこうかいはk");
  EXPECT_EQ(reading.boundaries, (std::vector<NSUInteger>{3}));
}

TEST(LiveReadingTest, LiveReadingKeepsTheTextNotYetConvertedWithTheLastSegment) {
  // ことし|はじめての|こうかいは + ぶ typed since the last conversion.
  commands::Output output = Segments({"ことし", "はじめての", "こうかいは", "ぶ"}, -1);
  output.set_live_conversion(true);
  output.set_live_conversion_pending(true);
  EXPECT_EQ(BuildLiveReading(output).boundaries, (std::vector<NSUInteger>{3}));
  // The same with the unresolved roman split off.
  output.mutable_preedit()->add_segment()->set_key("j");
  output.mutable_preedit()->mutable_segment(4)->set_is_pending_roman(true);
  EXPECT_EQ(BuildLiveReading(output).boundaries, (std::vector<NSUInteger>{3}));
  // Converted, ぶ a segment of its own: the line before こうかいは is drawn,
  // as こうかいは is no longer the last segment.
  output.set_live_conversion_pending(false);
  EXPECT_EQ(BuildLiveReading(output).boundaries, (std::vector<NSUInteger>{3, 8}));
}

TEST(LiveReadingTest, LiveReadingDividesAlongWithACorrection) {
  commands::Output output;
  output.set_live_conversion(true);
  auto* before = output.mutable_preedit()->add_segment();
  before->set_key("いい");
  before->set_value("良い");
  auto* word = output.mutable_preedit()->add_segment();
  word->set_key("ふいんき");
  word->set_value("雰囲気");
  word->set_corrected_reading("ふんいき");
  word->set_reading_correction_type(commands::SPELLING_CORRECTION);
  LiveReading reading = BuildLiveReading(output);
  EXPECT_TRUE(reading.boundaries.empty());
  ASSERT_EQ(reading.highlights.size(), 1);
  EXPECT_TRUE(NSEqualRanges(reading.highlights[0], NSMakeRange(3, 2)));
  EXPECT_TRUE([reading.detail.string isEqualToString:@"もしかして ふんいき"]);
  word->set_reading_correction_type(commands::TYPING_CORRECTION);
  output.mutable_preedit()->add_segment()->set_key("だ");
  reading = BuildLiveReading(output);
  EXPECT_EQ(reading.boundaries, (std::vector<NSUInteger>{2}));
  EXPECT_EQ(reading.highlights.size(), 1);
}

NSAttributedString* Plain(NSString* text) {
  return [[NSAttributedString alloc] initWithString:text
                                         attributes:@{NSFontAttributeName : [NSFont systemFontOfSize:12]}];
}

std::string Fitted(NSString* text, NSRange focus, NSString* as_wide_as) {
  NSAttributedString* fitted = FitReading(Plain(text), focus, [Plain(as_wide_as) size].width);
  EXPECT_LE([fitted size].width, [Plain(as_wide_as) size].width);
  return fitted.string.UTF8String;
}

TEST(LiveReadingTest, LongReadingShowsTheFocusAndWhatIsAroundIt) {
  NSString* text = @"あいうえおかきくけこ";
  const NSRange none = NSMakeRange(NSNotFound, 0);
  // One that fits is the same object, not only the same text.
  NSAttributedString* whole = Plain(text);
  EXPECT_EQ(FitReading(whole, none, [whole size].width), whole);
  // With nothing being chosen: the end, where typing goes on.
  EXPECT_EQ(Fitted(text, none, @"…かきくけこ"), "…かきくけこ");
  // The focus at the start, in the middle and at the end.
  EXPECT_EQ(Fitted(text, NSMakeRange(0, 2), @"あいうえ…"), "あいうえ…");
  EXPECT_EQ(Fitted(text, NSMakeRange(4, 2), @"…えおかき…"), "…えおかき…");
  EXPECT_EQ(Fitted(text, NSMakeRange(8, 2), @"…きくけこ"), "…きくけこ");
  // What the short side does not need goes to the other.
  EXPECT_EQ(Fitted(text, NSMakeRange(1, 1), @"あいうえお…"), "あいうえお…");
  // A focus too long for the window: its end.
  EXPECT_EQ(Fitted(text, NSMakeRange(1, 8), @"…きくけ…"), "…きくけ…");
  // However narrow, one character stays.
  EXPECT_EQ(std::string(FitReading(whole, none, 1).string.UTF8String), "…こ");
}

TEST(LiveReadingTest, FocusIsNotCutForAnEllipsisWiderThanWhatItHides) {
  // The focus fits only with the letters shown in place of "…".
  for (NSString* letters : {@"i", @"ii"}) {
    for (bool before : {false, true}) {
      NSString* focused = @"かきくけこ";
      NSString* longer = @"ながいつづき";
      NSString* text = before ? [NSString stringWithFormat:@"%@%@%@", letters, focused, longer]
                              : [NSString stringWithFormat:@"%@%@%@", longer, focused, letters];
      NSString* shown = before ? [NSString stringWithFormat:@"%@%@…", letters, focused]
                               : [NSString stringWithFormat:@"…%@%@", focused, letters];
      ASSERT_LT([Plain(shown) size].width, [Plain(@"…かきくけこ…") size].width);
      EXPECT_EQ(Fitted(text, [text rangeOfString:focused], shown), shown.UTF8String);
    }
  }
}

TEST(LiveReadingTest, EllipsisStandsForTheHiddenCharacterNextToIt) {
  NSMutableAttributedString* text = [Plain(@"あいうえおか") mutableCopy];
  const auto mark = [&](NSString* name, NSUInteger at) {
    [text addAttribute:name value:@3 range:NSMakeRange(at, 1)];
  };
  // Segments あい|う|え|おか, with "う" being chosen.
  for (NSUInteger at : {1, 2, 3}) mark(NSKernAttributeName, at);
  for (NSUInteger at : {2, 3, 4}) mark(kReadingDividerAttributeName, at);
  mark(kReadingCorrectionAttributeName, 1);
  NSAttributedString* shown = FitReading(text, NSMakeRange(2, 1), 40);
  ASSERT_TRUE([shown.string isEqualToString:@"…う…"]);
  const auto has = [&](NSString* name, NSUInteger at) {
    return [shown attribute:name atIndex:at effectiveRange:nullptr] != nil;
  };
  // The gap before the line of "う", and the line before the next segment;
  // no gap after the end and no mistake on an ellipsis.
  EXPECT_TRUE(has(NSKernAttributeName, 0) && has(NSKernAttributeName, 1));
  EXPECT_TRUE(has(kReadingDividerAttributeName, 1) && has(kReadingDividerAttributeName, 2));
  EXPECT_FALSE(has(NSKernAttributeName, 2));
  EXPECT_FALSE(has(kReadingCorrectionAttributeName, 0));
}

TEST(LiveReadingTest, LongReadingIsNotCutInsideACharacter) {
  NSString* text = @"か\u3099👨‍👩‍👧𠮷か\u3099👨‍👩‍👧𠮷";
  const NSRange none = NSMakeRange(NSNotFound, 0);
  for (CGFloat width = 1; width < [Plain(text) size].width; width += 3) {
    NSString* shown = FitReading(Plain(text), none, width).string;
    ASSERT_TRUE([shown hasPrefix:@"…"]);
    NSString* kept = [shown substringFromIndex:1];
    ASSERT_TRUE([text hasSuffix:kept]);
    const NSUInteger start = text.length - kept.length;
    EXPECT_EQ([text rangeOfComposedCharacterSequenceAtIndex:start].location, start);
  }
}

TEST(LiveReadingTest, LongRubyIsAsWideAsItsLimitAndKeepsItsMarks) {
  [NSApplication sharedApplication];
  NSView* ruby = CreateRubyView();
  std::vector<std::string> keys;
  for (int i = 0; i < 20; ++i) keys.push_back("ふいんき");
  const NSRange none = NSMakeRange(NSNotFound, 0);
  // While typing: the last kana are a mistake, and so are the hidden ones.
  const std::vector<NSRange> edits = {NSMakeRange(0, 76), NSMakeRange(78, 2)};
  std::string reading;
  for (const auto& key : keys) reading += key;
  auto layout = LayoutRubyContent(ruby, reading, {}, false, 200, edits, none);
  EXPECT_EQ(layout.body.size.width, 200);
  NSAttributedString* text = [ruby valueForKey:@"text_"];
  EXPECT_TRUE([text.string hasPrefix:@"…"] && [text.string hasSuffix:@"ふいんき"]);
  EXPECT_EQ([text attribute:kReadingCorrectionAttributeName atIndex:0 effectiveRange:nullptr], nil);
  EXPECT_NE([text attribute:kReadingCorrectionAttributeName atIndex:text.length - 1
             effectiveRange:nullptr], nil);

  // In conversion the whole focus is seen wherever it is, in one width.
  for (int focus = 0; focus < 20; ++focus) {
    SCOPED_TRACE(focus);
    const LiveReading converted = BuildConversionReading(Segments(keys, focus));
    layout = LayoutRubyContent(ruby, converted.text, {}, false, 200, {}, converted.focus,
                               converted.boundaries);
    EXPECT_EQ(layout.body.size.width, 200);
    text = [ruby valueForKey:@"text_"];
    EXPECT_LE([text size].width, 200);
    __block int marked = 0;
    [text enumerateAttribute:kReadingFocusAttributeName
                     inRange:NSMakeRange(0, text.length)
                     options:0
                  usingBlock:^(id value, NSRange range, BOOL*) {
                    if (!value) return;
                    ++marked;
                    EXPECT_TRUE([[text.string substringWithRange:range] isEqualToString:@"ふいんき"]);
                  }];
    EXPECT_EQ(marked, 1);
  }

  // A short one and vertical writing are as without a limit.
  for (bool vertical : {false, true}) {
    const std::string& key = vertical ? reading : keys[0];
    const auto free = LayoutRubyContent(ruby, key, {}, vertical, 0);
    const auto limited = LayoutRubyContent(ruby, key, {}, vertical, 200);
    EXPECT_EQ(free.body.size.width, limited.body.size.width);
    EXPECT_EQ(free.body.size.height, limited.body.size.height);
    EXPECT_TRUE([[[ruby valueForKey:@"text_"] string] isEqualToString:@(key.c_str())]);
  }
}

TEST(LiveReadingTest, RubyDrawsLinesWithoutABand) {
  [NSApplication sharedApplication];
  NSView* ruby = CreateRubyView();
  RendererStyleHandler::RubyWindowStyle style;
  LayoutRubyContent(ruby, "ことしはじめてのこうかいは", style, false, 0, {},
                    NSMakeRange(NSNotFound, 0), {3, 8});
  NSAttributedString* text = [ruby valueForKey:@"text_"];
  __block std::vector<NSUInteger> lines;
  [text enumerateAttribute:kReadingDividerAttributeName
                   inRange:NSMakeRange(0, text.length)
                   options:0
                usingBlock:^(id color, NSRange range, BOOL*) {
                  if (color) lines.push_back(range.location);
                }];
  EXPECT_EQ(lines, (std::vector<NSUInteger>{3, 8}));
  [text enumerateAttribute:kReadingFocusAttributeName
                   inRange:NSMakeRange(0, text.length)
                   options:0
                usingBlock:^(id value, NSRange, BOOL*) { EXPECT_EQ(value, nil); }];
}

TEST(LiveReadingTest, RubyDividesBothSidesOfASingleCharacterSegment) {
  [NSApplication sharedApplication];
  NSView* ruby = CreateRubyView();
  const auto dividers = [&](const std::vector<std::string>& keys) {
    const LiveReading reading = BuildConversionReading(Segments(keys, 0));
    LayoutRubyContent(ruby, reading.text, {}, false, 0, {}, reading.focus,
                      reading.boundaries);
    NSAttributedString* text = [ruby valueForKey:@"text_"];
    __block std::vector<NSUInteger> lines;
    EnumerateReadingDividers(text, ^(id color, NSUInteger offset) {
      EXPECT_TRUE([color isKindOfClass:NSColor.class]);
      lines.push_back(offset);
    });
    return lines;
  };
  EXPECT_EQ(dividers({"きょう", "は", "いいてんきです"}), (std::vector<NSUInteger>{3, 4}));
  // The combining dakuten and the second half of a surrogate pair add no lines.
  EXPECT_EQ(dividers({"あ", "は\u3099", "𠮷", "い"}), (std::vector<NSUInteger>{1, 3, 5}));
}

TEST(LiveReadingTest, RubyLeavesAGapWithALineBeforeEachSegment) {
  [NSApplication sharedApplication];
  NSView* ruby = CreateRubyView();
  RendererStyleHandler::RubyWindowStyle style;
  const std::string reading = "ことしはじめてのこうかいは";
  LayoutRubyContent(ruby, reading, style, false, 0);
  const CGFloat plain = [[ruby valueForKey:@"text_"] size].width;
  LayoutRubyContent(ruby, reading, style, false, 0, {}, NSMakeRange(3, 5), {3, 8});
  NSAttributedString* text = [ruby valueForKey:@"text_"];
  __block std::vector<NSUInteger> lines;
  [text enumerateAttribute:kReadingDividerAttributeName
                   inRange:NSMakeRange(0, text.length)
                   options:0
                usingBlock:^(id color, NSRange range, BOOL*) {
                  if (color) lines.push_back(range.location);
                }];
  EXPECT_EQ(lines, (std::vector<NSUInteger>{3, 8}));
  // The gap is after the last kana of the segment before, and only there.
  NSRange range;
  NSNumber* gap = [text attribute:NSKernAttributeName atIndex:2 effectiveRange:&range];
  ASSERT_NE(gap, nil);
  EXPECT_TRUE(NSEqualRanges(range, NSMakeRange(2, 1)));
  EXPECT_GT(gap.doubleValue, 0);
  EXPECT_EQ([text attribute:NSKernAttributeName atIndex:3 effectiveRange:nullptr], nil);
  EXPECT_NEAR([text size].width, plain + 2 * gap.doubleValue, 0.5);
  // The band of the segment being converted keeps its place.
  EXPECT_TRUE([text attribute:kReadingFocusAttributeName
                       atIndex:3
         longestEffectiveRange:&range
                       inRange:NSMakeRange(0, text.length)]);
  EXPECT_TRUE(NSEqualRanges(range, NSMakeRange(3, 5)));

  // Vertical ruby is another window: no gap and no line.
  LayoutRubyContent(ruby, reading, style, true, 0, {}, NSMakeRange(3, 5), {3, 8});
  text = [ruby valueForKey:@"text_"];
  for (NSString* name in @[ kReadingDividerAttributeName, NSKernAttributeName ]) {
    [text enumerateAttribute:name
                     inRange:NSMakeRange(0, text.length)
                     options:0
                  usingBlock:^(id value, NSRange, BOOL*) { EXPECT_EQ(value, nil); }];
  }
}
}  // namespace
}  // namespace mozc::renderer::mac
