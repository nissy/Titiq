#include "rewriter/kana_slot_rewriter.h"

#include <cstddef>
#include <string>
#include <vector>

#include "converter/candidate.h"
#include "converter/segments.h"
#include "protocol/commands.pb.h"
#include "request/conversion_request.h"
#include "rewriter/rewriter_interface.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "transliteration/transliteration.h"

namespace mozc {
namespace {

using ::testing::ElementsAre;
using ::testing::ElementsAreArray;

void AddCandidate(Segment* segment, const std::string& value) {
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = std::string(segment->key());
  candidate->content_key = candidate->key;
  candidate->value = value;
  candidate->content_value = value;
}

// The transliterations as TransliterationRewriter sets them: only hiragana
// and katakana matter here.
void AddMetaCandidates(Segment* segment, const std::string& hiragana,
                       const std::string& katakana) {
  for (size_t i = 0; i < transliteration::NUM_T13N_TYPES; ++i) {
    converter::Candidate* candidate = segment->add_meta_candidate();
    candidate->key = std::string(segment->key());
    candidate->content_key = candidate->key;
    candidate->value = "t13n" + std::to_string(i);
  }
  segment->mutable_meta_candidate(transliteration::HIRAGANA)->value = hiragana;
  segment->mutable_meta_candidate(transliteration::FULL_KATAKANA)->value =
      katakana;
}

Segment* MakeSegment(Segments* segments, const std::string& key,
                     const std::vector<std::string>& values) {
  Segment* segment = segments->add_segment();
  segment->set_key(key);
  for (const std::string& value : values) {
    AddCandidate(segment, value);
  }
  return segment;
}

std::vector<std::string> Values(const Segment& segment) {
  std::vector<std::string> values;
  for (size_t i = 0; i < segment.candidates_size(); ++i) {
    values.push_back(segment.candidate(i).value);
  }
  return values;
}

ConversionRequest MakeRequest(int page_size, bool mixed_conversion = false) {
  commands::Request request;
  request.set_candidate_page_size(page_size);
  request.set_mixed_conversion(mixed_conversion);
  return ConversionRequestBuilder()
      .SetRequest(request)
      .SetRequestType(ConversionRequest::CONVERSION)
      .Build();
}

TEST(KanaSlotRewriterTest, Capability) {
  KanaSlotRewriter rewriter;
  EXPECT_EQ(rewriter.capability(MakeRequest(9)), RewriterInterface::CONVERSION);
  EXPECT_EQ(rewriter.capability(MakeRequest(9, true)),
            RewriterInterface::NOT_AVAILABLE);
}

// 「たましん」: katakana is already 5th, hiragana comes to the 9th place and
// 玉心 and the rest move back one.
TEST(KanaSlotRewriterTest, HiraganaToLastPlaceKatakanaStays) {
  Segments segments;
  Segment* segment = MakeSegment(
      &segments, "たましん",
      {"他マシン", "多マシン", "他麻疹", "他麻しん", "タマシン", "多麻疹",
       "多麻しん", "玉神", "玉心", "多摩信", "たましん", "玉真"});
  AddMetaCandidates(segment, "たましん", "タマシン");
  KanaSlotRewriter rewriter;
  EXPECT_TRUE(rewriter.Rewrite(MakeRequest(9), &segments));
  EXPECT_THAT(Values(*segment),
              ElementsAre("他マシン", "多マシン", "他麻疹", "他麻しん",
                          "タマシン", "多麻疹", "多麻しん", "玉神", "たましん",
                          "玉心", "多摩信", "玉真"));
  // Applying the rule again changes nothing.
  EXPECT_FALSE(rewriter.Rewrite(MakeRequest(9), &segments));
}

// 「とうきょう」: トウキョウ stays 3rd.
TEST(KanaSlotRewriterTest, KatakanaOnFirstPageStays) {
  Segments segments;
  Segment* segment = MakeSegment(
      &segments, "とうきょう",
      {"東京", "東京都", "トウキョウ", "東響", "等級", "投球", "東教", "当共",
       "陶京", "とうきょう", "藤教"});
  AddMetaCandidates(segment, "とうきょう", "トウキョウ");
  KanaSlotRewriter rewriter;
  EXPECT_TRUE(rewriter.Rewrite(MakeRequest(9), &segments));
  EXPECT_EQ(segment->candidate(2).value, "トウキョウ");
  EXPECT_EQ(segment->candidate(8).value, "とうきょう");
  EXPECT_EQ(segment->candidate(9).value, "陶京");
}

// A kana already in the last place keeps it: the other takes the place
// before it, and applying the rule again changes nothing.
TEST(KanaSlotRewriterTest, KanaInLastPlaceStays) {
  for (const bool katakana_last : {true, false}) {
    SCOPED_TRACE(katakana_last ? "katakana last" : "hiragana last");
    const std::string last = katakana_last ? "タマシン" : "たましん";
    const std::string other = katakana_last ? "たましん" : "タマシン";
    Segments segments;
    Segment* segment = MakeSegment(
        &segments, "たましん",
        {"他マシン", "多マシン", "他麻疹", "他麻しん", "多麻疹", "多麻しん",
         "玉神", "玉心", last, "多摩信", "玉真", other});
    AddMetaCandidates(segment, "たましん", "タマシン");
    KanaSlotRewriter rewriter;
    EXPECT_TRUE(rewriter.Rewrite(MakeRequest(9), &segments));
    EXPECT_THAT(Values(*segment),
                ElementsAreArray(std::vector<std::string>{
                    "他マシン", "多マシン", "他麻疹", "他麻しん", "多麻疹",
                    "多麻しん", "玉神", other, last, "玉心", "多摩信",
                    "玉真"}));
    EXPECT_FALSE(rewriter.Rewrite(MakeRequest(9), &segments));
    EXPECT_FALSE(KanaSlotRewriter::ApplyToSegment(9, segment));
  }
}

// Both missing: hiragana then katakana take the last two places.  Katakana
// that is not a candidate comes from the transliterations.
TEST(KanaSlotRewriterTest, BothFromTransliterationsWhenAbsent) {
  Segments segments;
  Segment* segment =
      MakeSegment(&segments, "かき",
                  {"柿", "牡蠣", "夏季", "下記", "火気", "夏期", "花器",
                   "垣", "火器", "佳期", "かき"});
  AddMetaCandidates(segment, "かき", "カキ");
  KanaSlotRewriter rewriter;
  EXPECT_TRUE(rewriter.Rewrite(MakeRequest(9), &segments));
  EXPECT_THAT(Values(*segment),
              ElementsAre("柿", "牡蠣", "夏季", "下記", "火気", "夏期", "花器",
                          "かき", "カキ", "垣", "火器", "佳期"));
}

TEST(KanaSlotRewriterTest, PageSizeComesFromRequest) {
  Segments segments;
  Segment* segment = MakeSegment(
      &segments, "かき", {"柿", "牡蠣", "夏季", "下記", "火気", "かき", "カキ"});
  AddMetaCandidates(segment, "かき", "カキ");
  KanaSlotRewriter rewriter;
  EXPECT_TRUE(rewriter.Rewrite(MakeRequest(4), &segments));
  EXPECT_THAT(Values(*segment), ElementsAre("柿", "牡蠣", "かき", "カキ",
                                            "夏季", "下記", "火気"));
}

// A list that fits on one page is left as it is.
TEST(KanaSlotRewriterTest, ShortListUnchanged) {
  Segments segments;
  Segment* segment =
      MakeSegment(&segments, "かき", {"柿", "牡蠣", "夏季", "下記"});
  AddMetaCandidates(segment, "かき", "カキ");
  KanaSlotRewriter rewriter;
  EXPECT_FALSE(rewriter.Rewrite(MakeRequest(9), &segments));
  EXPECT_THAT(Values(*segment), ElementsAre("柿", "牡蠣", "夏季", "下記"));
}

// Positions count distinct values, as the window shows them.
TEST(KanaSlotRewriterTest, DuplicatesDoNotCount) {
  Segments segments;
  Segment* segment = MakeSegment(
      &segments, "かき",
      {"柿", "柿", "牡蠣", "夏季", "下記", "火気", "夏期", "花器", "垣",
       "火器", "かき", "カキ"});
  AddMetaCandidates(segment, "かき", "カキ");
  KanaSlotRewriter rewriter;
  EXPECT_TRUE(rewriter.Rewrite(MakeRequest(9), &segments));
  EXPECT_THAT(Values(*segment),
              ElementsAreArray({"柿", "柿", "牡蠣", "夏季", "下記", "火気",
                                "夏期", "花器", "かき", "カキ", "垣",
                                "火器"}));
}

// The prolonged sound mark is part of a hiragana reading; other readings are
// not touched.
TEST(KanaSlotRewriterTest, ReadingMustBeHiragana) {
  const std::vector<std::string> values = {"ら", "ラ", "等", "羅", "裸",
                                           "螺", "拉", "良", "蘿", "ラー",
                                           "らー"};
  {
    Segments segments;
    Segment* segment = MakeSegment(&segments, "らー", values);
    AddMetaCandidates(segment, "らー", "ラー");
    EXPECT_TRUE(KanaSlotRewriter::ApplyToSegment(9, segment));
    EXPECT_EQ(segment->candidate(7).value, "らー");
    EXPECT_EQ(segment->candidate(8).value, "ラー");
  }
  {
    Segments segments;
    Segment* segment = MakeSegment(&segments, "らa", values);
    EXPECT_FALSE(KanaSlotRewriter::ApplyToSegment(9, segment));
    EXPECT_THAT(Values(*segment), ElementsAreArray(values));
  }
}

// Every segment of a sentence follows the rule.
TEST(KanaSlotRewriterTest, EverySegment) {
  Segments segments;
  Segment* first = MakeSegment(
      &segments, "かき",
      {"柿", "牡蠣", "夏季", "下記", "火気", "夏期", "花器", "垣", "火器",
       "佳期", "かき", "カキ"});
  Segment* second = MakeSegment(
      &segments, "たべた",
      {"食べた", "たべた", "タベタ", "多辺た", "他辺た", "多べた", "太べた",
       "田辺た", "多部た", "他部た"});
  KanaSlotRewriter rewriter;
  EXPECT_TRUE(rewriter.Rewrite(MakeRequest(9), &segments));
  EXPECT_EQ(first->candidate(7).value, "かき");
  EXPECT_EQ(first->candidate(8).value, "カキ");
  EXPECT_EQ(second->candidate(1).value, "たべた");
  EXPECT_EQ(second->candidate(2).value, "タベタ");
}

}  // namespace
}  // namespace mozc
