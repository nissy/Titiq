// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/retry_conversion.h"

#include <cmath>
#include <cstddef>
#include <optional>
#include <string>
#include <vector>

#include "absl/strings/string_view.h"
#include "engine/retry_segment.h"
#include "testing/gunit.h"
#include "zenz/zenz_token_info.h"

namespace mozc {
namespace session {
namespace {

using ::mozc::engine::RetrySegment;
using Tokens = std::vector<zenz::ZenzTokenInfo>;

RetrySegment Word(std::string key, std::string value,
                  std::vector<engine::RetryAlternative> alternatives = {}) {
  return {.key = std::move(key),
          .value = std::move(value),
          .cost = 1000,
          .alternatives = std::move(alternatives)};
}

std::vector<std::string> Texts(const std::vector<RetrySegment>& segments,
                               const Tokens* tokens = nullptr) {
  std::vector<std::string> texts;
  for (const RetryProposal& proposal : ProposeRetries(segments, tokens)) {
    texts.push_back(proposal.text);
  }
  return texts;
}

using List = std::vector<std::string>;

Tokens Check(std::vector<zenz::ZenzTokenInfo> tokens) {
  tokens.push_back({"", -0.1f, {}});
  return tokens;
}

TEST(RetryConversionTest, DictionaryOrderWithoutZenz) {
  EXPECT_EQ(Texts({Word("きかい", "機会",
                        {{"機会", 1000}, {"機械", 1100}, {"奇怪", 2500}})}),
            (List{"機械", "奇怪"}));
}

TEST(RetryConversionTest, OnlyOtherWordsAreProposed) {
  EXPECT_EQ(Texts({Word("きかい", "機会",
                        {{"キカイ", 1000},
                         {"ｷｶｲ", 1000},
                         {"kikai", 1000},
                         {"☆", 1000},
                         {"", 1000},
                         {"機会", 900},
                         {"機械", 1500}})}),
            (List{"機械"}));
  // Width, case and the kind of kana.
  EXPECT_TRUE(Texts({Word("abc", "abc", {{"ＡＢＣ", 1000}, {"ａｂｃ", 1000}})})
                  .empty());
  EXPECT_TRUE(Texts({Word("あいぽんは", "iPhoneは",
                          {{"IPHONEは", 1000}, {"ｉｐｈｏｎｅは", 1000}})})
                  .empty());
  EXPECT_TRUE(Texts({Word("こーひー", "コーヒー", {{"ｺｰﾋｰ", 1000}})}).empty());
}

// The reading in hiragana or katakana, a word or the whole text.
TEST(RetryConversionTest, TheReadingIsNotProposed) {
  EXPECT_EQ(
      Texts({Word("かいぎの", "会議の", {{"かいぎの", 1000}}),
             Word("しちょうを", "視聴を",
                  {{"しちょうを", 1000}, {"市長を", 1500}}),
             Word("おくる", "送る", {{"おくる", 1000}, {"オクル", 1000}})}),
      (List{"会議の市長を送る"}));
  EXPECT_TRUE(Texts({Word("こと", "事", {{"こと", 1000}})}).empty());
  EXPECT_TRUE(Texts({Word("こと", "コト", {{"こと", 1000}})}).empty());
}

// The reading decides, not the look of the word shown.
TEST(RetryConversionTest, AMarkOrLettersForAReadingAreReplaced) {
  EXPECT_EQ(Texts({Word("いち", "1",
                        {{"１", 1000},
                         {"①", 1000},
                         {"位置", 1000},
                         {"市", 1100},
                         {"一", 1200}})}),
            (List{"位置", "市", "一"}));
  EXPECT_EQ(Texts({Word("まる", "○", {{"●", 1000}, {"丸", 1000}})}),
            (List{"丸"}));
  EXPECT_EQ(Texts({Word("すいか", "Suica",
                        {{"SUICA", 1000}, {"☆", 1000}, {"西瓜", 1000}})}),
            (List{"西瓜"}));
  EXPECT_EQ(Texts({Word("すいかで", "Suicaで",
                        {{"SUICAで", 1000}, {"西瓜で", 1000}})}),
            (List{"西瓜で"}));
  EXPECT_EQ(Texts({Word("おーけー", "OK", {{"ok", 1000}, {"桶", 1000}})}),
            (List{"桶"}));
  // Typed as they are.
  EXPECT_TRUE(Texts({Word("ok", "OK", {{"桶", 1000}})}).empty());
  // ー and ・ are marks, though Unicode has them among the katakana.
  EXPECT_TRUE(
      Texts({Word("ー", "〜", {{"ー", 1000}, {"ｰ", 1000}, {"長音", 1000}})})
          .empty());
  EXPECT_TRUE(
      Texts({Word("・", "…", {{"・", 1000}, {"･", 1000}, {"中黒", 1000}})})
          .empty());
  EXPECT_EQ(Texts({Word("てん", "点", {{"・", 1000}, {"天", 1000}})}),
            (List{"天"}));
}

// Symbols cost as little as the first word (SymbolRewriter).
TEST(RetryConversionTest, PunctuationStays) {
  const std::vector<engine::RetryAlternative> marks = {
      {"．", 1000}, {"…", 1000}, {"・", 1000}, {"句点", 1000}};
  EXPECT_TRUE(Texts({Word("。", "。", marks)}).empty());
  EXPECT_EQ(
      Texts({Word("きかい", "機会", {{"機械", 1400}}), Word("、", "、", marks),
             Word("しちょう", "視聴", {{"市長", 1500}}),
             Word("。", "。", marks)}),
      (List{"機械、視聴。", "機会、市長。"}));
}

TEST(RetryConversionTest, AnotherStyleOfTheNumberIsNotAnotherWord) {
  for (const char* shown : {"千円", "1000円", "１，０００円"}) {
    EXPECT_EQ(Texts({Word("せんえん", shown,
                          {{"千円", 1000},
                           {"1,000円", 1000},
                           {"１０００円", 1000},
                           {"壱阡円", 1000},
                           {"0x3e8円", 1000},
                           {"0b1111101000円", 1000},
                           {"千縁", 1200}})}),
              (List{"千縁"}));
  }
  EXPECT_TRUE(
      Texts({Word("10", "10", {{"十", 1000}, {"⑩", 1000}, {"0xa", 1000}})})
          .empty());
  EXPECT_EQ(
      Texts({Word(
          "さんにん", "三人",
          {{"3人", 1000}, {"３人", 1000}, {"参人", 1000}, {"産人", 1200}})}),
      (List{"産人"}));
  // Nor two styles as two words.
  EXPECT_EQ(Texts({Word("さんにん", "参院",
                        {{"3人", 1000}, {"三人", 1000}, {"３人", 1000}})}),
            (List{"3人"}));
}

TEST(RetryConversionTest, ChosenWordStays) {
  std::vector<RetrySegment> segments = {
      Word("きかい", "機械", {{"機会", 1000}}),
      Word("しちょう", "視聴", {{"市長", 1000}})};
  segments[0].fixed = true;
  EXPECT_EQ(Texts(segments), (List{"機械市長"}));
}

TEST(RetryConversionTest, WordOverChosenSegmentIsNotProposed) {
  std::vector<RetrySegment> segments = {
      Word("あ", "亜", {{"亜以", 1000, 2}, {"阿", 1000}}), Word("い", "胃")};
  EXPECT_EQ(Texts(segments), (List{"亜以", "阿胃"}));
  segments[1].fixed = true;
  EXPECT_EQ(Texts(segments), (List{"阿胃"}));
}

TEST(RetryConversionTest, WordOverSegmentsGivesPlaceToOnesOfOne) {
  std::vector<RetrySegment> segments = {Word("あ", "亜以", {{"阿", 1000}}),
                                        Word("い", "胃")};
  segments[0].span = 2;
  EXPECT_EQ(RetryText(segments), "亜以");
  EXPECT_EQ(Texts(segments), (List{"阿胃"}));
}

TEST(RetryConversionTest, FarWorseWordsAreLeftOut) {
  // 500 is a factor of e: 6.0 below the best is the limit.
  EXPECT_EQ(Texts({Word("き", "木", {{"気", 1000}, {"機", 9000}})}),
            (List{"気"}));
  // The best can be the word shown: nothing near it, nothing to show.
  EXPECT_TRUE(Texts({Word("かいしゃの", "会社の",
                          {{"會社の", 5200}, {"回社の", 6200}})})
                  .empty());
  // Or another word, likelier than the one shown.
  EXPECT_EQ(Texts({Word("き", "木", {{"気", 1}, {"機", 2900}, {"器", 3100}})}),
            (List{"気", "機"}));
  // Each segment by its own best.
  EXPECT_EQ(Texts({Word("しちょうを", "視聴を", {{"市長を", 1}}),
                   Word("おくる", "送る", {{"贈る", 3500}, {"お佝僂", 9000}})}),
            (List{"市長を送る", "視聴を贈る"}));
  // Zenz lists the お of おくる, not お佝僂.
  const Tokens tokens =
      Check({{"送", -0.5f, {{"お", -1.5f}, {"贈", -2.0f}}}, {"る", 0.0f, {}}});
  EXPECT_EQ(Texts({Word("おくる", "送る", {{"贈る", 1600}, {"お佝僂", 9700}})},
                  &tokens),
            (List{"贈る"}));
}

// More than one round shows: a text the converter cannot make gives its place
// to the next one.
TEST(RetryConversionTest, EveryTextOnceInOrder) {
  std::vector<engine::RetryAlternative> words;
  for (const char* value : {"亜", "以", "宇", "江", "尾", "加", "木", "九"}) {
    words.push_back({value, 1000});
    words.push_back({value, 1000});
  }
  const List texts = Texts({Word("き", "気", words)});
  EXPECT_GT(texts.size(), kMaxRetryTexts);
  EXPECT_EQ(texts, (List{"亜", "以", "宇", "江", "尾", "加", "木", "九"}));
}

TEST(RetryConversionTest, ZenzOrdersTheWords) {
  const std::vector<RetrySegment> segments = {
      Word("しちょう", "視聴", {{"試聴", 1000}, {"市長", 1500}})};
  const Tokens tokens =
      Check({{"視", -2.0f, {{"視", -2.0f}, {"市", -0.5f}}}, {"聴", -0.1f, {}}});
  EXPECT_EQ(Texts(segments, &tokens).front(), "市長");
  EXPECT_EQ(Texts(segments).front(), "試聴");
  // A check of another text says nothing of this one.
  const Tokens other =
      Check({{"市", -0.5f, {{"市", -0.5f}}}, {"長", 0.0f, {}}});
  EXPECT_EQ(Texts(segments, &other), Texts(segments));
  // An answer in full width, of a text and words in either.
  const std::vector<RetrySegment> mixed = {
      Word("abcの", "ＡＢＣの", {}),
      Word("しちょう", "視聴", {{"試聴", 1000}, {"市長", 1500}})};
  const Tokens wide = Check({{"ＡＢＣ", -0.1f, {}},
                             {"の", -0.1f, {}},
                             {"視", -2.0f, {{"視", -2.0f}, {"市", -0.5f}}},
                             {"聴", -0.1f, {}}});
  EXPECT_EQ(Texts(mixed, &wide).front(), "ＡＢＣの市長");
  const std::vector<RetrySegment> letter = {
      Word("えいきゅう", "永久", {{"営求", 1000}, {"Ａ級", 1500}})};
  const Tokens level = Check({{"永久", -2.0f, {{"Ａ級", -0.5f}}}});
  EXPECT_EQ(Texts(letter, &level).front(), "Ａ級");
}

// A word without a cost says nothing of the others.
TEST(RetryConversionTest, WordsWithoutACostStay) {
  RetrySegment shown = Word("き", "木", {{"気", 5000}, {"機", 5500}});
  shown.cost = 0;
  EXPECT_EQ(Texts({shown}), (List{"気", "機"}));
  shown.alternatives.push_back({"器", 9000});
  EXPECT_EQ(Texts({shown}), (List{"気", "機"}));
  EXPECT_EQ(Texts({Word("き", "木", {{"記", 0}, {"気", 3400}, {"機", 9000}})}),
            (List{"記", "気"}));
  shown = Word("き", "木", {{"記", 0}, {"気", 1000}});
  shown.cost = 10000;
  EXPECT_EQ(Texts({shown}), (List{"記", "気"}));
}

// Registered by the user, or first for what the user chose before.
TEST(RetryConversionTest, TheUsersOwnWordsStay) {
  std::vector<engine::RetryAlternative> words;
  for (const char* value : {"亜", "以", "宇", "江", "尾", "加", "木", "九"}) {
    words.push_back({value, 1000});
  }
  words.push_back({"貴", 9000});
  words.push_back({"鬼", 9000, 1, true});
  EXPECT_EQ(Texts({Word("き", "気", words)}).back(), "鬼");
  EXPECT_EQ(Texts({Word("き", "気", words)}).size(), 9);
  // The same word again, from the dictionary first.
  EXPECT_EQ(Texts({Word("き", "気", {{"鬼", 9000}, {"鬼", 9500, 1, true}})}),
            (List{"鬼"}));
  // However many there are, the best of the others is still there.
  words.clear();
  for (const char* value :
       {"亜", "以", "宇", "江", "尾", "加", "木", "九", "毛", "古"}) {
    words.push_back({value, 9000, 1, true});
  }
  words.push_back({"機", 1500});
  EXPECT_EQ(Texts({Word("き", "気", words)}).front(), "機");
}

// Eight of a segment, those far from the best not counted.
TEST(RetryConversionTest, FarWordsTakeNoPlace) {
  std::vector<engine::RetryAlternative> words;
  for (const char* value : {"亜", "以", "宇", "江", "尾", "加", "木", "九"}) {
    words.push_back({value, 9000});
  }
  words.push_back({"機", 1500});
  EXPECT_EQ(Texts({Word("き", "気", words)}), (List{"機"}));
}

TEST(RetryConversionTest, ScoreIsOfTheTextAsked) {
  const Tokens tokens = Check({{"Ab", -1.0f, {}}, {"機", -2.0f, {}}});
  // Zenz's vocabulary has ASCII in half width.
  EXPECT_NEAR(RetryScore(tokens, "Ａｂ機").value(), -3.1f, 1e-4);
  EXPECT_FALSE(RetryScore(tokens, "Ab気").has_value());
  EXPECT_FALSE(RetryScore({}, "").has_value());
  EXPECT_FALSE(RetryScore({{"Ab機", -1.0f, {}}}, "Ab機").has_value());
  EXPECT_FALSE(RetryScore(Check({{"機", -INFINITY, {}}}), "機").has_value());
}

struct Scored {
  std::string text;
  float score;
};

// The order of the texts with one word replaced, by these scores; the text
// joined from them is among them when it has a score.
List Order(const std::vector<RetrySegment>& segments, float shown,
           const std::vector<Scored>& scores) {
  std::vector<RetryProposal> proposals = ProposeRetries(segments, nullptr);
  const auto score = [&](const RetryProposal& proposal) {
    for (const Scored& scored : scores) {
      if (scored.text == proposal.text) return scored.score;
    }
    ADD_FAILURE() << proposal.text;
    return 0.0f;
  };
  const auto scored = [&] {
    std::vector<ScoredRetry> result;
    for (const RetryProposal& proposal : proposals) {
      result.push_back({&proposal, score(proposal)});
    }
    return result;
  };
  if (auto joined = JoinRetries(segments, scored(), shown)) {
    proposals.push_back(*std::move(joined));
  }
  List texts;
  for (const size_t i : OrderRetries(segments, scored(), shown)) {
    texts.push_back(proposals[i].text);
  }
  return texts;
}

TEST(RetryConversionTest, ScoresOrderTheTexts) {
  const std::vector<RetrySegment> segments = {
      Word("くすりが", "薬が"),
      Word("きく", "聞く", {{"聴く", 1000}, {"菊", 1000}, {"効く", 1000}})};
  EXPECT_EQ(Order(segments, -8,
                  {{"薬が聴く", -9}, {"薬が菊", -8.5f}, {"薬が効く", -1}}),
            (List{"薬が効く", "薬が菊", "薬が聴く"}));
  // Equal: the dictionary's order.
  EXPECT_EQ(
      Order(segments, -8, {{"薬が聴く", -9}, {"薬が菊", -9}, {"薬が効く", -9}}),
      (List{"薬が聴く", "薬が菊", "薬が効く"}));
}

TEST(RetryConversionTest, BrokenTextsAreLeftOut) {
  const std::vector<RetrySegment> segments = {
      Word("くすりが", "薬が"),
      Word("きく", "聞く", {{"聴く", 1000}, {"菊", 1000}, {"効く", 1000}})};
  // From the best word in this place, though the text shown is no better.
  EXPECT_EQ(Order(segments, -8,
                  {{"薬が聴く", -9}, {"薬が菊", -9.5f}, {"薬が効く", -1}}),
            (List{"薬が効く", "薬が聴く"}));
  // Better than the text shown stays.
  EXPECT_EQ(Order(segments, -12,
                  {{"薬が聴く", -11}, {"薬が菊", -13}, {"薬が効く", -1}}),
            (List{"薬が効く", "薬が聴く"}));
  // The user's own word stays.
  std::vector<RetrySegment> own = segments;
  own[1].alternatives[1].own = true;
  EXPECT_EQ(
      Order(own, 0, {{"薬が聴く", -30}, {"薬が菊", -30}, {"薬が効く", -1}}),
      (List{"薬が効く", "薬が菊"}));
}

// Another place that is broken, too, does not count.
TEST(RetryConversionTest, EachPlaceHasItsOwnBest) {
  const std::vector<RetrySegment> segments = {
      Word("きかいを", "機会を", {{"機械を", 1000}, {"奇怪を", 1000}}),
      Word("かう", "飼う", {{"買う", 1000}})};
  EXPECT_EQ(Order(segments, -20,
                  {{"機械を飼う", -10},
                   {"奇怪を飼う", -20.5f},
                   {"機会を買う", -10},
                   {"機械を買う", 0}}),
            (List{"機械を買う", "機械を飼う", "機会を買う"}));
  EXPECT_EQ(Order(segments, -20,
                  {{"機械を飼う", -21},
                   {"奇怪を飼う", -22},
                   {"機会を買う", -1},
                   {"機械を買う", 0}}),
            (List{"機会を買う", "機械を飼う", "奇怪を飼う"}));
  // Nor does the text with both replaced.
  EXPECT_EQ(Order(segments, -20,
                  {{"機械を飼う", -19},
                   {"奇怪を飼う", -22},
                   {"機会を買う", -19},
                   {"機械を買う", 0}}),
            (List{"機械を買う", "機械を飼う", "機会を買う", "奇怪を飼う"}));
}

// Zenz's score says little of a word alone.
TEST(RetryConversionTest, NothingIsLeftOutOfOneWord) {
  const RetrySegment word =
      Word("きかいを", "機械を", {{"奇怪を", 1000}, {"機会を", 1000}});
  const std::vector<Scored> scores = {
      {"奇怪を", -30}, {"機会を", -2}, {"奇怪を。", -30}, {"機会を。", -2}};
  EXPECT_EQ(Order({word}, 0, scores), (List{"機会を", "奇怪を"}));
  EXPECT_EQ(Order({word, Word("。", "。")}, 0, scores),
            (List{"機会を。", "奇怪を。"}));
}

TEST(RetryConversionTest, WordsZenzPrefersAreJoined) {
  const std::vector<RetrySegment> segments = {
      Word("きかいを", "機会を", {{"器械を", 1000}, {"機械を", 1000}}),
      Word("かう", "飼う", {{"買う", 1000}})};
  // The best of each place, and where its own score puts it.
  EXPECT_EQ(Order(segments, -5,
                  {{"器械を飼う", -4},
                   {"機械を飼う", -3},
                   {"機会を買う", -1},
                   {"機械を買う", -2}}),
            (List{"機会を買う", "機械を買う", "機械を飼う", "器械を飼う"}));
  EXPECT_EQ(Order(segments, -5,
                  {{"器械を飼う", -4}, {"機械を飼う", -3}, {"機会を買う", -6}}),
            (List{"機械を飼う", "器械を飼う", "機会を買う"}));
}

TEST(RetryConversionTest, NothingWithoutAnotherWord) {
  EXPECT_TRUE(Texts({}).empty());
  EXPECT_TRUE(Texts({Word("き", "木")}).empty());
}

TEST(RetryReadingsTest, OneWord) {
  // Letters break up the reading typed: only the one meant counts.
  EXPECT_TRUE(IsOneWordCorrection(false, 1, 1));   // しちょう 資料
  EXPECT_TRUE(IsOneWordCorrection(false, 2, 1));   // くだ／だい ください
  EXPECT_TRUE(IsOneWordCorrection(false, 1, 3));   // きかい 木か胃
  EXPECT_FALSE(IsOneWordCorrection(false, 3, 3));  // 会議の資料を送る
  EXPECT_TRUE(IsOneWordCorrection(true, 3, 1));    // ありがtぷ
  EXPECT_FALSE(IsOneWordCorrection(true, 1, 2));   // 宿題を和sる江田
}

TEST(RetryReadingsTest, ScoreIsWithoutTheEnd) {
  EXPECT_FLOAT_EQ(
      *RetryTextScore({{"資料", -3.0f, {}}, {"", -7.0f, {}}}, "資料"), -3.0f);
  EXPECT_FALSE(RetryTextScore({{"視聴", -3.0f, {}}, {"", -7.0f, {}}}, "資料"));
}

struct Reading {
  std::string name;
  std::optional<float> score;
  bool particle = false;
  bool letters = false;
  std::optional<float> typed;
  bool one_word = false;
  bool changes_length = false;
};

// Each as its name and place: 1, 2 or 3, clear ones with a mark.
std::string Place(const std::vector<Reading>& readings,
                  ReadingsFirst first = {true, true, true, true}) {
  std::vector<ReadingProposal> proposals;
  for (const Reading& reading : readings) {
    ReadingProposal proposal;
    proposal.text = reading.name;
    proposal.change.particle = reading.particle;
    proposal.has_letters = reading.letters;
    proposal.one_word = reading.one_word;
    proposal.changes_length = reading.changes_length;
    proposals.push_back(proposal);
  }
  std::vector<ScoredReading> scored;
  for (size_t i = 0; i < readings.size(); ++i) {
    scored.push_back({&proposals[i], readings[i].score, readings[i].typed});
  }
  std::string result;
  for (const PlacedReading& placed :
       PlaceReadings(scored, /*reference=*/-20, first)) {
    result += readings[placed.index].name +
              std::to_string(static_cast<int>(placed.place) + 1) +
              (placed.clear ? "!" : "") + (placed.before_fix ? "^ " : " ");
  }
  return result;
}

TEST(RetryReadingsTest, PlacesByTheScore) {
  // +10 comes first, +3 after the best, one of +1 after the second, the rest
  // not at all.
  EXPECT_EQ(Place({{"a", -18.5f}, {"b", -10}, {"c", -18}, {"d", -19.5f}}),
            "b1! c3 ");
  EXPECT_EQ(Place({{"a", -10.1f}, {"b", -17}}), "a2! b2! ");
  // A particle comes first from +3 on.
  EXPECT_EQ(Place({{"p", -17, true}, {"q", -17.1f, true}}), "p1! q3 ");
  EXPECT_EQ(Place({{"a", -17.1f}}), "a3 ");
  EXPECT_EQ(Place({{"a", -19}, {"p", -19.1f, true}}), "a3 ");
  // Two of a kind and three in all.
  EXPECT_EQ(Place({{"a", -1}, {"b", -2}, {"c", -3}, {"p", -4, true}}),
            "a1! b1! p1! ");
  EXPECT_EQ(Place({{"a", -1}, {"b", -4}, {"p", -2, true}, {"q", -3, true}}),
            "a1! p1! q1! ");
  // Each kind comes first by itself.
  const std::vector<Reading> kinds = {
      {"a", -1}, {"p", -2, true}, {"w", -3, false, true, -9, true}};
  EXPECT_EQ(Place(kinds, {}), "a2! p2! w2! ");
  EXPECT_EQ(Place(kinds, {.kana = true}), "a1! p2! w2! ");
  EXPECT_EQ(Place(kinds, {.particles = true}), "a2! p1! w2! ");
  EXPECT_EQ(Place(kinds, {.word_with_letters = true}), "a2! p2! w1! ");
  const std::vector<Reading> letters = {{"l", -1, false, true, -9}};
  EXPECT_EQ(Place(letters, {.letters = true}), "l1!^ ");
  EXPECT_EQ(Place(letters, {.kana = true, .word_with_letters = true}), "l2! ");
}

TEST(RetryReadingsTest, AWordAloneIsNeverFirst) {
  EXPECT_EQ(Place({{"a", -1, false, false, {}, true},
                   {"b", -21, false, false, {}, true},
                   {"c", -21, false, false, {}, true}}),
            "a2 b2 ");
  EXPECT_EQ(Place({{"a", -21.1f, false, false, {}, true}}), "");
  // One more for another number of keys, of a word alone.
  EXPECT_EQ(Place({{"a", -18.8f, false, false, {}, true, true},
                   {"b", -20.1f, false, false, {}, true, true},
                   {"c", -19.6f, false, false, {}, true}}),
            "c2 a2 ");
  EXPECT_EQ(Place({{"a", -20.1f, false, false, {}, true, true}}), "");
  EXPECT_EQ(Place({{"a", -16.9f, false, false, {}, false, true}}), "a2! ");
}

TEST(RetryReadingsTest, LettersCanBeMeant) {
  const auto word = [](float score, std::optional<float> typed, bool one) {
    return Place({{"w", score, false, true, typed, one}});
  };
  EXPECT_EQ(word(-10, -13, true), "w1!^ ");
  EXPECT_EQ(word(-10, -12.9f, true), "");  // macを
  EXPECT_EQ(word(-10, {}, true), "");
  EXPECT_EQ(word(-17, -20, true), "w2! ");
  EXPECT_EQ(word(-18, -21, true), "w2 ");  // as a word alone
  EXPECT_EQ(word(-21.5f, -30, true), "");
  EXPECT_EQ(word(-10, -13, false), "w1!^ ");
  EXPECT_EQ(word(-18, -21, false), "w3 ");
  EXPECT_EQ(word(-10, -11, false), "");
}

// Only one text goes before the one without an automatic correction.
TEST(RetryReadingsTest, OnlyTheLikeliestIsBeforeTheFix) {
  EXPECT_EQ(Place({{"a", -9, false, true, -30}, {"b", -2, false, true, -30}}),
            "b1!^ a1! ");
  EXPECT_EQ(Place({{"a", -9, false, true, -30}, {"k", -2}}), "k1! a1! ");
  EXPECT_EQ(Place({{"a", -9, false, true, -30}, {"p", -2, true}}), "p1! a1! ");
  EXPECT_EQ(Place({{"a", -9, false, true, -30}, {"b", {}}}), "a2! ");
}

// One text not known can be the better one.
TEST(RetryReadingsTest, NotFirstWithoutEveryScore) {
  EXPECT_EQ(Place({{"a", -1}, {"b", {}}, {"p", -2, true}}), "a2! p1! ");
  EXPECT_EQ(Place({{"a", -1}, {"p", -2, true}, {"q", {}, true}}), "a1! p2! ");
  EXPECT_EQ(Place({{"a", -1}, {"w", -2, false, true, {}, false}}), "a2! ");
}

TEST(RetryReadingsTest, ByTheDictionaryOneFarLikelier) {
  const auto place = [](std::vector<ReadingProposal> proposals) {
    std::vector<size_t> places;
    for (const PlacedReading& placed : PlaceReadingsByDictionary(proposals)) {
      EXPECT_EQ(placed.place, PlacedReading::Place::kAfterSecond);
      places.push_back(placed.index);
    }
    return places;
  };
  using Places = std::vector<size_t>;
  ReadingProposal particle{.cost = -9000}, letters{.cost = -9000};
  particle.change.particle = true;
  letters.has_letters = true;
  EXPECT_EQ(place({{.cost = -2499}}), Places());
  EXPECT_EQ(place({{.cost = -2500}, {.cost = -3000}, {.cost = 0}}),
            Places({1}));
  EXPECT_EQ(place({particle, letters}), Places());
}

// Texts of the reading typed as digits, the user's own as letters; the
// readings as + (clear) and - at their places.
std::string Arrange(absl::string_view texts,
                    const std::vector<PlacedReading>& readings,
                    size_t room = 6) {
  std::vector<bool> own;
  for (const char c : texts) own.push_back(c >= 'a');
  std::string result;
  for (const RetryChoice& choice : ArrangeRetries(own, readings, room)) {
    result += choice.reading ? (readings[choice.index].clear ? '+' : '-')
                             : texts[choice.index];
  }
  return result;
}

TEST(RetryReadingsTest, ArrangesTheRound) {
  using Place = PlacedReading::Place;
  const PlacedReading first{0, Place::kFirst, true};
  const PlacedReading clear{1, Place::kAfterBest, true};
  const PlacedReading word{1, Place::kAfterBest, false};
  const PlacedReading good{2, Place::kAfterSecond, false};
  // Alone, as before: two of the user's own have places.
  EXPECT_EQ(Arrange("12345678", {}), "123456");
  EXPECT_EQ(Arrange("1234567abc", {}), "1234ab");
  EXPECT_EQ(Arrange("a234567bcd", {}), "a2345b");
  EXPECT_EQ(Arrange("12345", {}, 2), "12");
  EXPECT_EQ(Arrange("12345", {}, 0), "");

  EXPECT_EQ(Arrange("12345678", {first, clear, good}), "+1+2-3");
  EXPECT_EQ(Arrange("12345678", {{0, Place::kAfterBest}, word}), "1--234");
  EXPECT_EQ(Arrange("1", {first, clear, good}), "+1+-");
  EXPECT_EQ(Arrange("", {{0, Place::kAfterBest, true}, clear, good}), "++-");
  // The best of the reading typed, one clear reading, the user's own.
  EXPECT_EQ(Arrange("1234567ab", {first, clear, good}, 1), "1");
  EXPECT_EQ(Arrange("1234567ab", {first, clear, good}, 2), "+1");
  EXPECT_EQ(Arrange("1234567ab", {first, clear, good}, 4), "+1ab");
  EXPECT_EQ(Arrange("1234567ab", {first, clear, good}, 5), "+1+ab");
  EXPECT_EQ(Arrange("1234567ab", {first, clear, good}), "+1+a-b");
}

}  // namespace
}  // namespace session
}  // namespace mozc
