// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/retry_conversion.h"

#include <cstddef>
#include <string>
#include <vector>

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
  EXPECT_EQ(Texts({Word("き", "木", {{"気", 0}, {"機", 2900}, {"器", 3100}})}),
            (List{"気", "機"}));
  // Each segment by its own best.
  EXPECT_EQ(Texts({Word("しちょうを", "視聴を", {{"市長を", 0}}),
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
}

TEST(RetryConversionTest, WordsZenzPrefersChangeTogetherFirst) {
  const std::vector<RetrySegment> segments = {
      Word("きかい", "機会", {{"器械", 1000}}),
      Word("しちょう", "視聴", {{"市長", 1000}})};
  const Tokens tokens = Check({{"機", -2.0f, {{"器", -0.5f}}},
                               {"会", -0.1f, {}},
                               {"視", -2.0f, {{"市", -0.3f}}},
                               {"聴", -0.1f, {}}});
  EXPECT_EQ(Texts(segments, &tokens),
            (List{"器械市長", "機会市長", "器械視聴"}));
}

TEST(RetryConversionTest, NothingWithoutAnotherWord) {
  EXPECT_TRUE(Texts({}).empty());
  EXPECT_TRUE(Texts({Word("き", "木")}).empty());
}

}  // namespace
}  // namespace session
}  // namespace mozc
