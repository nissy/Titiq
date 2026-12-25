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

TEST(RetryConversionTest, DictionaryOrderWithoutZenz) {
  EXPECT_EQ(Texts({Word("きかい", "機会",
                        {{"機会", 1000}, {"機械", 1100}, {"奇怪", 2500}})}),
            (List{"機械", "奇怪"}));
}

TEST(RetryConversionTest, OnlyOtherWordsAreProposed) {
  EXPECT_EQ(Texts({Word("きかい", "機会",
                        {{"きかい", 1000},
                         {"キカイ", 1000},
                         {"ｷｶｲ", 1000},
                         {"kikai", 1000},
                         {"☆", 1000},
                         {"", 1000},
                         {"機会", 900},
                         {"機械", 1500}})}),
            (List{"機械"}));
  // Width and the kind of kana.
  EXPECT_TRUE(Texts({Word("abc", "abc", {{"ＡＢＣ", 1000}, {"ａｂｃ", 1000}})})
                  .size() <= 1);
  EXPECT_TRUE(Texts({Word("こーひー", "コーヒー", {{"ｺｰﾋｰ", 1000}})}).empty());
}

TEST(RetryConversionTest, AnotherStyleOfTheNumberIsNotAnotherWord) {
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
}

TEST(RetryConversionTest, AtMostSixAndNoneTwice) {
  std::vector<engine::RetryAlternative> words;
  for (const char* value : {"亜", "以", "宇", "江", "尾", "加", "木", "九"}) {
    words.push_back({value, 1000});
    words.push_back({value, 1000});
  }
  const List texts = Texts({Word("き", "気", words)});
  EXPECT_EQ(texts.size(), kMaxRetryTexts);
  EXPECT_EQ(texts, (List{"亜", "以", "宇", "江", "尾", "加"}));
}

Tokens Check(std::vector<zenz::ZenzTokenInfo> tokens) {
  tokens.push_back({"", -0.1f, {}});
  return tokens;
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
