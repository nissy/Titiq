// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/zenz_verify_fixer.h"

#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "testing/gunit.h"
#include "zenz/zenz_token_info.h"

namespace mozc::session {
namespace {

using Kind = ZenzVerifyFixer::Step::Kind;
using Stop = ZenzVerifyFixer::Stop;
using ::mozc::zenz::ZenzTokenInfo;

ZenzTokenInfo Token(std::string bytes, float logprob,
                    std::vector<std::pair<std::string, float>> top) {
  ZenzTokenInfo token;
  token.bytes = std::move(bytes);
  token.logprob = logprob;
  for (auto& [b, lp] : top) {
    token.top.push_back({std::move(b), lp});
  }
  return token;
}

ZenzTokenInfo End(float logprob = -0.01f) {
  return Token("", logprob, {{"", logprob}});
}

// A check that agrees with every token of `sentence` (one per character).
std::vector<ZenzTokenInfo> Agreeing(const std::string& sentence,
                                    float logprob = -0.1f) {
  std::vector<ZenzTokenInfo> tokens;
  for (size_t i = 0; i < sentence.size();) {
    const size_t n = (static_cast<unsigned char>(sentence[i]) < 0x80) ? 1 : 3;
    const std::string ch = sentence.substr(i, n);
    tokens.push_back(Token(ch, logprob, {{ch, logprob}}));
    i += n;
  }
  tokens.push_back(End());
  return tokens;
}

ZenzVerifyFixer::Readings ReadingsOf(
    const std::vector<std::pair<std::string, std::string>>& segments) {
  ZenzVerifyFixer::Readings readings;
  for (const auto& [key, value] : segments) {
    readings.push_back({key, value, key.size()});
  }
  return readings;
}

TEST(FindZenzVerifyDisagreementTest, PassesOverProtectedWords) {
  // 今日は飴: 飴 (character 3) is the user's word.
  const std::vector<ZenzTokenInfo> tokens = {
      Token("今日", -0.1f, {{"今日", -0.1f}}),
      Token("は", -0.1f, {{"は", -0.1f}}),
      Token("飴", -2.5f, {{"雨", -0.1f}, {"飴", -2.5f}}),
      End(),
  };
  EXPECT_TRUE(FindZenzVerifyDisagreement(tokens, "今日は飴", 1.0f).has_value());
  EXPECT_FALSE(
      FindZenzVerifyDisagreement(tokens, "今日は飴", 1.0f, {{3, 4}}).has_value());
  EXPECT_TRUE(
      FindZenzVerifyDisagreement(tokens, "今日は飴", 1.0f, {{0, 2}}).has_value());
}

TEST(FindZenzVerifyDisagreementTest, FindsWhereZenzPrefersAnotherCharacter) {
  // 今日|は|飴 : Zenz prefers 雨 by 2.4 and 天 by 1.2 at the third token.
  const std::vector<ZenzTokenInfo> tokens = {
      Token("今日", -0.1f, {{"今日", -0.1f}}),
      Token("は", -0.1f, {{"は", -0.1f}, {"も", -3.0f}}),
      Token("飴", -2.5f, {{"雨", -0.1f}, {"天", -1.3f}, {"飴", -2.5f}}),
      End(),
  };
  const auto found = FindZenzVerifyDisagreement(tokens, "今日は飴", 1.0f);
  ASSERT_TRUE(found.has_value());
  EXPECT_EQ(found->offset, std::string("今日は").size());
  EXPECT_FLOAT_EQ(found->margin, 2.4f);
  ASSERT_EQ(found->choices.size(), 2);
  EXPECT_EQ(found->choices[0].first, "雨");
  EXPECT_EQ(found->choices[1].first, "天");

  // Under the threshold, Zenz agrees enough.
  EXPECT_FALSE(FindZenzVerifyDisagreement(tokens, "今日は飴", 3.0f));
}

TEST(FindZenzVerifyDisagreementTest, PassesOverTheEndAndLongerTokens) {
  const std::vector<ZenzTokenInfo> tokens = {
      // The end is no choice in the middle; 今日 goes on with 今.
      Token("今", -1.5f, {{"", -0.2f}, {"今日", -0.3f}, {"今", -1.5f}}),
      Token("日", -0.1f, {{"日", -0.1f}}),
      End(),
  };
  EXPECT_FALSE(FindZenzVerifyDisagreement(tokens, "今日", 1.0f));
}

TEST(FindZenzVerifyDisagreementTest, CountsWidthsAsTheSame) {
  const std::vector<ZenzTokenInfo> tokens = {
      Token("2", -3.0f, {{"２", -0.1f}, {"2", -3.0f}}),
      End(),
  };
  EXPECT_FALSE(FindZenzVerifyDisagreement(tokens, "2", 1.0f));
}

TEST(FindZenzVerifyDisagreementTest, MeasuresAnUnseenTokenBelowTheLeast) {
  const std::vector<ZenzTokenInfo> tokens = {
      Token("儛", -12.0f, {{"神", -0.1f}, {"寺", -5.0f}}),
      End(),
  };
  const auto found = FindZenzVerifyDisagreement(tokens, "儛", 1.0f);
  ASSERT_TRUE(found.has_value());
  EXPECT_FLOAT_EQ(found->margin, 4.9f);  // Against 寺, the least reported.
  ASSERT_EQ(found->choices.size(), 1);
  EXPECT_EQ(found->choices[0].first, "神");
}

TEST(FindZenzVerifyDisagreementTest, RefusesTokensThatDoNotSpellTheSentence) {
  EXPECT_FALSE(FindZenzVerifyDisagreement(Agreeing("雨"), "飴だ", 1.0f));
}

TEST(ZenzVerifyFixerTest, DictionaryCheckUsesEachProposalsMargin) {
  ZenzVerifyFixer fixer("飴", 1.0f);
  using Check = SurfacePrefixConstraint::SpellingCheck;
  EXPECT_TRUE(fixer.SuggestionConstraint(false).prefix.empty());
  fixer.OnVerified(std::vector<zenz::ZenzTokenInfo>{
      Token("飴", -3.5f, {{"雨", -0.5f}, {"天", -1.5f}, {"飴", -3.5f}}),
      End(),
  });
  ASSERT_EQ(fixer.NextStep().text, "雨");
  EXPECT_EQ(fixer.SuggestionConstraint(false).spelling_check, Check::kWord);
  EXPECT_EQ(fixer.SuggestionConstraint(true).spelling_check, Check::kBoth);
  fixer.OnConverted({"飴", false, false});
  ASSERT_EQ(fixer.NextStep().text, "天");
  EXPECT_EQ(fixer.SuggestionConstraint(false).spelling_check, Check::kBoth);
  EXPECT_EQ(fixer.SuggestionConstraint(false).reviewed_value, "飴");
}

TEST(ZenzVerifyFixerTest, KeepsTheSentenceZenzAgreesWith) {
  ZenzVerifyFixer fixer("雨だ", 1.0f);
  ZenzVerifyFixer::Step step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kVerify);
  EXPECT_EQ(step.text, "雨だ");
  fixer.OnVerified(Agreeing("雨だ"));
  EXPECT_TRUE(fixer.done());
  EXPECT_EQ(fixer.stop(), Stop::kPassed);
  EXPECT_EQ(fixer.sentence(), "雨だ");
  EXPECT_TRUE(fixer.prefix().empty());
}

TEST(ZenzVerifyFixerTest, FixesWhereZenzDisagreesAndChecksAgain) {
  ZenzVerifyFixer fixer("今日は飴", 1.0f);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("今日", -0.1f, {{"今日", -0.1f}}),
      Token("は", -0.1f, {{"は", -0.1f}}),
      Token("飴", -2.5f, {{"雨", -0.1f}, {"天", -1.3f}, {"飴", -2.5f}}),
      End(),
  });
  ZenzVerifyFixer::Step step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kConvert);
  EXPECT_EQ(step.text, "今日は雨");
  // No path with 雨: the next choice.
  fixer.OnConverted({"今日は飴", false, false});
  step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kConvert);
  EXPECT_EQ(step.text, "今日は天");
  fixer.OnConverted({"今日は天気", true, false});
  step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kVerify);
  EXPECT_EQ(step.text, "今日は天気");
  fixer.OnVerified(Agreeing("今日は天気"));
  EXPECT_EQ(fixer.stop(), Stop::kPassed);
  EXPECT_EQ(fixer.sentence(), "今日は天気");
  EXPECT_EQ(fixer.prefix(), "今日は天");
  EXPECT_EQ(fixer.fixes(), 1);
  EXPECT_EQ(fixer.verifies(), 2);
}

