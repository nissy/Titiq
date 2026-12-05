// Copyright 2026, Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/zenz_reading_correction.h"

#include <optional>
#include <string>
#include <vector>

#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "testing/gunit.h"

namespace mozc {
namespace session {
namespace {

using Segment = commands::Preedit::Segment;

Segment* AddSegment(commands::Preedit* preedit, const std::string& key,
                    const std::string& value) {
  Segment* segment = preedit->add_segment();
  segment->set_key(key);
  segment->set_value(value);
  return segment;
}

void MarkCorrected(Segment* segment, const std::string& reading,
                   commands::CandidateAttribute type) {
  segment->set_corrected_reading(reading);
  segment->set_reading_correction_type(type);
}

// "いいふいんきです" shown as "良い|雰囲気|です" with ふいんき corrected.
commands::Preedit SpellingPreedit() {
  commands::Preedit preedit;
  AddSegment(&preedit, "いい", "良い");
  MarkCorrected(AddSegment(&preedit, "ふいんき", "雰囲気"), "ふんいき",
                commands::SPELLING_CORRECTION);
  AddSegment(&preedit, "です", "です");
  return preedit;
}

TEST(ZenzReadingCorrectionTest, ExtractsCorrectedSpansWithOffsets) {
  const auto spans = ExtractReadingCorrectionSpans(
      SpellingPreedit(), "いいふいんきです", "良い雰囲気です");
  ASSERT_TRUE(spans.has_value());
  ASSERT_EQ(spans->size(), 1);
  const ReadingCorrectionSpan& span = (*spans)[0];
  EXPECT_EQ(span.key_offset, std::string("いい").size());
  EXPECT_EQ(span.key, "ふいんき");
  EXPECT_EQ(span.corrected_reading, "ふんいき");
  EXPECT_EQ(span.value_offset, std::string("良い").size());
  EXPECT_EQ(span.value, "雰囲気");
  EXPECT_EQ(span.type, commands::SPELLING_CORRECTION);
}

TEST(ZenzReadingCorrectionTest, NoCorrectionIsAnEmptyList) {
  commands::Preedit preedit;
  AddSegment(&preedit, "いい", "良い");
  // A key that does not match is irrelevant without a correction.
  const auto spans = ExtractReadingCorrectionSpans(preedit, "べつ", "別");
  ASSERT_TRUE(spans.has_value());
  EXPECT_TRUE(spans->empty());
}

TEST(ZenzReadingCorrectionTest, UnalignedCorrectionFailsClosed) {
  EXPECT_FALSE(ExtractReadingCorrectionSpans(
                   SpellingPreedit(), "いいふいんきでs", "良い雰囲気です")
                   .has_value());
  EXPECT_FALSE(ExtractReadingCorrectionSpans(SpellingPreedit(),
                                             "いいふいんきです", "良い雰囲気だ")
                   .has_value());
}

TEST(ZenzReadingCorrectionTest, IgnoresPendingRomanAndOtherAnnotations) {
  commands::Preedit preedit;
  Segment* pending = AddSegment(&preedit, "くだしあ", "くだしあ");
  MarkCorrected(pending, "ください", commands::TYPING_CORRECTION);
  pending->set_is_pending_roman(true);
  MarkCorrected(AddSegment(&preedit, "あ", "亜"), "い",
                commands::DEFAULT_ATTRIBUTE);
  const auto spans =
      ExtractReadingCorrectionSpans(preedit, "くだしあa", "くだしあ亜");
  ASSERT_TRUE(spans.has_value());
  EXPECT_TRUE(spans->empty());
}

TEST(ZenzReadingCorrectionTest, AppliesCorrectedReadingsToKey) {
  commands::Preedit preedit;
  MarkCorrected(AddSegment(&preedit, "くだしあ", "ください"), "ください",
                commands::TYPING_CORRECTION);
  AddSegment(&preedit, "の", "の");
  MarkCorrected(AddSegment(&preedit, "ふいんき", "雰囲気"), "ふんいき",
                commands::SPELLING_CORRECTION);
  const auto spans = ExtractReadingCorrectionSpans(
      preedit, "くだしあのふいんき", "くださいの雰囲気");
  ASSERT_TRUE(spans.has_value());
  EXPECT_EQ(ApplyReadingCorrections("くだしあのふいんき", *spans),
            "くださいのふんいき");
}

TEST(ZenzReadingCorrectionTest, LocatesKeptSurfaceAfterZenzRewrite) {
  const auto spans = ExtractReadingCorrectionSpans(
      SpellingPreedit(), "いいふいんきです", "良い雰囲気です");
  ASSERT_TRUE(spans.has_value());
  const auto offsets =
      LocateReadingCorrections("良い雰囲気です", "いい雰囲気です", *spans);
  ASSERT_TRUE(offsets.has_value());
  ASSERT_EQ(offsets->size(), 1);
  EXPECT_EQ((*offsets)[0], std::string("いい").size());
}

TEST(ZenzReadingCorrectionTest, RejectsDroppedOrDuplicatedSurface) {
  const auto spans = ExtractReadingCorrectionSpans(
      SpellingPreedit(), "いいふいんきです", "良い雰囲気です");
  ASSERT_TRUE(spans.has_value());
  EXPECT_FALSE(
      LocateReadingCorrections("良い雰囲気です", "良い不陰気です", *spans)
          .has_value());
  EXPECT_FALSE(
      LocateReadingCorrections("良い雰囲気です", "雰囲気良い雰囲気です", *spans)
          .has_value());
}

TEST(ZenzReadingCorrectionTest, KeepsOrderOfRepeatedSurfaces) {
  commands::Preedit preedit;
  AddSegment(&preedit, "あの", "あの");
  MarkCorrected(AddSegment(&preedit, "くだしあ", "下さい"), "ください",
                commands::TYPING_CORRECTION);
  AddSegment(&preedit, "と", "と");
  AddSegment(&preedit, "ください", "下さい");
  const auto spans = ExtractReadingCorrectionSpans(
      preedit, "あのくだしあとください", "あの下さいと下さい");
  ASSERT_TRUE(spans.has_value());
  ASSERT_EQ(spans->size(), 1);
  const auto offsets = LocateReadingCorrections("あの下さいと下さい",
                                                "その下さいと下さい", *spans);
  ASSERT_TRUE(offsets.has_value());
  EXPECT_EQ((*offsets)[0], std::string("その").size());
}

TEST(ZenzReadingCorrectionTest, BuildsSplitPreedit) {
  const auto spans = ExtractReadingCorrectionSpans(
      SpellingPreedit(), "いいふいんきです", "良い雰囲気です");
  ASSERT_TRUE(spans.has_value());
  const std::string zenz_value = "いい雰囲気でした";
  const auto offsets =
      LocateReadingCorrections("良い雰囲気です", zenz_value, *spans);
  ASSERT_TRUE(offsets.has_value());
  commands::Preedit preedit;
  ASSERT_TRUE(BuildPreeditWithReadingCorrections("いいふいんきです", zenz_value,
                                                 *spans, *offsets,
                                                 Segment::HIGHLIGHT, &preedit));
  ASSERT_EQ(preedit.segment_size(), 3);
  EXPECT_EQ(preedit.segment(0).key(), "いい");
  EXPECT_EQ(preedit.segment(0).value(), "いい");
  EXPECT_FALSE(preedit.segment(0).has_corrected_reading());
  EXPECT_EQ(preedit.segment(1).key(), "ふいんき");
  EXPECT_EQ(preedit.segment(1).value(), "雰囲気");
  EXPECT_EQ(preedit.segment(1).value_length(), 3);
  EXPECT_EQ(preedit.segment(1).corrected_reading(), "ふんいき");
  EXPECT_EQ(preedit.segment(1).reading_correction_type(),
            commands::SPELLING_CORRECTION);
  EXPECT_EQ(preedit.segment(1).annotation(), Segment::HIGHLIGHT);
  EXPECT_EQ(preedit.segment(2).key(), "です");
  EXPECT_EQ(preedit.segment(2).value(), "でした");
}

TEST(ZenzReadingCorrectionTest, RefusesSegmentWithoutKeyOrValue) {
  const auto spans = ExtractReadingCorrectionSpans(
      SpellingPreedit(), "いいふいんきです", "良い雰囲気です");
  ASSERT_TRUE(spans.has_value());
  // Zenz dropped the reading before the correction.
  const std::string zenz_value = "雰囲気です";
  const auto offsets =
      LocateReadingCorrections("良い雰囲気です", zenz_value, *spans);
  ASSERT_TRUE(offsets.has_value());
  commands::Preedit preedit;
  AddSegment(&preedit, "そのまま", "そのまま");
  EXPECT_FALSE(BuildPreeditWithReadingCorrections(
      "いいふいんきです", zenz_value, *spans, *offsets, Segment::HIGHLIGHT,
      &preedit));
  ASSERT_EQ(preedit.segment_size(), 1);
  EXPECT_EQ(preedit.segment(0).key(), "そのまま");
}

TEST(ZenzReadingCorrectionTest, DetectsOverlapWithCorrectedKey) {
  const auto spans = ExtractReadingCorrectionSpans(
      SpellingPreedit(), "いいふいんきです", "良い雰囲気です");
  ASSERT_TRUE(spans.has_value());
  const size_t begin = std::string("いい").size();
  const size_t end = begin + std::string("ふいんき").size();
  EXPECT_FALSE(OverlapsReadingCorrection(0, begin, *spans));
  EXPECT_TRUE(OverlapsReadingCorrection(0, begin + 1, *spans));
  EXPECT_TRUE(OverlapsReadingCorrection(begin, end - begin, *spans));
  EXPECT_FALSE(OverlapsReadingCorrection(end, 6, *spans));
}

}  // namespace
}  // namespace session
}  // namespace mozc