TEST(ZenzVerifyFixerTest, KeepsSpellingAndReusesScoreForLaterCorrection) {
  ZenzVerifyFixer fixer("方の飴", 1.0f);
  fixer.SupplyFocus({{"方", "かた"}, {"の"}, {"飴", "雨"}});
  const auto first = Token("方", -5.0f, {{"か", -0.1f}, {"方", -5.0f}});
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      first, Token("の", -0.1f, {{"の", -0.1f}}),
      Token("飴", -3.0f, {{"雨", -0.1f}, {"飴", -3.0f}}), End()});
  ASSERT_EQ(fixer.NextStep().text, "か");
  fixer.OnKeptSpelling();
  ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
  EXPECT_EQ(fixer.NextStep().text, "方の雨");
  EXPECT_EQ(fixer.verifies(), 1);
  EXPECT_EQ(fixer.fixes(), 0);
  fixer.SupplyFocus({{"方", "かた"}, {"の"}, {"雨"}});
  fixer.OnConverted({"方の雨", true, false});
  auto second = Agreeing("方の雨");
  second.front() = first;
  fixer.OnVerified(second);
  EXPECT_EQ(fixer.stop(), Stop::kPassed);
  EXPECT_EQ(fixer.sentence(), "方の雨");
  EXPECT_EQ(fixer.verifies(), 2);
  fixer.StartFocus(fixer.sentence());
  EXPECT_FALSE(fixer.focusing());
}

TEST(ZenzVerifyFixerTest, SkippingSpellingStillRespectsProtectedWords) {
  ZenzVerifyFixer fixer("方の飴", 1.0f, {{2, 3}});
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("方", -5.0f, {{"か", -0.1f}, {"方", -5.0f}}),
      Token("の", -0.1f, {{"の", -0.1f}}),
      Token("飴", -3.0f, {{"雨", -0.1f}, {"飴", -3.0f}}), End()});
  fixer.OnKeptSpelling();
  EXPECT_EQ(fixer.stop(), Stop::kPassed);
  EXPECT_EQ(fixer.sentence(), "方の飴");
  EXPECT_EQ(fixer.verifies(), 1);
}

TEST(ZenzVerifyFixerTest, LimitsRespellingsWithoutExtraScores) {
  ZenzVerifyFixer fixer("方方方方", 1.0f);
  const auto token = Token("方", -5, {{"か", -1}, {"方", -5}});
  fixer.OnVerified(
      std::vector<ZenzTokenInfo>{token, token, token, token, End()});
  for (const char* prefix : {"か", "方か", "方方か", "方方方か"}) {
    ASSERT_EQ(fixer.NextStep().text, prefix);
    fixer.OnKeptSpelling();
  }
  EXPECT_EQ(fixer.stop(), Stop::kKeptWord);
  EXPECT_EQ(fixer.sentence(), "方方方方");
  EXPECT_EQ(fixer.fixes(), 0);
  EXPECT_EQ(fixer.verifies(), 1);
}

TEST(ZenzVerifyFixerTest, ScoreFallbackKeepsSpellingOutOfFocus) {
  ZenzVerifyFixer fixer("方の飴", 1.0f);
  fixer.SupplyFocus({{"方", "かた"}, {"の"}, {"飴", "雨"}}, 4);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("方", -5, {{"か", -1}, {"方", -5}}), Token("の", -1, {}),
      Token("飴", -3, {{"雨", -1}, {"飴", -3}}), End()});
  fixer.OnKeptSpelling();
  ASSERT_EQ(fixer.NextStep().text, "方の雨");
  fixer.OnConverted({"方の雨", true, false});
  fixer.SupplyFocus({{"方"}, {"の"}, {"雨"}}, 5);
  fixer.OnVerified(Agreeing("方の雨", -5));
  ASSERT_EQ(fixer.stop(), Stop::kScoreWorse);
  ASSERT_EQ(fixer.sentence(), "方の飴");
  fixer.StartFocus(fixer.sentence());
  EXPECT_EQ(fixer.FocusSource(), 4);
  EXPECT_EQ(fixer.FocusTarget(), "方の雨");
  fixer.ScoreFocus(Agreeing("方の雨"));
  EXPECT_FALSE(fixer.focusing());
  ASSERT_EQ(fixer.FocusChanges().size(), 1);
  EXPECT_EQ(fixer.FocusChanges()[0].first, 2);
  EXPECT_EQ(fixer.FocusChanges()[0].second, "雨");
}

TEST(ZenzVerifyFixerTest, KeepsMozcsSentenceWithoutAPath) {
  ZenzVerifyFixer fixer("飴", 1.0f);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("飴", -2.5f, {{"雨", -0.1f}, {"飴", -2.5f}}), End()});
  fixer.OnConverted({"飴", false, false});
  EXPECT_EQ(fixer.stop(), Stop::kNoPath);
  EXPECT_EQ(fixer.sentence(), "飴");
  EXPECT_TRUE(fixer.prefix().empty());
}

TEST(ZenzVerifyFixerTest, KeepsAKanjiWordOfMozcs) {
  ZenzVerifyFixer fixer("突厥", 1.0f);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("突厥", -5.0f, {{"特", -0.1f}, {"突厥", -5.0f}}), End()});
  fixer.OnConverted({"突厥", false, true});
  EXPECT_EQ(fixer.stop(), Stop::kKeptWord);
  EXPECT_EQ(fixer.sentence(), "突厥");
}

TEST(ZenzVerifyFixerTest, KeepsTheSentenceBeforeAFixZenzLikesLess) {
  ZenzVerifyFixer fixer("飴", 1.0f);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("飴", -2.5f, {{"雨", -0.1f}, {"飴", -2.5f}}), End(-0.1f)});
  fixer.OnConverted({"雨", true, false});
  // The fixed sentence's total is lower than -2.6.
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("雨", -2.0f, {{"雨", -2.0f}}), End(-1.0f)});
  EXPECT_EQ(fixer.stop(), Stop::kScoreWorse);
  EXPECT_EQ(fixer.sentence(), "飴");
  EXPECT_TRUE(fixer.prefix().empty());
}

TEST(ZenzVerifyFixerTest, ReadsTheWholeNumberZenzWrites) {
  ZenzVerifyFixer fixer("二千五年", 1.0f);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("二", -6.0f, {{"2", -0.1f}, {"二", -6.0f}}),
      Token("千", -0.1f, {{"千", -0.1f}}),
      Token("五", -0.1f, {{"五", -0.1f}}),
      Token("年", -0.1f, {{"年", -0.1f}}),
      End(),
  });
  ZenzVerifyFixer::Step step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kVerify);
  EXPECT_EQ(step.text, "2");
  // After "2" Zenz writes 0, 0, 5 and then 年.
  for (const char* next : {"0", "0", "5", "年"}) {
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("2", -0.1f, {{"2", -0.1f}}), Token("", -0.1f, {{next, -0.1f}})});
  }
  step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kConvert);
  EXPECT_EQ(step.text, "2005");
  fixer.OnConverted({"2005年", true, false});
  fixer.OnVerified(Agreeing("2005年"));
  EXPECT_EQ(fixer.stop(), Stop::kPassed);
  EXPECT_EQ(fixer.sentence(), "2005年");
}

// Zenz's answer for `text`, preferring `other` to its character `at`.
std::vector<ZenzTokenInfo> Preferring(const std::string& text, size_t at,
                                      const std::string& other) {
  std::vector<ZenzTokenInfo> tokens = Agreeing(text);
  tokens[at].logprob = -5.0f;
  tokens[at].top = {{other, -0.1f}, {tokens[at].bytes, -5.0f}};
  return tokens;
}

TEST(ZenzVerifyFixerTest, ReadsTheWholeKatakanaWordZenzWrites) {
  ZenzVerifyFixer fixer("レザン塗布は学者", 1.0f);
  fixer.SupplyReadings(
      ReadingsOf({{"れざんとふは", "レザン塗布は"}, {"がくしゃ", "学者"}}));
  fixer.OnVerified(Preferring("レザン塗布は学者", 3, "ト"));
  ZenzVerifyFixer::Step step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kVerify);
  EXPECT_EQ(step.text, "レザントフハガクシャ");
  fixer.OnVerified(Preferring("レザントフハガクシャ", 5, "は"));
  step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kConvert);
  EXPECT_EQ(step.text, "レザントフは");
  fixer.OnConverted({"レザントフは学者", true, false});
  fixer.OnVerified(Agreeing("レザントフは学者"));
  EXPECT_EQ(fixer.stop(), Stop::kPassed);
  EXPECT_EQ(fixer.sentence(), "レザントフは学者");
  EXPECT_EQ(fixer.fixes(), 1);
  // れざんとふ is 15 bytes from the start, レザン of Mozc's own included.
  using Places = std::vector<std::pair<size_t, size_t>>;
  EXPECT_EQ(fixer.katakana_words(), (Places{{0, 15}}));
}

TEST(ZenzVerifyFixerTest, KatakanaWordWithoutAPathFallsBackToTheCharacter) {
  ZenzVerifyFixer fixer("レザン塗布は学者", 1.0f);
  fixer.SupplyReadings(
      ReadingsOf({{"れざんとふは", "レザン塗布は"}, {"がくしゃ", "学者"}}));
  fixer.OnVerified(Preferring("レザン塗布は学者", 3, "ト"));
  fixer.OnVerified(Preferring("レザントフハガクシャ", 5, "は"));
  EXPECT_EQ(fixer.NextStep().text, "レザントフは");
  fixer.OnConverted({"", false, false});
  EXPECT_EQ(fixer.NextStep().kind, Kind::kConvert);
  EXPECT_EQ(fixer.NextStep().text, "レザント");
  fixer.OnConverted({"", false, false});
  EXPECT_EQ(fixer.stop(), Stop::kNoPath);
  EXPECT_EQ(fixer.sentence(), "レザン塗布は学者");
  EXPECT_TRUE(fixer.katakana_words().empty());
}

TEST(ZenzVerifyFixerTest, KatakanaWordOfAFixZenzLikesLessIsForgotten) {
  ZenzVerifyFixer fixer("レザン塗布は学者", 1.0f);
  fixer.SupplyReadings(
      ReadingsOf({{"れざんとふは", "レザン塗布は"}, {"がくしゃ", "学者"}}));
  fixer.OnVerified(Preferring("レザン塗布は学者", 3, "ト"));
  fixer.OnVerified(Preferring("レザントフハガクシャ", 5, "は"));
  fixer.OnConverted({"レザントフは学者", true, false});
  fixer.OnVerified(Agreeing("レザントフは学者", -5.0f));
  // The word alone is given up; the character is tried as before.
  EXPECT_EQ(fixer.sentence(), "レザン塗布は学者");
  EXPECT_TRUE(fixer.katakana_words().empty());
  EXPECT_EQ(fixer.fixes(), 0);
  ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
  EXPECT_EQ(fixer.NextStep().text, "レザント");
  fixer.OnConverted({"", false, false});
  EXPECT_EQ(fixer.stop(), Stop::kNoPath);
}

TEST(ZenzVerifyFixerTest, KatakanaWordForOrdinaryWordsNeedsAClearGain) {
  // Per character of the fixed sentence; Mozc's own totals about -5.6.
  for (const auto& [logprob, taken] :
       {std::pair(-0.1f, true), std::pair(-0.45f, false)}) {
    ZenzVerifyFixer fixer("未入力の文字", 1.0f);
    fixer.SupplyReadings(
        ReadingsOf({{"みにゅうりょくの", "未入力の"}, {"もじ", "文字"}}));
    fixer.OnVerified(Preferring("未入力の文字", 0, "ミ"));
    EXPECT_EQ(fixer.NextStep().text, "ミニュウリョクノモジ");
    fixer.OnVerified(Preferring("ミニュウリョクノモジ", 7, "の"));
    EXPECT_EQ(fixer.NextStep().text, "ミニュウリョクの");
    EXPECT_TRUE(fixer.SuggestionConstraint(false).proposes_katakana_word);
    fixer.OnConverted({"ミニュウリョクの文字", true, false});
    fixer.OnVerified(Agreeing("ミニュウリョクの文字", logprob));
    EXPECT_EQ(fixer.sentence(),
              taken ? "ミニュウリョクの文字" : "未入力の文字");
    if (!taken) {
      EXPECT_EQ(fixer.NextStep().kind, Kind::kConvert);
      EXPECT_EQ(fixer.NextStep().text, "ミ");
      EXPECT_FALSE(fixer.SuggestionConstraint(false).proposes_katakana_word);
      EXPECT_TRUE(fixer.SuggestionConstraint(false).katakana_words.empty());
    }
  }
}

TEST(ZenzVerifyFixerTest, KatakanaWordNeedsAKnownPlaceAndThreeCharacters) {
  {
    // Mozc took the reading for another (a fixed mistake): so is this place.
    ZenzVerifyFixer fixer("塗布は", 1.0f);
    fixer.SupplyReadings({{"とふは", "塗布は", 12}});
    fixer.OnVerified(Preferring("塗布は", 0, "ト"));
    EXPECT_EQ(fixer.NextStep().kind, Kind::kConvert);
    EXPECT_EQ(fixer.NextStep().text, "ト");
  }
  {
    // Kanji before the edit in its segment: the place is unknown.
    ZenzVerifyFixer fixer("山田塗布は", 1.0f);
    fixer.SupplyReadings(ReadingsOf({{"やまだとふは", "山田塗布は"}}));
    fixer.OnVerified(Preferring("山田塗布は", 2, "ト"));
    EXPECT_EQ(fixer.NextStep().kind, Kind::kConvert);
    EXPECT_EQ(fixer.NextStep().text, "山田ト");
  }
  {
    // ト and フ are only two.
    ZenzVerifyFixer fixer("塗布は", 1.0f);
    fixer.SupplyReadings(ReadingsOf({{"とふは", "塗布は"}}));
    fixer.OnVerified(Preferring("塗布は", 0, "ト"));
    EXPECT_EQ(fixer.NextStep().text, "トフハ");
    fixer.OnVerified(Preferring("トフハ", 2, "は"));
    EXPECT_EQ(fixer.NextStep().kind, Kind::kConvert);
    EXPECT_EQ(fixer.NextStep().text, "ト");
  }
  {
    // A failed reading leaves the character.
    ZenzVerifyFixer fixer("塗布は", 1.0f);
    fixer.SupplyReadings(ReadingsOf({{"とふは", "塗布は"}}));
    fixer.OnVerified(Preferring("塗布は", 0, "ト"));
    fixer.OnVerified(std::nullopt);
    EXPECT_EQ(fixer.NextStep().kind, Kind::kConvert);
    EXPECT_EQ(fixer.NextStep().text, "ト");
  }
}

// The word ends at the end of the reading or at what is not kana in it: no
// more is needed after it.
TEST(ZenzVerifyFixerTest, KatakanaWordEndsWithTheKanaOfTheReading) {
  struct Case {
    std::string key;
    std::string value;
    bool taken;
  };
  std::string longest;
  for (int i = 0; i < 6; ++i) longest += "とふは";
  const std::string too_long = longest + "とふは";
  for (const Case& c : std::vector<Case>{{"とふは", "塗布は", true},
                                         {"とふは、", "塗布は、", true},
                                         {"とふは」", "塗布は」", true},
                                         {"とふは3", "塗布は3", true},
                                         {longest, "塗布は", true},
                                         {too_long, "塗布は", false}}) {
    SCOPED_TRACE(c.key);
    ZenzVerifyFixer fixer(c.value, 1.0f);
    fixer.SupplyReadings(ReadingsOf({{c.key, c.value}}));
    fixer.OnVerified(Preferring(c.value, 0, "ト"));
    ASSERT_EQ(fixer.NextStep().kind, Kind::kVerify);
    const std::string shown = fixer.NextStep().text;
    EXPECT_TRUE(shown.starts_with("トフハ"));
    fixer.OnVerified(Agreeing(shown));
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    EXPECT_EQ(fixer.NextStep().text, c.taken ? shown : "ト");
    const auto constraint = fixer.SuggestionConstraint(false);
    EXPECT_EQ(constraint.proposes_katakana_word, c.taken);
    using Places = std::vector<std::pair<size_t, size_t>>;
    EXPECT_EQ(constraint.katakana_words,
              c.taken ? Places({{0, shown.size()}}) : Places());
  }
}

// At the end of the reading the word and the character can spell the same
// prefix (レザン都 → レザント). Without a clear gain for the word, the
// character is still judged as any other.
TEST(ZenzVerifyFixerTest, KatakanaWordOfOneMoreCharacterFallsBackToo) {
  ZenzVerifyFixer fixer("レザン都", 1.0f);
  fixer.SupplyReadings(ReadingsOf({{"れざんと", "レザン都"}}));
  fixer.OnVerified(Preferring("レザン都", 3, "ト"));
  ASSERT_EQ(fixer.NextStep().text, "レザント");
  fixer.OnVerified(Agreeing("レザント"));
  ASSERT_EQ(fixer.NextStep().text, "レザント");
  ASSERT_TRUE(fixer.SuggestionConstraint(false).proposes_katakana_word);
  fixer.OnConverted({"レザント", true, false});
  // Mozc's own total is about -5.3.
  fixer.OnVerified(Agreeing("レザント", -0.8f));
  ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
  EXPECT_EQ(fixer.NextStep().text, "レザント");
  EXPECT_FALSE(fixer.SuggestionConstraint(false).proposes_katakana_word);
  fixer.OnConverted({"レザント", true, false});
  fixer.OnVerified(Agreeing("レザント", -0.8f));
  EXPECT_EQ(fixer.stop(), Stop::kPassed);
  EXPECT_EQ(fixer.sentence(), "レザント");
  EXPECT_TRUE(fixer.katakana_words().empty());
}

// The place of a word is that of the reading of the sentence it is in, also
// when the fix before it changed the segments. A word that would take in a
// kept word is refused alone: the fix before it stands.
TEST(ZenzVerifyFixerTest, KatakanaWordAfterAFixUsesTheFixedReadings) {
  for (const bool kept : {false, true}) {
    SCOPED_TRACE(kept);
    ZenzVerifyFixer fixer("飴のレザン塗布は", 1.0f);
    fixer.SupplyReadings(
        ReadingsOf({{"あめのれざんとふは", "飴のレザン塗布は"}}));
    fixer.OnVerified(Preferring("飴のレザン塗布は", 0, "雨"));
    ASSERT_EQ(fixer.NextStep().text, "雨");
    ZenzVerifyFixer::ConversionResult result{"雨のレザン塗布は", true, false};
    result.readings =
        ReadingsOf({{"あめの", "雨の"}, {"れざんとふは", "レザン塗布は"}});
    fixer.OnConverted(result);
    auto better = Preferring("雨のレザン塗布は", 5, "ト");
    better.back().logprob += 1.0f;
    fixer.OnVerified(std::move(better));
    ASSERT_EQ(fixer.NextStep().text, "雨のレザントフハ");
    fixer.OnVerified(Preferring("雨のレザントフハ", 7, "は"));
    ASSERT_EQ(fixer.NextStep().text, "雨のレザントフは");
    using Places = std::vector<std::pair<size_t, size_t>>;
    EXPECT_EQ(fixer.SuggestionConstraint(false).katakana_words,
              (Places{{9, 24}}));
    if (kept) {
      fixer.OnConverted({"", false, true});
      ASSERT_EQ(fixer.NextStep().text, "雨のレザント");
      fixer.OnConverted({"", false, false});
      EXPECT_EQ(fixer.stop(), Stop::kNoPath);
      EXPECT_EQ(fixer.sentence(), "雨のレザン塗布は");
      EXPECT_EQ(fixer.prefix(), "雨");
      EXPECT_TRUE(fixer.katakana_words().empty());
    } else {
      fixer.OnConverted({"雨のレザントフは", true, false});
      fixer.OnVerified(Agreeing("雨のレザントフは"));
      EXPECT_EQ(fixer.sentence(), "雨のレザントフは");
      EXPECT_EQ(fixer.katakana_words(), (Places{{9, 24}}));
    }
  }
}

// Where Mozc read a mistake as another word, its places are not known.
TEST(ZenzVerifyFixerTest, KatakanaWordStopsBeforeAFixedMistake) {
  ZenzVerifyFixer fixer("塗布はふんいき", 1.0f);
  fixer.SupplyReadings({{"とふは", "塗布は", 9}, {"ふいんき", "ふんいき", 15}});
  fixer.OnVerified(Preferring("塗布はふんいき", 0, "ト"));
  ASSERT_EQ(fixer.NextStep().text, "トフハ");
  fixer.OnVerified(Agreeing("トフハ"));
  EXPECT_EQ(fixer.NextStep().text, "ト");
  EXPECT_FALSE(fixer.SuggestionConstraint(false).proposes_katakana_word);
}

ZenzVerifyFixer AdaptiveTriple() {
  ZenzVerifyFixer fixer("甲乙丙", 10);
  fixer.SupplyFocus({{"甲", "壱"}, {"乙", "弐"}, {"丙", "参"}});
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("甲", -5, {{"壱", -1}}), Token("乙", -5, {{"弐", -1}}),
      Token("丙", -5, {{"参", -1}}), End(0)});
  fixer.StartFocus(fixer.sentence());
  return fixer;
}

TEST(ZenzVerifyFixerTest, FocusStrongCombinedChoiceCanFinishAfterOne) {
  auto fixer = AdaptiveTriple();
  EXPECT_FALSE(fixer.FocusDecided());
  ASSERT_EQ(fixer.FocusTarget(), "壱弐参");
  fixer.ScoreFocus(Agreeing("壱弐参", -1));
  EXPECT_TRUE(fixer.FocusDecided());
  fixer.FinishFocus();
  EXPECT_FALSE(fixer.focusing());
  EXPECT_EQ(fixer.FocusScored(), 1);
  EXPECT_EQ(fixer.FocusWinner(), "壱弐参");
  EXPECT_EQ(fixer.sentence(), "甲乙丙");
}

TEST(ZenzVerifyFixerTest, FocusOnlyAppliesCompletedWinner) {
  auto fixer = AdaptiveTriple();
  fixer.ScoreFocus(Agreeing(fixer.FocusTarget(), -1));
  ASSERT_TRUE(fixer.focusing());
  fixer.UseFocusWinner();
  EXPECT_EQ(fixer.sentence(), "甲乙丙");
  EXPECT_TRUE(fixer.prefix().empty());
  fixer.FinishFocus();
  fixer.UseFocusWinner();
  EXPECT_EQ(fixer.sentence(), "壱弐参");
  EXPECT_EQ(fixer.prefix(), "壱弐参");

  auto aborted = AdaptiveTriple();
  aborted.ScoreFocus(Agreeing(aborted.FocusTarget(), -1));
  aborted.AbortFocus();
  aborted.UseFocusWinner();
  EXPECT_EQ(aborted.sentence(), "甲乙丙");
  EXPECT_TRUE(aborted.prefix().empty());
  EXPECT_TRUE(aborted.FocusChanges().empty());
}

TEST(ZenzVerifyFixerTest, FocusCloseRaceAllowsLaterWinner) {
  auto fixer = AdaptiveTriple();
  fixer.ScoreFocus(Agreeing(fixer.FocusTarget(), -3));
  ASSERT_FALSE(fixer.FocusDecided());
  ASSERT_TRUE(fixer.focusing());
  const std::string second = fixer.FocusTarget();
  fixer.ScoreFocus(Agreeing(second, -2.9f));
  EXPECT_EQ(fixer.FocusWinner(), second);
  EXPECT_FALSE(fixer.FocusDecided());
  const std::string third = fixer.FocusTarget();
  fixer.ScoreFocus(Agreeing(third, -1));
  EXPECT_TRUE(fixer.FocusDecided());
  EXPECT_EQ(fixer.FocusWinner(), third);
  fixer.AbortFocus();
  EXPECT_TRUE(fixer.FocusWinner().empty());
  EXPECT_EQ(fixer.sentence(), "甲乙丙");
}

TEST(ZenzVerifyFixerTest, FocusBudgetStopCannotUseUnscoredText) {
  auto fixer = AdaptiveTriple();
  fixer.FinishFocus();
  EXPECT_FALSE(fixer.focusing());
  EXPECT_TRUE(fixer.FocusWinner().empty());
  EXPECT_EQ(fixer.FocusScored(), 0);
  fixer.StartFocus(fixer.sentence());
  EXPECT_FALSE(fixer.focusing());
  auto partial = AdaptiveTriple();
  partial.ScoreFocus(Agreeing(partial.FocusTarget(), -3));
  EXPECT_FALSE(partial.FocusDecided());
  partial.FinishFocus();
  EXPECT_FALSE(partial.focusing());
  EXPECT_EQ(partial.FocusWinner(), "壱弐参");
  EXPECT_EQ(partial.sentence(), "甲乙丙");
}

TEST(ZenzVerifyFixerTest, FocusRequiresExactScoreAndStrictGain) {
  ZenzVerifyFixer fixer("甲乙丙", 10);
  fixer.SupplyFocus({{"甲", "壱"}, {"乙"}, {"丙"}});
  auto tokens = Agreeing("甲乙丙", 0);
  tokens[0] = Token("甲", -3, {{"壱", -2}});
  fixer.OnVerified(tokens);
  fixer.StartFocus(fixer.sentence());
  ASSERT_EQ(fixer.FocusTarget(), "壱乙丙");
  fixer.ScoreFocus(Agreeing("壱乙丙", 0));
  EXPECT_TRUE(fixer.FocusWinner().empty());
  EXPECT_EQ(fixer.sentence(), "甲乙丙");
  EXPECT_TRUE(fixer.prefix().empty());
  fixer.StartFocus(fixer.sentence());
  EXPECT_FALSE(fixer.focusing());
}

TEST(ZenzVerifyFixerTest, FocusRejectsMissingEndMarker) {
  ZenzVerifyFixer fixer("甲乙丙", 10);
  fixer.SupplyFocus({{"甲", "壱"}, {"乙"}, {"丙"}});
  auto tokens = Agreeing("甲乙丙");
  tokens[0] = Token("甲", -6, {{"壱", -1}});
  fixer.OnVerified(tokens);
  fixer.StartFocus(fixer.sentence());
  ASSERT_TRUE(fixer.focusing());
  auto answer = Agreeing("壱乙丙");
  answer.back().bytes = "余";
  fixer.ScoreFocus(answer);
  EXPECT_FALSE(fixer.focusing());
  EXPECT_TRUE(fixer.FocusWinner().empty());
  EXPECT_EQ(fixer.sentence(), "甲乙丙");
}

TEST(ZenzVerifyFixerTest, FocusKeepsProtectedAndShortInputs) {
  for (bool short_key : {false, true}) {
    ZenzVerifyFixer fixer("甲乙丙", 10, {{0, 1}});
    if (short_key) {
      fixer.SupplyFocus({{"甲", "壱"}, {"乙丙", "弐丙"}});
    } else {
      fixer.SupplyFocus({{"甲", "壱"}, {"乙", "弐"}, {"丙"}});
    }
    auto tokens = Agreeing("甲乙丙");
    tokens[0] = Token("甲", -5, {{"壱", -1}});
    tokens[1] = Token("乙", -5, {{"弐", -1}});
    fixer.OnVerified(tokens);
    fixer.StartFocus(fixer.sentence());
    if (short_key) {
      EXPECT_FALSE(fixer.focusing());
    } else {
      EXPECT_EQ(fixer.FocusTarget(), "甲弐丙");
      fixer.ScoreFocus(Agreeing("壱弐丙"));
      EXPECT_FALSE(fixer.focusing());
      EXPECT_TRUE(fixer.FocusWinner().empty());
    }
  }
}

TEST(ZenzVerifyFixerTest, FocusLimitsWorkAndRollsBackPartialWinner) {
  for (bool abort : {true, false}) {
    ZenzVerifyFixer fixer("甲乙丙", 10);
    fixer.SupplyFocus({{"甲", "壱"}, {"乙", "弐"}, {"丙", "参"}});
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("甲", -5, {{"壱", -1}}), Token("乙", -5, {{"弐", -1}}),
        Token("丙", -5, {{"参", -1}}), End()});
    fixer.StartFocus(fixer.sentence());
    int count = 0;
    while (fixer.focusing()) {
      ASSERT_LT(count, 4);
      const auto target = fixer.FocusTarget();
      fixer.ScoreFocus(Agreeing(target, target == "壱弐参" ? 0 : -1));
      ++count;
      if (abort) fixer.AbortFocus();
    }
    EXPECT_EQ(fixer.sentence(), "甲乙丙");
    EXPECT_EQ(fixer.FocusWinner(), abort ? "" : "壱弐参");
    EXPECT_EQ(count, abort ? 1 : 4);
  }
}

TEST(ZenzVerifyFixerTest, StopsAtTheSameConstraintAgain) {
  // Zenz goes back and forth between い and あ at the start. (Each sentence's
  // total is higher than the one before.)
  ZenzVerifyFixer fixer("う", 1.0f);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("う", -3.0f, {{"い", -0.1f}, {"う", -3.0f}}), End()});
  fixer.OnConverted({"い", true, false});
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("い", -3.0f, {{"あ", -0.1f}, {"い", -3.0f}}), End(1.0f)});
  fixer.OnConverted({"あ", true, false});
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("あ", -3.0f, {{"い", -0.1f}, {"あ", -3.0f}}), End(2.0f)});
  EXPECT_EQ(fixer.stop(), Stop::kSameConstraint);
  EXPECT_EQ(fixer.sentence(), "あ");
  EXPECT_EQ(fixer.fixes(), 2);
}

TEST(ZenzVerifyFixerTest, StopsAfterThreeFixes) {
  ZenzVerifyFixer fixer("a", 1.0f);
  const std::vector<std::string> sentences = {"a", "b", "c", "d"};
  for (size_t i = 0; i + 1 < sentences.size(); ++i) {
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token(sentences[i], -3.0f - i,
              {{sentences[i + 1], -0.1f}, {sentences[i], -3.0f - i}}),
        Token("", 10.0f * i, {{"", 0.0f}})});
    fixer.OnConverted({sentences[i + 1], true, false});
  }
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("d", -3.0f, {{"e", -0.1f}, {"d", -3.0f}}),
      Token("", 100.0f, {{"", 0.0f}})});
  EXPECT_EQ(fixer.stop(), Stop::kMaxFixes);
  EXPECT_EQ(fixer.sentence(), "d");
  EXPECT_EQ(fixer.fixes(), 3);
}

TEST(ZenzVerifyFixerTest, KeepsMozcsSentenceWhenTheCheckFails) {
  ZenzVerifyFixer fixer("雨", 1.0f);
  fixer.OnVerified(std::nullopt);
  EXPECT_EQ(fixer.stop(), Stop::kFailed);
  EXPECT_EQ(fixer.sentence(), "雨");
}


// Zenz writes `next` after "2...". (Only the last entry is read.)
std::vector<ZenzTokenInfo> WritesNext(const std::string& next) {
  return {Token("2", -0.1f, {{"2", -0.1f}}), Token("", -0.1f, {{next, -0.1f}})};
}

TEST(ZenzVerifyFixerTest, ReadsAtMostTwelveMoreDigits) {
  ZenzVerifyFixer fixer("二", 1.0f);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("二", -6.0f, {{"2", -0.1f}, {"二", -6.0f}}), End()});
  std::string text = "2";
  for (int i = 0; i < ZenzVerifyFixer::kMaxNumberDigits; ++i) {
    ZenzVerifyFixer::Step step = fixer.NextStep();
    ASSERT_EQ(step.kind, Kind::kVerify) << i;
    EXPECT_EQ(step.text, text);
    fixer.OnVerified(WritesNext("0"));
    text += "0";
  }
  // Zenz would write still more digits; the number is cut there.
  ZenzVerifyFixer::Step step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kVerify);
  EXPECT_EQ(step.text, text);
  fixer.OnVerified(WritesNext("0"));
  step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kConvert);
  EXPECT_EQ(step.text, "2" + std::string(ZenzVerifyFixer::kMaxNumberDigits, '0'));
  EXPECT_FALSE(fixer.done());
}

TEST(ZenzVerifyFixerTest, ReadingDigitsThatFailsConvertsWithWhatWasRead) {
  ZenzVerifyFixer fixer("二", 1.0f);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("二", -6.0f, {{"2", -0.1f}, {"二", -6.0f}}), End()});
  fixer.OnVerified(WritesNext("0"));
  fixer.OnVerified(std::nullopt);
  ZenzVerifyFixer::Step step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kConvert);
  EXPECT_EQ(step.text, "20");
}

// The check after a fix failing leaves Mozc's sentence: Zenz has not checked
// the fixed one (see Stop::kFailed).
TEST(ZenzVerifyFixerTest, KeepsMozcsSentenceWhenTheCheckAfterAFixFails) {
  ZenzVerifyFixer fixer("今日は飴", 1.0f);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("今日", -0.1f, {{"今日", -0.1f}}),
      Token("は", -0.1f, {{"は", -0.1f}}),
      Token("飴", -2.5f, {{"雨", -0.1f}, {"飴", -2.5f}}),
      End(),
  });
  fixer.OnConverted({"今日は雨", true, false});
  ASSERT_EQ(fixer.NextStep().kind, Kind::kVerify);
  fixer.OnVerified(std::nullopt);
  EXPECT_EQ(fixer.stop(), Stop::kFailed);
  EXPECT_EQ(fixer.sentence(), "今日は飴");
  EXPECT_EQ(fixer.prefix(), "");
  EXPECT_EQ(fixer.fixes(), 1);
  EXPECT_EQ(fixer.verifies(), 1);
}

// The check of 今日は天気 that disagrees at 天 (character 3).
std::vector<ZenzTokenInfo> DisagreesAtTen() {
  return {
      Token("今日", -0.1f, {{"今日", -0.1f}}),
      Token("は", -0.1f, {{"は", -0.1f}}),
      Token("天", -3.0f, {{"電", -0.1f}, {"天", -3.0f}}),
      Token("気", -0.1f, {{"気", -0.1f}}),
      End(1.0f),
  };
}

TEST(ZenzVerifyFixerTest, TheConversionsProtectedRangesGuardTheNextCheck) {
  ZenzVerifyFixer fixer("今日は飴", 1.0f);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("今日", -0.1f, {{"今日", -0.1f}}),
      Token("は", -0.1f, {{"は", -0.1f}}),
      Token("飴", -2.5f, {{"天", -0.1f}, {"飴", -2.5f}}),
      End(),
  });
  // 天気 is the user's word in the fixed sentence.
  ZenzVerifyFixer::ConversionResult converted{"今日は天気", true, false};
  converted.protected_ranges = {{3, 5}};
  fixer.OnConverted(converted);
  fixer.OnVerified(DisagreesAtTen());
  EXPECT_EQ(fixer.stop(), Stop::kPassed);
  EXPECT_EQ(fixer.sentence(), "今日は天気");
}

TEST(ZenzVerifyFixerTest, TheConversionsRangesReplaceTheEarlierOnes) {
  // Mozc's 京都は天気 protects 天気 (3..5); the fixed sentence protects
  // nothing.
  ZenzVerifyFixer fixer("京都は天気", 1.0f, {{3, 5}});
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("京", -2.5f, {{"今", -0.1f}, {"京", -2.5f}}),
      Token("都", -0.1f, {{"都", -0.1f}}),
      Token("は", -0.1f, {{"は", -0.1f}}),
      Token("天", -0.1f, {{"天", -0.1f}}),
      Token("気", -0.1f, {{"気", -0.1f}}),
      End(),
  });
  ZenzVerifyFixer::Step step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kConvert);
  EXPECT_EQ(step.text, "今");
  fixer.OnConverted({"今日は天気", true, false});
  // 天 is again character 3, but no longer protected.
  fixer.OnVerified(DisagreesAtTen());
  step = fixer.NextStep();
  ASSERT_EQ(step.kind, Kind::kConvert);
  EXPECT_EQ(step.text, "今日は電");
}

}  // namespace
}  // namespace mozc::session
