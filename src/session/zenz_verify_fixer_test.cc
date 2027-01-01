// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/zenz_verify_fixer.h"

#include <cmath>
#include <limits>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "testing/gunit.h"
#include "zenz/zenz_token_info.h"

namespace mozc::session {
namespace {

using FocusContext = ZenzVerifyFixer::FocusContext;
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

TEST(ZenzVerifyFixerTest, ScoredHomophoneWaitsForOrdinarySuggestions) {
  for (bool found : {false, true}) {
    ZenzVerifyFixer fixer("機械", 1);
    fixer.OnVerified(
        std::vector{Token("機械", -4, {{"奇怪", -1}, {"機械", -4}}), End()});
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    EXPECT_FALSE(fixer.OfferScoredHomophone({"機械", "機会"}, 1));
    fixer.OnConverted({.value = "奇怪", .applied = found});
    if (found) {
      fixer.OnVerified(Agreeing("奇怪"));
      EXPECT_FALSE(fixer.OfferScoredHomophone({"機械", "機会"}, 1));
      EXPECT_EQ(fixer.sentence(), "奇怪");
    } else {
      ASSERT_EQ(fixer.stop(), Stop::kNoPath);
      EXPECT_TRUE(fixer.OfferScoredHomophone({"機械", "機会"}, 1));
      EXPECT_EQ(fixer.NextStep().kind, Kind::kDone);
      EXPECT_EQ(fixer.verifies(), 1);
      EXPECT_EQ(fixer.sentence(), "機械");
      EXPECT_EQ(fixer.FocusWinner(), "機会");
    }
  }
}

TEST(ZenzVerifyFixerTest, HomophoneComparesAgainstSurvivingCheckedWord) {
  enum Case { kHigher, kRollback, kIncomplete, kTruncated, kFailed };
  for (Case mode : {kHigher, kRollback, kIncomplete, kTruncated, kFailed}) {
    SCOPED_TRACE(mode);
    ZenzVerifyFixer fixer("機械", 1);
    fixer.OnVerified(
        std::vector{Token("機械", -4, {{"奇怪", -1}, {"機械", -4}}), End()});
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    fixer.OnConverted({.value = "奇怪", .applied = true});
    if (mode == kTruncated)
      fixer.RecordPromptCoverage(
          "verify context_steps_dropped=0 conditions_dropped=1");
    if (mode == kFailed)
      fixer.OnVerified(std::nullopt);
    else if (mode == kIncomplete)
      fixer.OnVerified(Agreeing("別語", -10));
    else
      fixer.OnVerified(Agreeing("奇怪", mode == kRollback ? -10 : -0.1f));
    const std::vector<std::string> words = {"機械", "奇怪", "機会"};
    if (mode == kIncomplete || mode == kTruncated || mode == kFailed) {
      EXPECT_FALSE(fixer.OfferScoredHomophone(words, 2, 3));
      continue;
    }
    const bool rollback = mode == kRollback;
    ASSERT_EQ(fixer.stop(), rollback ? Stop::kScoreWorse : Stop::kPassed);
    EXPECT_FALSE(fixer.OfferScoredHomophone(words, 2, rollback ? 2 : 1));
    ASSERT_TRUE(fixer.OfferScoredHomophone(words, 2, rollback ? 1 : 2));
    // Until the dictionary and rejection checks pass, preserve both
    // the ordinary result and its replay prefix.
    EXPECT_EQ(fixer.sentence(), rollback ? "機械" : "奇怪");
    EXPECT_EQ(fixer.prefix(), rollback ? "" : "奇");
    fixer.UseFocusWinner();
    EXPECT_EQ(fixer.sentence(), "機会");
    EXPECT_EQ(fixer.prefix(), "機会");
  }
}

TEST(ZenzVerifyFixerTest, ScoredHomophoneNeedsCompleteOriginalScore) {
  ZenzVerifyFixer truncated("機械", 1);
  truncated.RecordPromptCoverage(
      "verify context_steps_dropped=1 conditions_dropped=0");
  truncated.OnVerified(Agreeing("機械"));
  EXPECT_FALSE(truncated.OfferScoredHomophone({"機械", "機会"}, 1));
  ZenzVerifyFixer wrong("機械", 1);
  wrong.OnVerified(Agreeing("機会"));
  EXPECT_FALSE(wrong.OfferScoredHomophone({"機械", "機会"}, 1));
  ZenzVerifyFixer incomplete("機械", 1);
  incomplete.OnVerified(std::vector{Token("機械", -1, {}), End()});
  EXPECT_FALSE(incomplete.OfferScoredHomophone({"機械", "機会"}, 1));
}

TEST(ZenzVerifyFixerTest, CompoundRestartsOnStrongPartialDisagreement) {
  for (int lead : {2, 3}) {
    ZenzVerifyFixer fixer("機械", 1);
    fixer.OfferCompound("機会");
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    EXPECT_EQ(fixer.NextStep().text, "機会");
    EXPECT_TRUE(fixer.IsContextualProposal());
    EXPECT_EQ(fixer.sentence(), "機械");
    fixer.OnConverted({.value = "機会", .applied = true});
    ASSERT_EQ(fixer.NextStep().kind, Kind::kVerify);
    EXPECT_EQ(fixer.NextStep().text, "機会");
    fixer.RecordPromptCoverage(
        "verify context_steps_dropped=0 conditions_dropped=0");
    fixer.OnVerified(
        std::vector{Token("機", 0, {{"機", 0}}),
                    Token("会", -3, {{"械", lead - 3.0f}, {"会", -3}}), End()},
        .5f);
    if (lead == 2) {
      EXPECT_EQ(fixer.stop(), Stop::kPassed);
      EXPECT_EQ(fixer.prefix(), "機会");
      EXPECT_EQ(fixer.fixes(), 1);
      EXPECT_EQ(fixer.verifies(), 1);
    } else {
      EXPECT_EQ(fixer.NextStep().kind, Kind::kVerify);
      EXPECT_EQ(fixer.NextStep().text, "機械");
      EXPECT_TRUE(fixer.prefix().empty());
      EXPECT_EQ(fixer.fixes(), 0);
      EXPECT_EQ(fixer.verifies(), 0);
    }
  }
}

TEST(ZenzVerifyFixerTest, CompoundDoesNotSuppressAThirdSpelling) {
  for (const bool tied : {false, true}) {
    SCOPED_TRACE(tied);
    ZenzVerifyFixer fixer("機械", 1);
    fixer.OfferCompound("機会");
    fixer.OnConverted({.value = "機会", .applied = true});
    const auto first = tied ? Token("機会", -9, {{"機械", -2}, {"奇怪", -2}})
                            : Token("機会", -9, {{"奇怪", -2}, {"機械", -4}});
    fixer.OnVerified(std::vector{first, End()}, .5f);
    ASSERT_EQ(fixer.NextStep().kind, Kind::kVerify);
    EXPECT_EQ(fixer.NextStep().text, "機械");
    EXPECT_EQ(fixer.verifies(), 0);
    // The ordinary check can still propose and verify a third spelling.
    fixer.OnVerified(
        std::vector{Token("機械", -4, {{"奇怪", -2}, {"機械", -4}}), End()},
        .5f);
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    EXPECT_EQ(fixer.NextStep().text, "奇");
    fixer.OnConverted({.value = "奇怪", .applied = true});
    ASSERT_EQ(fixer.NextStep().kind, Kind::kVerify);
    fixer.OnVerified(Agreeing("奇怪"));
    EXPECT_EQ(fixer.stop(), Stop::kPassed);
    EXPECT_EQ(fixer.sentence(), "奇怪");
  }
}

TEST(ZenzVerifyFixerTest, CompoundUsesActualScoreOffTheList) {
  const std::vector tokens{Token("機会", -9, {{"機械", -2}, {"奇怪", -4}}),
                           End()};
  // The ordinary check still measures a lead of two and passes.
  EXPECT_FALSE(FindZenzVerifyDisagreement(tokens, "機会", 3));
  ZenzVerifyFixer fixer("機械", 1);
  fixer.OfferCompound("機会");
  fixer.OnConverted({.value = "機会", .applied = true});
  fixer.OnVerified(tokens, .5f);
  // The proposal trails by seven. No second request for the original.
  EXPECT_EQ(fixer.NextStep().kind, Kind::kDone);
  EXPECT_EQ(fixer.stop(), Stop::kCompoundRejected);
  EXPECT_EQ(fixer.verifies(), 1);
  EXPECT_EQ(fixer.fixes(), 0);
  EXPECT_EQ(fixer.sentence(), "機械");

  // A shorter token continuing the proposed spelling takes precedence.
  ZenzVerifyFixer split("機械", 1);
  split.OfferCompound("機会");
  split.OnConverted({.value = "機会", .applied = true});
  split.OnVerified(
      std::vector{Token("機会", -9, {{"機械", -2}, {"機", -4}}), End()}, .5f);
  EXPECT_EQ(split.stop(), Stop::kPassed);
  EXPECT_EQ(split.sentence(), "機会");
}

TEST(ZenzVerifyFixerTest, CompoundRejectsNonfiniteTokenScores) {
  using Limits = std::numeric_limits<float>;
  for (float score :
       {Limits::quiet_NaN(), Limits::infinity(), -Limits::infinity()}) {
    ZenzVerifyFixer fixer("機械", 1);
    fixer.OfferCompound("機会");
    fixer.OnConverted({.value = "機会", .applied = true});
    fixer.OnVerified(
        std::vector{Token("機会", score, {{"機械", -2}, {"奇怪", -4}}), End()},
        .5f);
    EXPECT_EQ(fixer.stop(), Stop::kFailed);
    EXPECT_EQ(fixer.fixes(), 0);
    EXPECT_EQ(fixer.sentence(), "機械");
  }
}

TEST(ZenzVerifyFixerTest, CompoundNeedsExactPathAndIntactAnswer) {
  enum Mode { kTruncated, kNoChoices, kOnlyEnd };
  for (Mode mode : {kTruncated, kNoChoices, kOnlyEnd}) {
    SCOPED_TRACE(mode);
    ZenzVerifyFixer fixer("機械", 1);
    fixer.OfferCompound("機会");
    fixer.OnConverted({.value = "機会", .applied = true});
    if (mode == kNoChoices) {
      fixer.OnVerified(std::vector{Token("機会", 0, {}), End()}, .5f);
    } else if (mode == kOnlyEnd) {
      fixer.OnVerified(std::vector{Token("機会", 0, {{"", 0}}), End()}, .5f);
    } else {
      fixer.RecordPromptCoverage(
          "verify context_steps_dropped=1 conditions_dropped=0");
      fixer.OnVerified(Agreeing("機会"), .5f);
    }
    EXPECT_EQ(fixer.stop(), Stop::kFailed);
    EXPECT_EQ(fixer.NextStep().kind, Kind::kDone);
    EXPECT_EQ(fixer.verifies(), 0);
    EXPECT_EQ(fixer.sentence(), "機械");
    EXPECT_EQ(fixer.fixes(), 0);
  }
  // A dictionary miss consumes no model request. Check the original as usual.
  ZenzVerifyFixer fixer("機械", 1);
  fixer.OfferCompound("機会");
  fixer.OnConverted({.value = "機会費", .applied = true});
  EXPECT_EQ(fixer.verifies(), 0);
  EXPECT_EQ(fixer.NextStep().kind, Kind::kVerify);
  EXPECT_EQ(fixer.NextStep().text, "機械");
  fixer.OnVerified(Agreeing("機械"), .5f);
  EXPECT_EQ(fixer.stop(), Stop::kPassed);
  EXPECT_EQ(fixer.verifies(), 1);
}

TEST(ZenzVerifyFixerTest, ContextMarginNeverDisplacesAnOrdinaryEdit) {
  ZenzVerifyFixer fixer("機械", 1);
  fixer.RecordPromptCoverage(
      "verify context_steps_dropped=0 conditions_dropped=0");
  fixer.OnVerified(
      std::vector{Token("機", -1, {{"奇", -.5}, {"機", -1}}),
                  Token("械", -2, {{"会", -1}, {"界", -1.5}, {"械", -2}}),
                  End()},
      0.5f);
  ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
  ASSERT_EQ(fixer.NextStep().text, "機会");
  EXPECT_FALSE(fixer.IsContextualProposal());
  // Even when the ordinary candidate fails, do not append a weaker one.
  fixer.OnConverted({"機械", false, false});
  EXPECT_EQ(fixer.stop(), Stop::kNoPath);
  EXPECT_EQ(fixer.sentence(), "機械");
}

TEST(ZenzVerifyFixerTest, ContextMarginOnlyProposesTheFirstRevision) {
  for (const bool truncated : {false, true}) {
    ZenzVerifyFixer fixer("機械", 1);
    fixer.RecordPromptCoverage(
        truncated ? "verify context_steps_dropped=1 conditions_dropped=0"
                  : "verify context_steps_dropped=0 conditions_dropped=0");
    fixer.OnVerified(std::vector{Token("機", -2, {{"奇", -1.5}, {"機", -2}}),
                                 Token("械", -2, {}), End()},
                     0.5f);
    if (truncated) {
      EXPECT_EQ(fixer.stop(), Stop::kPassed);
      EXPECT_EQ(fixer.sentence(), "機械");
      continue;
    }
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    ASSERT_EQ(fixer.NextStep().text, "奇");
    EXPECT_TRUE(fixer.IsContextualProposal());
    fixer.OnConverted({.value = "奇怪", .applied = true});
    ASSERT_EQ(fixer.NextStep().kind, Kind::kVerify);
    fixer.OnVerified(
        std::vector{Token("奇", -1, {}),
                    Token("怪", -1, {{"会", -.5}, {"怪", -1}}), End()},
        0.5f);
    EXPECT_EQ(fixer.stop(), Stop::kPassed);
    EXPECT_EQ(fixer.sentence(), "奇怪");
  }
}

TEST(ZenzVerifyFixerTest, VerifyAlternativeUsesOnlyTheNewlySplitWord) {
  using Groups = ZenzVerifyFixer::Groups;
  for (const bool protected_word : {false, true}) {
    ZenzVerifyFixer fixer("町出会えた", 1);
    fixer.SupplyFocus({}, 0, {{"町"}, {"出会えた"}});
    fixer.OnVerified(std::vector{Token("町", 0, {}),
                                 Token("出", -8, {{"で", 0}, {"出", -8}}),
                                 Token("会えた", 0, {}), End()});
    ASSERT_EQ(fixer.NextStep().text, "町で");
    ZenzProtectedRanges ranges;
    if (protected_word) ranges.emplace_back(2, 3);
    fixer.OnConverted(
        {.value = "町で会えた", .applied = true, .protected_ranges = ranges});
    for (const auto& invalid :
         {Groups{{"町で"}, {"会えた", "和えたよ"}},
          Groups{{"町で"}, {"会えた", "あえた"}},
          Groups{{"町で"}, {"会えた", "", "和えた"}},
          Groups{{"町で"}, {"会えた", "和えた"}, {"よ"}}}) {
      fixer.SupplyFocus({}, 1, invalid);
      EXPECT_TRUE(fixer.VerifyAlternative(false).empty());
    }
    fixer.SupplyFocus({}, 1, {{"町で"}, {"会えた", "和えた"}});
    EXPECT_EQ(fixer.VerifyAlternative(false),
              protected_word ? "" : "町で和えた");
    EXPECT_EQ(fixer.NextStep().text, "町で会えた");
    // A losing intermediate sentence must still revert unconditionally.
    fixer.OnVerified(Agreeing("町で会えた", -10));
    EXPECT_EQ(fixer.stop(), Stop::kScoreWorse);
    EXPECT_EQ(fixer.sentence(), "町出会えた");
  }
}

TEST(ZenzVerifyFixerTest, VerifyAlternativeRequiresAnExactPreviousSibling) {
  enum Case { kValid, kSplitToken, kProtected, kOtherWord, kDifferentPath };
  for (const auto mode :
       {kValid, kSplitToken, kProtected, kOtherWord, kDifferentPath}) {
    SCOPED_TRACE(mode);
    ZenzProtectedRanges ranges{{0, 1}};
    if (mode == kProtected) ranges.emplace_back(2, 3);
    ZenzVerifyFixer fixer("が思考され", 1, ranges);
    fixer.SupplyFocus({}, 0, {{"が"}, {"思考され", "施工され", "施行され"}});
    const std::string word = "思";
    const size_t n = mode == kSplitToken ? 1 : word.size();
    fixer.OnVerified(std::vector{
        Token("が", 0, {}),
        Token(word.substr(0, n), -8, {{"施", 0}, {word.substr(0, n), -8}}),
        Token(word.substr(n) + "考され", 0, {}), End()});
    ASSERT_EQ(fixer.NextStep().text, "が施");
    const std::string revised = mode == kOtherWord ? "施行され" : "施工され";
    fixer.OnConverted({.value = "が" + revised, .applied = true});
    fixer.SupplyFocus({}, 1, {{"が"}, {revised, "しこうされ"}});
    EXPECT_EQ(fixer.VerifyAlternative(mode != kDifferentPath),
              mode == kValid ? "が施行され" : "");
    if (mode != kValid) continue;
    fixer.OnVerified(std::vector{Token("が施", 0, {}),
                                 Token("工", -4, {{"行", 0}, {"工", -4}}),
                                 Token("され", 0, {}), End()});
    EXPECT_EQ(fixer.NextStep().kind, Kind::kConvert);
    EXPECT_EQ(fixer.NextStep().text, "が施行");
    fixer.OnConverted({.kept_word = true});
    EXPECT_EQ(fixer.sentence(), "が施工され");
    EXPECT_EQ(fixer.stop(), Stop::kKeptWord);
  }
}

TEST(ZenzVerifyFixerTest, NextWordLookupRequiresTwoMatchingDictionaryPaths) {
  enum Case {
    kValid,
    kWeak,
    kChangedReading,
    kDifferentRank,
    kOtherChange,
    kProtectedBefore,
    kProtectedAfter,
    kProtectedFirst,
    kSplit,
    kInside
  };
  for (const auto mode :
       {kValid, kWeak, kChangedReading, kDifferentRank, kOtherChange,
        kProtectedBefore, kProtectedAfter, kProtectedFirst, kSplit, kInside}) {
    SCOPED_TRACE(mode);
    ZenzProtectedRanges before{{0, 1}}, after{{0, 1}};
    if (mode == kProtectedBefore) before.emplace_back(6, 7);
    if (mode == kProtectedAfter) after.emplace_back(6, 7);
    if (mode == kProtectedFirst) after.emplace_back(2, 3);
    ZenzVerifyFixer fixer("Ａ市場の新校を", 1, before);
    ZenzVerifyFixer::Groups groups{{"Ａ"}, {"市場の"}, {"新校を", "振興を"}};
    fixer.SupplyFocus({}, 0, groups);
    auto tokens = Agreeing("A市場の新校を");
    tokens[1] = Token("市", -6, {{"史", 0}, {"市", -6}});
    const float cost = mode == kWeak ? -2 : -6;
    tokens[4] = Token("新", cost, {{"振", 0}, {"新", cost}});
    if (mode == kSplit) {
      const std::string word = "新";
      tokens[4].bytes = word.substr(0, 1);
      tokens[5].bytes = word.substr(1) + "校";
    }
    if (mode == kInside) {
      tokens[4] = Token("新", 0, {});
      tokens[5] = Token("校", -6, {{"興", 0}, {"校", -6}});
    }
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.NextStep().text, "Ａ史");
    const std::string revised =
        mode == kOtherChange ? "Ａ史上の新興を" : "Ａ史上の新校を";
    fixer.OnConverted(
        {.value = revised, .applied = true, .protected_ranges = after});
    groups[1][0] = "史上の";
    if (mode == kOtherChange) groups[2][0] = "新興を";
    if (mode == kDifferentRank) groups[2][1] = "進行を";
    fixer.SupplyFocus({}, 1, groups);
    ASSERT_EQ(fixer.NextStep().kind, Kind::kVerify);
    const auto lookup = fixer.NextWordLookup(mode != kChangedReading);
    ASSERT_EQ(lookup.has_value(), mode == kValid);
    if (lookup) {
      EXPECT_EQ(lookup->prefix, "Ａ史上の振");
      EXPECT_EQ(lookup->value, "Ａ史上の振興を");
    }
    EXPECT_TRUE(fixer.VerifyAlternative(true).empty());
    const std::string target =
        mode == kOtherChange ? "A史上の新興を" : "A史上の新校を";
    EXPECT_EQ(fixer.NextStep().text, target);
    // A hypothetical follow-up cannot override an agreeing new check.
    fixer.OnVerified(Agreeing(target));
    EXPECT_EQ(fixer.sentence(), revised);
    EXPECT_FALSE(fixer.NextWordLookup(true));
  }
}

TEST(ZenzVerifyFixerTest, FocusDistantPairNeedsBothEditsAndFullLead) {
  for (int mode = 0; mode < 8; ++mode) {
    ZenzProtectedRanges ranges;
    if (mode == 1) ranges.emplace_back(6, 7);
    ZenzVerifyFixer fixer("機にある日の飴に", 1.0f, ranges, mode != 2);
    ZenzVerifyFixer::Groups groups{
        {"機に", "期に"}, {"ある"}, {"日"}, {"の"}, {"飴に", "雨に"}};
    if (mode == 3) groups[4][1] = "雨にて";
    fixer.SupplyFocus({}, 0, groups);
    auto tokens = Agreeing("機にある日の飴に");
    tokens[0] = Token("機", -6, {{"期", -.1f}, {"機", -6}});
    tokens[6] = Token("飴", mode == 4 ? -2 : -6, {{"雨", -.1f}});
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    if (mode >= 1 && mode <= 4) {
      EXPECT_FALSE(fixer.PreferDistantPair());
      EXPECT_EQ(fixer.NextStep().kind, Kind::kConvert);
      continue;
    }
    ASSERT_TRUE(fixer.PreferDistantPair());
    ASSERT_NE(fixer.DistantPair(), nullptr);
    ASSERT_EQ(fixer.FocusTarget(), "期にある日の雨に");
    auto answer = Agreeing(fixer.FocusTarget());
    if (mode == 5) answer[6].top.front().bytes = "飴";
    if (mode == 6) answer[1].logprob = -5;
    if (mode == 7) answer.clear();
    fixer.ScoreFocus(answer);
    EXPECT_EQ(fixer.FocusWinner(), mode == 0 ? "期にある日の雨に" : "");
    EXPECT_EQ(fixer.HasReviewWinner(), mode == 0);
    EXPECT_EQ(fixer.DistantPair(), nullptr);
    EXPECT_EQ(fixer.sentence(), "機にある日の飴に");
    if (mode == 5 || mode == 6) {
      ASSERT_EQ(fixer.FocusTarget(), "期にある日の飴に");
      auto first = Agreeing(fixer.FocusTarget());
      first[6].logprob = -6;
      fixer.ScoreFocus(first);
      EXPECT_EQ(fixer.FocusWinner(), "期にある日の飴に");
      EXPECT_EQ(fixer.FocusChanges().size(), 1);
    } else {
      EXPECT_FALSE(fixer.focusing());
    }
  }
}

TEST(ZenzVerifyFixerTest, BoundaryShiftOnlyAfterOrdinaryScanAndBeforeReplay) {
  enum Mode {
    kShift,
    kNonParticle,
    kBelow,
    kLater,
    kInside,
    kProtected,
    kLinked,
    kDropped,
    kDigit,
    kSingle,
    kWeakWord,
    kRollback,
    kFailed
  };
  for (Mode mode :
       {kShift, kNonParticle, kBelow, kLater, kInside, kProtected, kLinked,
        kDropped, kDigit, kSingle, kWeakWord, kRollback, kFailed}) {
    SCOPED_TRACE(mode);
    ZenzProtectedRanges protected_words, linked;
    if (mode == kProtected) protected_words.emplace_back(0, 1);
    if (mode == kLinked) linked.emplace_back(1, 2);
    const std::string right = mode == kDigit ? "二" : "入";
    const std::string original = "彼" + right + "っていた";
    ZenzVerifyFixer fixer(original, 1, protected_words, true, linked);
    ZenzVerifyFixer::Groups groups{{"彼"}, {right + "っていた"}};
    // A kana alternative for the same span can also begin with a particle.
    if (mode == kShift) groups[1].push_back("はいっていた");
    if (mode == kSingle) groups = {{original}};
    if (mode == kInside) groups = {{"彼入って"}, {"いた"}};
    fixer.SupplyFocus({}, 0, groups);
    if (mode == kDropped) fixer.RecordPromptCoverage("verify incomplete");
    auto tokens = Agreeing(original);
    tokens[1] =
        Token(right, -1, {{"は", mode == kBelow ? -.51f : -.5f}, {right, -1}});
    if (mode == kNonParticle)
      tokens[1] = Token(right, -1, {{"ふ", -.5f}, {right, -1}});
    if (mode == kLater) tokens[4] = Token("い", -2, {{"居", -.5f}, {"い", -2}});
    fixer.OnVerified(
        tokens, mode == kWeakWord ? std::optional<float>{.5f} : std::nullopt);
    if (mode == kLater) {
      EXPECT_FALSE(fixer.boundary_shift());
      EXPECT_EQ(fixer.NextStep().text, "彼入って居");
    } else if (mode == kShift || mode == kRollback || mode == kFailed) {
      ASSERT_TRUE(fixer.boundary_shift());
      EXPECT_EQ(fixer.boundary_shift()->right, 1);
      EXPECT_EQ(fixer.boundary_shift()->kana, "は");
      EXPECT_EQ(fixer.NextStep().text, "彼は");
      EXPECT_FALSE(fixer.IsContextualProposal());
      EXPECT_FALSE(fixer.SuggestionConstraint(false).strong_split_evidence);
      if (mode == kShift) {
        fixer.OnConverted({});
        EXPECT_EQ(fixer.stop(), Stop::kPassed);
        EXPECT_FALSE(fixer.boundary_shift());
      } else {
        fixer.OnConverted({.value = "彼は言っていた", .applied = true});
        if (mode == kFailed)
          fixer.OnVerified(std::nullopt);
        else
          fixer.OnVerified(Agreeing("彼は言っていた", -2));
        EXPECT_EQ(fixer.stop(),
                  mode == kFailed ? Stop::kFailed : Stop::kScoreWorse);
      }
    } else {
      EXPECT_FALSE(fixer.boundary_shift());
      EXPECT_EQ(fixer.stop(), Stop::kPassed);
    }
    EXPECT_EQ(fixer.sentence(), original);
  }
}

TEST(ZenzVerifyFixerTest, BoundaryShiftRequiresCompleteRecheckAndEndsTheEdit) {
  enum Mode { kComplete, kMissing, kDifferent };
  for (Mode mode : {kComplete, kMissing, kDifferent}) {
    ZenzVerifyFixer fixer("全てハムになる", 1);
    fixer.SupplyFocus({}, 0, {{"全て"}, {"ハムになる"}});
    auto tokens = Agreeing("全てハムになる");
    tokens[2] = Token("ハ", -2, {{"は", -1.5f}, {"ハ", -2}});
    fixer.OnVerified(tokens);
    ASSERT_TRUE(fixer.boundary_shift());
    fixer.OnConverted({.value = "全ては無になる", .applied = true});
    if (mode == kMissing) fixer.RecordPromptCoverage("verify incomplete");
    auto result =
        Agreeing(mode == kDifferent ? "全ては霧になる" : "全ては無になる");
    // No further edit may change the newly verified boundary.
    result[2] = Token("は", -1.2f, {{"が", 0}, {"は", -1.2f}});
    fixer.OnVerified(result);
    EXPECT_EQ(fixer.stop(), mode == kComplete ? Stop::kPassed : Stop::kFailed);
    EXPECT_EQ(fixer.sentence(),
              mode == kComplete ? "全ては無になる" : "全てハムになる");
  }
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

TEST(ZenzVerifyFixerTest, CollocationMarginOnlyAppliesToFirstCheck) {
  auto first = Agreeing("過熱と飴");
  first[0] = Token("過", -2, {{"加", 0}, {"過", -2}});
  first[3] = Token("飴", -2, {{"雨", 0}, {"飴", -2}});
  ZenzVerifyFixer ordinary("過熱と飴", 1.0f);
  ordinary.OnVerified(first);
  ASSERT_EQ(ordinary.NextStep().text, "加");

  ZenzVerifyFixer fixer("過熱と飴", 1.0f, {}, true, {{0, 2}});
  fixer.OnVerified(first);
  // Skip the weak proposal, but keep checking beyond the promoted word.
  ASSERT_EQ(fixer.NextStep().text, "過熱と雨");
  fixer.OnConverted({"過熱と雨", true, false});
  ASSERT_EQ(fixer.NextStep().kind, Kind::kVerify);
  auto second = Agreeing("過熱と雨");
  second[0] = first[0];
  fixer.OnVerified(second);
  EXPECT_EQ(fixer.NextStep().text, "加");
}

TEST(ZenzVerifyFixerTest, CollocationMarginDoesNotOverrideProtection) {
  const std::vector<ZenzTokenInfo> tokens = {
      Token("過", -3, {{"加", 0}, {"火", -1}, {"過", -3}}), End()};
  ZenzVerifyFixer fixer("過", 1.0f, {}, true, {{0, 1}});
  fixer.OnVerified(tokens);
  ASSERT_EQ(fixer.NextStep().text, "加");
  fixer.OnConverted({"過", false, false});
  EXPECT_EQ(fixer.NextStep().kind, Kind::kDone);

  ZenzVerifyFixer strict("過", 4.0f, {}, true, {{0, 1}});
  strict.OnVerified(tokens);
  EXPECT_EQ(strict.stop(), Stop::kPassed);
  ZenzVerifyFixer user("過", 1.0f, {{0, 1}}, true, {{0, 1}});
  user.OnVerified(tokens);
  EXPECT_EQ(user.stop(), Stop::kPassed);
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

TEST(ZenzVerifyFixerTest, SplitEvidenceRequiresCurrentFiniteMargin) {
  ZenzVerifyFixer fixer("飴", 1.0f);
  EXPECT_FALSE(fixer.SuggestionConstraint(false).strong_split_evidence);
  fixer.OnVerified(std::vector{
      Token("飴", -6.5f, {{"雨", -0.5f}, {"天", -0.51f}, {"飴", -6.5f}}),
      End()});
  ASSERT_EQ(fixer.NextStep().text, "雨");
  EXPECT_TRUE(fixer.SuggestionConstraint(false).strong_split_evidence);
  EXPECT_FALSE(fixer.SuggestionConstraint(true).strong_split_evidence);
  fixer.OnConverted({"飴", false, false});
  ASSERT_EQ(fixer.NextStep().text, "天");
  EXPECT_EQ(fixer.SuggestionConstraint(false).spelling_check,
            SurfacePrefixConstraint::SpellingCheck::kWord);
  EXPECT_FALSE(fixer.SuggestionConstraint(false).strong_split_evidence);

  ZenzVerifyFixer invalid("飴", 1.0f);
  const float inf = std::numeric_limits<float>::infinity();
  invalid.OnVerified(
      std::vector{Token("飴", -7, {{"雨", inf}, {"飴", -7}}), End()});
  EXPECT_FALSE(invalid.SuggestionConstraint(false).strong_split_evidence);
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
  EXPECT_TRUE(fixer.FocusTargetUnfolded());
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

TEST(ZenzVerifyFixerTest, OffersOnlyOneEarlierCompoundAfterKeptWord) {
  for (int mode = 0; mode <= 12; ++mode) {
    SCOPED_TRACE(mode);
    const std::string rest = mode == 4 ? "けあう" : "け合う";
    const std::string first = "掛" + rest;
    const std::string middle = mode == 5 ? "2人の" : "人の";
    const std::string text = first + middle + "思想";
    ZenzProtectedRanges ranges;
    if (mode == 1) ranges.emplace_back(0, 1);
    ZenzVerifyFixer fixer(text, 1, ranges, false);
    ZenzVerifyFixer::Groups groups{{first}, {middle}, {"思想"}};
    if (mode == 2) groups[0].push_back("駆け合う");
    if (mode == 3) groups[1][0] = "別の";
    if (mode == 6) groups = {{first}, {middle + "思"}, {"想"}};
    fixer.SupplyFocus({}, mode == 8 ? 1 : 0, groups);
    const std::string alt = mode == 9 ? "駆け" : mode == 10 ? "三" : "駆";
    auto tokens = Agreeing(text);
    tokens[0] = Token("掛", -1,
                      {{"掛", -1},
                       {alt, mode == 7    ? -2.2f
                             : mode == 12 ? -2.f
                                          : -1.4f}});
    if (mode == 0) tokens[0].top.push_back({"書", -1.6f});
    tokens[tokens.size() - 3] = Token("思", -5, {{"試", -1}, {"思", -5}});
    if (mode == 11) fixer.RecordPromptCoverage("verify incomplete");
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    EXPECT_FALSE(fixer.OfferEarlierCompound());
    fixer.OnConverted({text, false, true});
    ASSERT_EQ(fixer.stop(), Stop::kKeptWord);
    EXPECT_EQ(fixer.OfferEarlierCompound(), mode == 0 || mode == 12);
    EXPECT_FALSE(fixer.OfferEarlierCompound());
    fixer.StartFocus(text, true);
    EXPECT_EQ(fixer.sentence(), text);
    if (mode && mode != 12) {
      EXPECT_TRUE(fixer.StartRerank().empty());
      continue;
    }
    EXPECT_EQ(fixer.StartRerank(),
              (std::vector<std::string>{text, "駆け合う人の思想"}));
    EXPECT_EQ(fixer.FirstStrictChoice(), 2);
    ASSERT_NE(fixer.InitialReplayCandidate(), nullptr);
    fixer.FinishRerank(1);
    EXPECT_EQ(fixer.FocusSource(), 0);
    EXPECT_EQ(fixer.FocusChanges(),
              (std::vector<std::pair<size_t, std::string>>{{0, "駆け合う"}}));
    EXPECT_FALSE(fixer.OfferEarlierCompound());
  }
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

// The comma separates a 20-character reading from the 21 characters
// containing the ambiguous word. Only the last mark crosses the threshold.
constexpr char kBefore[] = "毎日資料を確認していますが、";
constexpr char kAfter[] = "が短いためもっと時間が欲しい。";
std::vector<std::string> LongReadings() {
  return {"まいにちしりょうをかくにんしていますが、", "きかん",
          "がみじかいためもっとじかんがほしい。"};
}

ZenzVerifyFixer AmbiguousPeriod(int rank, const std::string& alternate,
                                ZenzProtectedRanges ranges = {},
                                float alternative_score = -4.5f) {
  ZenzVerifyFixer fixer(std::string(kBefore) + "機関" + kAfter, 3,
                        std::move(ranges));
  std::vector<std::string> choices(rank);
  choices.front() = "機関";
  choices.back() = alternate;
  fixer.SupplyFocus({{kBefore}, choices, {kAfter}}, 5);
  // The default gain is too low to start a primary fix or a legacy
  // whole-sentence comparison.
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token(kBefore, 0, {}),
      Token("機関", -5, {{alternate, alternative_score}, {"機関", -5}}),
      Token(kAfter, 0, {}), End(0)});
  fixer.StartFocus(fixer.sentence());
  return fixer;
}

TEST(ZenzVerifyFixerTest, ContextReviewOnlyConfirmsIdenticalPositiveFullScore) {
  const std::string text = std::string(kBefore) + "機関" + kAfter;
  const std::string target = std::string(kBefore) + "期間" + kAfter;
  for (float gain : {-0.5f, 0.f, 0.5f}) {
    ZenzVerifyFixer fixer(text, 3);
    ZenzVerifyFixer::Groups groups{
        {kBefore}, {"機関", "", "", "期間"}, {kAfter}};
    fixer.SupplyFocus(groups, 0, groups);
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token(kBefore, 0, {}),
        Token("機関", -5, {{"期間", -4.5f}, {"機関", -5}}),
        Token(kAfter, 0, {}), End(0)});
    fixer.StartFocus(text, true);
    fixer.StartContextReview(LongReadings());
    ASSERT_EQ(fixer.FocusTarget(), target);
    EXPECT_FALSE(fixer.ConfirmScoredPair());
    fixer.ScoreFocus({Token(target, -5 + gain, {}), End(0)});
    ASSERT_EQ(fixer.StartRerank(), (std::vector<std::string>{text, target}));
    fixer.RecordPromptCoverage(
        "verify context_steps_dropped=0 conditions_dropped=0 rinna=1");
    EXPECT_EQ(fixer.ConfirmScoredPair(), gain > 0);
    fixer.RecordPromptCoverage(
        "verify context_steps_dropped=0 conditions_dropped=1");
    fixer.RecordPromptCoverage(
        "verify context_steps_dropped=0 conditions_dropped=0");
    EXPECT_FALSE(fixer.ConfirmScoredPair());
    fixer.FinishRerank(0);
    EXPECT_FALSE(fixer.HasReviewWinner());
  }
}

TEST(ZenzVerifyFixerTest,
     FocusCounterRequiresSameValueReadingSuffixAndSupport) {
  for (int mode = 0; mode < 9; ++mode) {
    const std::string left = mode == 7 ? "二十" : "";
    const std::string mid = mode == 8 ? "日" : "日の";
    const std::string after = mode == 8 ? "予定は" : "作業は";
    ZenzVerifyFixer fixer(left + "一" + mid + after + "二時", 3, {}, false);
    fixer.SupplyFocus({}, 0, {{"一日の"}, {"作業は"}, {"二時"}});
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token(left + "一" + mid + after, 0, {}),
        Token("二時", -12, {{"2", -.1f}, {"二", -12}}), End(0)});
    fixer.OnVerified(std::nullopt);
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    const std::string text = left + "一" + mid + after + "2時";
    fixer.OnConverted(
        {text, true, false,
         mode == 1 ? ZenzProtectedRanges{{0, 2}} : ZenzProtectedRanges{}});
    ZenzVerifyFixer::Groups parts{{"一" + mid, mode == 2   ? "2日の"
                                               : mode == 3 ? "1日も"
                                                           : "1" + mid},
                                  {after},
                                  {"2時"}};
    std::vector<std::string> keys{mode == 5   ? "いっかいの"
                                  : mode == 8 ? "いちにち"
                                              : "いちにちの",
                                  "さぎょうは", "にじ"};
    if (mode == 7) {
      parts.insert(parts.begin(), std::vector<std::string>{left});
      keys.insert(keys.begin(), "にじゅう");
    }
    fixer.SupplyFocus({}, 1, parts);
    std::vector<ZenzTokenInfo> last{
        Token("一", -2, {{"1", mode == 4 ? -3.f : -1.f}, {"一", -2}}),
        Token(mid + after + "2時", 0, {}), End(0)};
    if (mode == 7) last.insert(last.begin(), Token(left, 0, {}));
    fixer.OnVerified(last);
    fixer.StartFocus(text, false, keys);
    if (mode != 0 && mode != 6) {
      EXPECT_FALSE(fixer.focusing());
      continue;
    }
    ASSERT_EQ(fixer.FocusTarget(), "1日の作業は2時");
    fixer.ScoreFocus(
        {Token("1日の作業は2時", mode == 6 ? -2.f : -1.f, {}), End(0)});
    EXPECT_EQ(fixer.HasReviewWinner(), mode == 0);
    EXPECT_TRUE(fixer.StartRerank().empty());
  }
}

TEST(ZenzVerifyFixerTest, FocusCounterDoesNotTransferReplayToRerankWinner) {
  ZenzVerifyFixer fixer("一日の雨に二時", 3, {}, false);
  fixer.SupplyFocus({}, 0, {{"一日の"}, {"雨に"}, {"二時"}});
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("一日の雨に", 0, {}),
      Token("二時", -12, {{"2", -.1f}, {"二", -12}}), End(0)});
  fixer.OnVerified(std::nullopt);
  ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
  fixer.OnConverted({"一日の雨に2時", true, false});
  fixer.SupplyFocus({}, 1, {{"一日の", "1日の"}, {"雨に", "飴に"}, {"2時"}});
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("一", -2, {{"1", -1}, {"一", -2}}), Token("日の", 0, {}),
      Token("雨", -1, {{"飴", -.8f}, {"雨", -1}}), Token("に2時", 0, {}),
      End(0)});
  fixer.StartFocus(fixer.sentence(), true, {"いちにちの", "あめに", "にじ"});
  ASSERT_EQ(fixer.FocusTarget(), "1日の雨に2時");
  fixer.ScoreFocus({Token("1日の雨に2時", -3, {}), End(0)});
  ASSERT_EQ(fixer.StartRerank(),
            (std::vector<std::string>{"一日の雨に2時", "一日の飴に2時"}));
  fixer.FinishRerank(1);
  EXPECT_EQ(fixer.FocusWinner(), "一日の飴に2時");
  EXPECT_TRUE(fixer.HasReviewWinner());
  EXPECT_EQ(fixer.stop(), Stop::kPassed);
}

TEST(ZenzVerifyFixerTest, ContextReviewRequiresLongReadingAndUnprotectedWord) {
  auto short_keys = LongReadings();
  short_keys.back() = "がみじかいためもっとじかんがほしい";
  auto short_input = AmbiguousPeriod(10, "期間");
  short_input.StartContextReview(short_keys);
  EXPECT_FALSE(short_input.focusing());
  // Character 14 is the first character of 機関. A protected position
  // inside the replaced segment also prevents submitting the replacement.
  auto protected_word = AmbiguousPeriod(10, "期間", {{15, 16}});
  protected_word.StartContextReview(LongReadings());
  EXPECT_FALSE(protected_word.focusing());
  // A system name can fix the entire segment even if the previous
  // whole-sentence pass did not mark a protected character range.
  auto fixed = AmbiguousPeriod(10, "期間");
  fixed.StartContextReview(LongReadings(), {1});
  EXPECT_FALSE(fixed.focusing());
  EXPECT_TRUE(fixed.FocusWinner().empty());
  auto adjacent = AmbiguousPeriod(10, "期間");
  adjacent.StartContextReview(LongReadings(), {0, 2});
  EXPECT_TRUE(adjacent.reviewing());
  auto long_input = AmbiguousPeriod(10, "期間");
  long_input.StartContextReview(LongReadings());
  EXPECT_TRUE(long_input.reviewing());
}

TEST(ZenzVerifyFixerTest, ContextReviewNeedsBothScoresAndReusesBaseline) {
  struct Case {
    int rank;
    const char* alternate;
    float local_gain;
    float full_gain;
    bool accept;
    bool needs_local;
  };
  // 2.31 is just above log(10), 2.29 just below. A modest gain in both
  // contexts is enough only in the first, top-three stage.
  for (const Case& c :
       {Case{10, "期間", 2.31f, 2.31f, true, true},
        Case{10, "期間", 2.29f, 2.31f, false, true},
        Case{10, "期間", 2.31f, 2.29f, false, false},
        Case{3, "期間", 1, 1, true, true}, Case{3, "期間", 1, 0, false, false},
        Case{3, "期間", 2.5f, 3, true, true},
        Case{10, "期間", 3.3f, 2.5f, false, true},
        Case{4, "期間", 1, 1, false, false},
        Case{10, "キカン", 4, 4, false, false}}) {
    SCOPED_TRACE(::testing::Message() << c.rank << "/" << c.alternate << "/"
                                      << c.local_gain << "/" << c.full_gain);
    auto fixer = AmbiguousPeriod(c.rank, c.alternate);
    ASSERT_TRUE(fixer.done());
    ASSERT_FALSE(fixer.focusing());
    const std::string original = fixer.sentence();
    const std::string local = std::string(c.alternate) + kAfter;
    const std::string revised = kBefore + local;
    const auto readings = LongReadings();
    fixer.StartContextReview(readings);
    std::vector<std::string> requested;
    while (fixer.focusing()) {
      ASSERT_TRUE(fixer.reviewing());
      const std::string target = fixer.FocusTarget();
      ASSERT_NE(target, original);  // Already checked by OnVerified.
      for (const auto& seen : requested) {
        ASSERT_NE(target, seen);
      }
      requested.push_back(target);
      ASSERT_TRUE(target == std::string("機関") + kAfter || target == local ||
                  target == revised)
          << target;
      if (target == revised) {
        EXPECT_TRUE(fixer.ReviewReading().empty());
        const auto [reading, before, alternative] = fixer.ReviewLocalTexts();
        EXPECT_EQ(reading, readings[1] + readings[2]);
        EXPECT_EQ(before, std::string("機関") + kAfter);
        EXPECT_EQ(alternative, local);
      } else {
        EXPECT_EQ(fixer.ReviewReading(), readings[1] + readings[2]);
        EXPECT_EQ(fixer.ReviewContext(), kBefore);
      }
      const float gain = target == revised ? c.full_gain
                         : target == local ? c.local_gain
                                           : 0;
      fixer.ScoreFocus({Token(target, -5 + gain, {}), End(0)});
    }
    EXPECT_EQ(fixer.sentence(), original);
    if (std::string(c.alternate) == "キカン") {
      EXPECT_TRUE(requested.empty());
    } else {
      ASSERT_FALSE(requested.empty());
      EXPECT_EQ(requested.front(), revised);
    }
    if (c.needs_local) {
      EXPECT_EQ(requested.size(), 3);
    } else {
      // Either the whole score or a protected spelling rules out both passes.
      EXPECT_LE(requested.size(), 1);
    }
    if (c.accept) {
      EXPECT_EQ(fixer.FocusSource(), 5);
      ASSERT_EQ(fixer.FocusChanges().size(), 1);
      EXPECT_EQ(fixer.FocusChanges()[0].first, 1);
      EXPECT_EQ(fixer.FocusChanges()[0].second, c.alternate);
    } else {
      EXPECT_TRUE(fixer.FocusWinner().empty());
    }
    fixer.UseFocusWinner();
    EXPECT_EQ(fixer.sentence(), c.accept ? revised : original);
  }
}

TEST(ZenzVerifyFixerTest, ContextReviewReusesFullScoreOnlyForTheSameCheck) {
  const std::string original = std::string(kBefore) + "機関" + kAfter;
  const std::string revised = std::string(kBefore) + "期間" + kAfter;
  for (bool enable_review : {true, false}) {
    SCOPED_TRACE(enable_review);
    ZenzVerifyFixer fixer(original, 1, {}, enable_review);
    fixer.SupplyFocus({{kBefore}, {"機関", "期間"}, {kAfter}});
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token(kBefore, 0, {}), Token("機関", -5, {{"期間", -2}, {"機関", -5}}),
        Token(kAfter, 0, {}), End(0)});
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    fixer.OnConverted({revised, true, false});
    fixer.OnVerified(
        std::vector<ZenzTokenInfo>{Token(revised, -6, {}), End(0)});
    ASSERT_EQ(fixer.stop(), Stop::kScoreWorse);
    fixer.StartFocus(original);
    ASSERT_EQ(fixer.FocusTarget(), revised);
    EXPECT_EQ(fixer.ReuseFocusScore(), enable_review);
    EXPECT_EQ(fixer.FocusScored(), 0);
    EXPECT_EQ(fixer.focusing(), !enable_review);
    EXPECT_TRUE(fixer.FocusWinner().empty());
  }
  // Even with identical text the next input owns a new score cache.
  auto next = AmbiguousPeriod(2, "期間", {}, -3.5f);
  ASSERT_EQ(next.FocusTarget(), revised);
  EXPECT_FALSE(next.ReuseFocusScore());
  EXPECT_EQ(next.FocusTarget(), revised);
}

TEST(ZenzVerifyFixerTest, ContextReviewFirstPassScoresFullBeforeLocal) {
  const std::string original = std::string(kBefore) + "機関" + kAfter;
  const std::string first = std::string("基幹") + kAfter;
  const std::string second = std::string("期間") + kAfter;
  // A losing first choice can either yield to a better choice in the
  // same segment or block it by winning on the sum of the two scores.
  for (float first_local : {-4.0f, -2.5f, 0.0f}) {
    SCOPED_TRACE(first_local);
    const bool conflicting = first_local == 0;
    ZenzVerifyFixer fixer(original, 3);
    fixer.SupplyFocus({{kBefore}, {"機関", "基幹", "期間"}, {kAfter}});
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token(kBefore, 0, {}),
        Token("機関", -5, {{"基幹", -4.4f}, {"期間", -4.5f}, {"機関", -5}}),
        Token(kAfter, 0, {}), End(0)});
    fixer.StartFocus(original);
    const auto readings = LongReadings();
    fixer.StartContextReview(readings);
    for (const auto& word : {first, second}) {
      ASSERT_TRUE(fixer.reviewing());
      ASSERT_EQ(fixer.FocusTarget(), kBefore + word);
      EXPECT_TRUE(fixer.ReviewReading().empty());
      const auto local = fixer.ReviewLocalTexts();
      EXPECT_EQ(local.reading, readings[1] + readings[2]);
      EXPECT_EQ(local.original, std::string("機関") + kAfter);
      EXPECT_EQ(local.alternative, word);
      const float score = conflicting ? (word == first ? -6 : -3.5f)
                                      : (word == first ? -4 : -3);
      fixer.ScoreFocus({Token(fixer.FocusTarget(), score, {}), End(0)});
    }
    // A common local baseline is needed once. A poor full score must not
    // remove a competing edit that can still win by its mean score.
    for (const auto& word : {std::string("機関") + kAfter, first, second}) {
      ASSERT_EQ(fixer.FocusTarget(), word);
      EXPECT_EQ(fixer.ReviewReading(), readings[1] + readings[2]);
      float score = -5;
      if (word == first) score = first_local;
      if (word == second) score = conflicting ? -3.5f : -3;
      fixer.ScoreFocus({Token(word, score, {}), End(0)});
    }
    EXPECT_FALSE(fixer.focusing());
    EXPECT_EQ(fixer.FocusWinner(), conflicting ? "" : kBefore + second);
  }
}

TEST(ZenzVerifyFixerTest, ContextReviewReordersFullRequestsOnlyAfterPreflight) {
  const std::string before = "毎日資料を照会していますが、";
  const std::string changed = "毎日資料を紹介していますが、";
  const std::string after = std::string("機関") + kAfter;
  const std::string first = std::string("基幹") + kAfter;
  const std::string second = std::string("期間") + kAfter;
  const ZenzVerifyFixer::ReviewPermission allow =
      [](absl::string_view, absl::string_view, ZenzVerifyFixer::LocalTexts) {
        return true;
      };
  const ZenzVerifyFixer::ReviewPermission reject_first =
      [](absl::string_view, absl::string_view,
         ZenzVerifyFixer::LocalTexts local) {
        return local.alternative != "毎日資料を紹介していますが、";
      };
  for (auto permission :
       {allow, reject_first, ZenzVerifyFixer::ReviewPermission{}}) {
    SCOPED_TRACE(permission == allow);
    ZenzVerifyFixer fixer(before + after, 3);
    fixer.SupplyFocus({{before, changed}, {"機関", "基幹", "期間"}, {kAfter}});
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("毎日資料を", 0, {}),
        Token("照会", -2.5f, {{"紹介", -2}, {"照会", -2.5f}}),
        Token("していますが、", 0, {}),
        Token("機関", -2.5f, {{"基幹", -2}, {"期間", -2.1f}, {"機関", -2.5f}}),
        Token(kAfter, 0, {}), End(0)});
    fixer.StartFocus(fixer.sentence());
    auto readings = LongReadings();
    readings[0] = "まいにちしりょうをしょうかいしていますが、";
    fixer.StartContextReview(readings, {}, permission);
    if (permission == reject_first) {
      // Leave the blocked request first for the session to reject.
      ASSERT_TRUE(fixer.reviewing());
      EXPECT_EQ(fixer.FocusTarget(), changed + after);
      fixer.AbortFocus();
      EXPECT_TRUE(fixer.FocusWinner().empty());
      continue;
    }
    const auto supply = [&](const std::string& target, float score) {
      ASSERT_TRUE(fixer.reviewing());
      ASSERT_EQ(fixer.FocusTarget(), target);
      fixer.ScoreFocus({Token(target, score, {}), End(0)});
    };
    if (!permission) supply(changed + after, -2);
    supply(before + first, -2);
    supply(before + second, -2);
    if (permission) supply(changed + after, -2);
    // Local windows stay in source order. Pass one keeps the first tied
    // edit, whereas pass two keeps the last after the combination loses.
    supply(before, -5);
    supply(changed, -2);
    supply(after, -5);
    supply(first, -2);
    supply(second, -2);
    supply(changed + first, -6);
    EXPECT_FALSE(fixer.reviewing());
    EXPECT_EQ(fixer.FocusWinner(), before + second);
  }
}

TEST(ZenzVerifyFixerTest, ContextReviewKeepsFirstOwnerOfFoldedFullScore) {
  const std::string original = std::string(kBefore) + "機関" + kAfter;
  ZenzVerifyFixer fixer(original, 3);
  // Inserting a wide F at the end of window one or an ASCII F at the
  // start of window two gives the same wire sentence, but different locals.
  fixer.SupplyFocus({{kBefore}, {"機関"}, {kAfter}}, 0,
                    {{kBefore, std::string(kBefore) + "Ｆ"},
                     {"機関", "F機関", "期間"},
                     {kAfter}});
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token(kBefore, 0, {}),
      Token("機関", -2.5f, {{"F", -2}, {"期間", -2.1f}, {"機関", -2.5f}}),
      Token(kAfter, 0, {}), End(0)});
  fixer.StartFocus(original);
  const auto readings = LongReadings();
  fixer.StartContextReview(readings, {},
                           [](absl::string_view, absl::string_view,
                              ZenzVerifyFixer::LocalTexts) { return true; });
  ASSERT_TRUE(fixer.reviewing());
  EXPECT_EQ(fixer.FocusTarget(), std::string(kBefore) + "F機関" + kAfter);
  EXPECT_EQ(fixer.ReviewLocalTexts().reading, readings[0]);
  EXPECT_EQ(fixer.ReviewLocalTexts().alternative, std::string(kBefore) + "F");
  fixer.ScoreFocus({Token(fixer.FocusTarget(), -3, {}), End(0)});
  ASSERT_TRUE(fixer.reviewing());
  EXPECT_EQ(fixer.FocusTarget(), std::string(kBefore) + "期間" + kAfter);
  EXPECT_EQ(fixer.ReviewLocalTexts().reading, readings[1] + readings[2]);
}

TEST(ZenzVerifyFixerTest, ContextReviewStopsOnlyWhenBothPassesMustFail) {
  const std::string before = "毎日資料を照会していますが、";
  const std::string changed = "毎日資料を紹介していますが、";
  const std::string after = std::string("機関") + kAfter;
  const std::string revised = std::string("期間") + kAfter;
  const float threshold = std::log(10.0f);
  struct Case {
    float second;
    bool local_first;
  };
  for (const auto& [second, local_first] :
       {Case{-threshold - 1, false}, Case{-threshold, false},
        Case{-threshold + 1, false}, Case{-threshold, true}}) {
    SCOPED_TRACE(second);
    SCOPED_TRACE(local_first);
    ZenzVerifyFixer fixer(before + after, 3);
    // A fourth-ranked edit has no full score until it passes locally.
    std::vector<std::string> alternatives(local_first ? 4 : 2);
    alternatives.front() = "機関";
    alternatives.back() = "期間";
    fixer.SupplyFocus({{before, changed}, alternatives, {kAfter}});
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("毎日資料を", 0, {}),
        Token("照会", -threshold, {{"紹介", -2}, {"照会", -threshold}}),
        Token("していますが、", 0, {}),
        Token("機関", -threshold, {{"期間", -2}, {"機関", -threshold}}),
        Token(kAfter, 0, {}), End(0)});
    fixer.StartFocus(fixer.sentence());
    auto readings = LongReadings();
    readings[0] = "まいにちしりょうをしょうかいしていますが、";
    fixer.StartContextReview(readings);
    const auto supply = [&](const std::string& target, float score) {
      ASSERT_TRUE(fixer.reviewing());
      ASSERT_EQ(fixer.FocusTarget(), target);
      fixer.ScoreFocus({Token(target, score, {}), End(0)});
    };
    supply(changed + after, -2 * threshold + 1.5f);
    if (!local_first) supply(before + revised, second);
    // Local support exceeds the whole gain by more than log(2). The
    // protected winner invalidates every combination in pass one.
    supply(before, -3);
    supply(changed, -0.5f);
    if (second < -threshold) {
      EXPECT_FALSE(fixer.reviewing());
      EXPECT_TRUE(fixer.FocusWinner().empty());
    } else {
      // The second segment alone can still win, even exactly at log(10).
      supply(after, -2 * threshold);
      supply(revised, second);
      if (local_first) supply(before + revised, second);
      EXPECT_FALSE(fixer.reviewing());
      EXPECT_EQ(fixer.FocusWinner(), before + revised);
    }
  }
}

TEST(ZenzVerifyFixerTest, ContextReviewSkipsImpossiblePassesAfterFullChecks) {
  const std::string original = std::string(kBefore) + "機関" + kAfter;
  const float threshold = std::log(10.0f);
  for (const bool unknown : {false, true}) {
    SCOPED_TRACE(unknown);
    ZenzVerifyFixer fixer(original, 3);
    std::vector<std::string> words = {"機関", "基幹", "キカン"};
    if (unknown) words.push_back("期間");
    fixer.SupplyFocus({{kBefore}, words, {kAfter}});
    fixer.OnVerified(std::vector<ZenzTokenInfo>{Token(kBefore, 0, {}),
                                                Token("機関", -threshold,
                                                      {{"基幹", -2},
                                                       {"キカン", -2.1f},
                                                       {"期間", -2.2f},
                                                       {"機関", -threshold}}),
                                                Token(kAfter, 0, {}), End(0)});
    fixer.StartFocus(original);
    fixer.StartContextReview(LongReadings());
    const auto supply = [&](const std::string& target, float score) {
      ASSERT_TRUE(fixer.reviewing());
      ASSERT_EQ(fixer.FocusTarget(), target);
      fixer.ScoreFocus({Token(target, score, {}), End(0)});
    };
    // Neither a tie with the original nor an always protected spelling
    // can win pass one. Both full checks belong to this very review.
    supply(std::string(kBefore) + "基幹" + kAfter, -threshold);
    supply(std::string(kBefore) + "キカン" + kAfter, 0);
    const std::string local = std::string("期間") + kAfter;
    if (unknown) {
      // The fourth-ranked edit still needs independent local support
      // before its full score. Equality at log(10) suffices in both.
      supply(std::string("機関") + kAfter, -threshold);
      supply(local, 0);
      supply(kBefore + local, 0);
    }
    EXPECT_FALSE(fixer.reviewing());
    EXPECT_EQ(fixer.FocusWinner(), unknown ? kBefore + local : "");
  }
}

TEST(ZenzVerifyFixerTest, CachedFullScoreDoesNotBypassReviewOfLocalWindow) {
  const std::string original = std::string(kBefore) + "機関" + kAfter;
  const std::string local = std::string("期間") + kAfter;
  ZenzVerifyFixer fixer(original, 3);
  fixer.SupplyFocus({{kBefore}, {"機関", "期間", "基幹"}, {kAfter}});
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token(kBefore, 0, {}),
      Token("機関", -5, {{"期間", -3.5f}, {"基幹", -4.5f}, {"機関", -5}}),
      Token(kAfter, 0, {}), End(0)});
  fixer.StartFocus(original);
  ASSERT_EQ(fixer.FocusTarget(), kBefore + local);
  fixer.ScoreFocus({Token(kBefore + local, -6, {}), End(0)});
  ASSERT_FALSE(fixer.focusing());
  fixer.StartContextReview(LongReadings());
  const std::string fresh = std::string(kBefore) + "基幹" + kAfter;
  ASSERT_EQ(fixer.FocusTarget(), fresh);
  fixer.ScoreFocus({Token(fresh, -6, {}), End(0)});
  // Neither edit can win. Only the fresh request screened its local texts.
  ASSERT_TRUE(fixer.reviewing());
  EXPECT_EQ(fixer.FocusTarget(), std::string("機関") + kAfter);
  EXPECT_EQ(fixer.ReviewLocalTexts().alternative, local);
}

TEST(ZenzVerifyFixerTest, ContextReviewMultipleChoicesStillFilterLocally) {
  const std::string original = std::string(kBefore) + "機関" + kAfter;
  ZenzVerifyFixer fixer(original, 3);
  fixer.SupplyFocus({{kBefore}, {"機関", "", "", "基幹", "期間"}, {kAfter}});
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token(kBefore, 0, {}),
      Token("機関", -5, {{"基幹", -4.4f}, {"期間", -4.5f}, {"機関", -5}}),
      Token(kAfter, 0, {}), End(0)});
  fixer.StartFocus(original);
  fixer.StartContextReview(LongReadings());
  const std::string revised = std::string(kBefore) + "期間" + kAfter;
  int local_count = 0;
  int full_count = 0;
  while (fixer.reviewing()) {
    const std::string target = fixer.FocusTarget();
    if (fixer.ReviewReading().empty()) {
      // 基幹 has the highest token gain but fails locally. It should not
      // cost a whole-sentence comparison or prevent trying the next word.
      ASSERT_EQ(target, revised);
      ASSERT_EQ(local_count, 3);
      ASSERT_EQ(++full_count, 1);
    } else {
      ASSERT_LE(++local_count, 3);
    }
    float score = -5;
    if (target.find("期間") != std::string::npos) score = -2;
    if (target.find("基幹") != std::string::npos) score = -4;
    fixer.ScoreFocus({Token(target, score, {}), End(0)});
  }
  EXPECT_EQ(full_count, 1);
  EXPECT_EQ(fixer.FocusWinner(), revised);
}

TEST(ZenzVerifyFixerTest, ContextReviewReusesAlreadyCheckedAlternative) {
  auto fixer = AmbiguousPeriod(2, "期間", {}, -3.5f);
  const std::string revised = std::string(kBefore) + "期間" + kAfter;
  ASSERT_EQ(fixer.FocusTarget(), revised);
  // A gain of 2.5 is insufficient for the legacy full comparison alone.
  fixer.ScoreFocus({Token(revised, -2.5f, {}), End(0)});
  ASSERT_FALSE(fixer.focusing());
  ASSERT_TRUE(fixer.FocusWinner().empty());
  fixer.StartContextReview(LongReadings());
  // Only the two local scores are missing.
  for (const char* word : {"機関", "期間"}) {
    const std::string target = std::string(word) + kAfter;
    ASSERT_EQ(fixer.FocusTarget(), target);
    const float score = target.starts_with("機関") ? -5.0f : -2.5f;
    fixer.ScoreFocus({Token(target, score, {}), End(0)});
  }
  EXPECT_FALSE(fixer.focusing());
  EXPECT_EQ(fixer.FocusWinner(), revised);
}

TEST(ZenzVerifyFixerTest, ContextReviewKeepsInteriorOfCompound) {
  // No local score can justify a change inside the protected compound.
  // The following particle is not part of the run.
  const std::string original = std::string(kBefore) + "五壇法の" + kAfter;
  for (bool split : {false, true}) {
    SCOPED_TRACE(split);
    ZenzVerifyFixer fixer(original, 3);
    auto readings = LongReadings();
    if (split) {
      ZenzVerifyFixer::Groups groups{
          {kBefore}, {"五"}, {"壇法の", "段法の"}, {kAfter}};
      fixer.SupplyFocus(groups, 0, groups);
      readings[1] = "だんほうの";
      readings.insert(readings.begin() + 1, "ご");
    } else {
      ZenzVerifyFixer::Groups groups{
          {kBefore}, {"五壇法の", "五段法の"}, {kAfter}};
      fixer.SupplyFocus(groups, 0, groups);
      readings[1] = "ごだんほうの";
    }
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token(kBefore, 0, {}), Token("五", 0, {}),
        Token("壇", -6, {{"段", -5.5f}, {"壇", -6}}), Token("法の", 0, {}),
        Token(kAfter, 0, {}), End(0)});
    fixer.StartFocus(original, true);
    fixer.StartContextReview(readings);
    for (int i = 0; i < 3 && fixer.reviewing(); ++i) {
      ASSERT_TRUE(fixer.ReviewReading().empty());
      const std::string target = fixer.FocusTarget();
      const float score = target.find("段") == std::string::npos ? -6 : -1;
      fixer.ScoreFocus({Token(target, score, {}), End(0)});
    }
    EXPECT_FALSE(fixer.focusing());
    EXPECT_TRUE(fixer.StartRerank().empty());
    EXPECT_TRUE(fixer.FocusWinner().empty());
    fixer.UseFocusWinner();
    EXPECT_EQ(fixer.sentence(), original);
  }
}

TEST(ZenzVerifyFixerTest, ContextReviewCannotReviveInterruptedComparison) {
  for (bool abort : {false, true}) {
    auto fixer = AmbiguousPeriod(10, "期間");
    const std::string original = fixer.sentence();
    fixer.StartContextReview(LongReadings());
    ASSERT_TRUE(fixer.reviewing());
    const auto late = Agreeing(fixer.FocusTarget());
    if (abort) {
      fixer.AbortFocus();
    } else {
      fixer.FinishFocus();
    }
    fixer.ScoreFocus(late);
    fixer.StartContextReview(LongReadings());
    EXPECT_FALSE(fixer.focusing());
    EXPECT_TRUE(fixer.FocusWinner().empty());
    fixer.UseFocusWinner();
    EXPECT_EQ(fixer.sentence(), original);
  }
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

TEST(ZenzVerifyFixerTest, DigitDraftStopsAtFirstMismatch) {
  for (const std::string next : {"0", "7", "月"}) {
    ZenzVerifyFixer fixer("二", 1.0f);
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("二", -6.0f, {{"2", -0.1f}, {"二", -6.0f}}), End()});
    fixer.DraftDigits("にせんごねん");
    ASSERT_EQ(fixer.NextStep().text, "2005");
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("2", -0.1f, {{"2", -0.1f}}), Token("0", -0.1f, {{"0", -0.1f}}),
        Token("0", -0.1f, {{next, -0.1f}}), Token("5", -0.1f, {{"5", -0.1f}}),
        Token("", -0.1f, {{"年", -0.1f}})});
    EXPECT_EQ(fixer.NextStep().kind,
              next == "7" ? Kind::kVerify : Kind::kConvert);
    EXPECT_EQ(fixer.NextStep().text, next == "7"   ? "207"
                                     : next == "0" ? "2005"
                                                   : "20");
  }
}

TEST(ZenzVerifyFixerTest, DigitDraftRetriesOnlyCheckedPrefix) {
  ZenzVerifyFixer fixer("二", 1.0f);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("二", -6.0f, {{"2", -0.1f}, {"二", -6.0f}}), End()});
  fixer.DraftDigits("にせんごねん");
  fixer.OnVerified(std::vector<ZenzTokenInfo>{Token("2005", -0.1f, {}), End()});
  EXPECT_FALSE(fixer.NeedsDigitDraft());
  EXPECT_EQ(fixer.NextStep().text, "2");
  fixer.OnVerified(WritesNext("年"));
  EXPECT_EQ(fixer.NextStep().kind, Kind::kConvert);
}

TEST(ZenzVerifyFixerTest, DigitDraftChecksEveryTokenOfSingleLongCounter) {
  for (int failure : {-1, 1, 2, 3}) {
    ZenzVerifyFixer fixer("十二", 1.0f);
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("十二", -6.0f, {{"1", -0.1f}, {"十二", -6.0f}}), End()});
    fixer.DraftDigits("じゅうにじかんを");
    ASSERT_EQ(fixer.NextStep().text, "12時間");
    auto tokens = Agreeing(fixer.NextStep().text);
    if (failure >= 0) tokens[failure].top.front().bytes = "3";
    fixer.OnVerified(tokens);
    EXPECT_EQ(fixer.NextStep().kind,
              failure >= 0 ? Kind::kVerify : Kind::kConvert);
    EXPECT_EQ(fixer.NextStep().text, failure >= 0 ? "1" : "12時間");
  }
}

TEST(ZenzVerifyFixerTest, DigitSeriesRequiresAgreementThroughLastCounter) {
  for (const bool mismatch : {false, true}) {
    ZenzVerifyFixer fixer("二", 1.0f);
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("二", -6.0f, {{"2", -0.1f}, {"二", -6.0f}}), End()});
    fixer.DraftDigits("にねんさんかげつ");
    ASSERT_EQ(fixer.NextStep().text, "2年3ヶ月");
    auto tokens = Agreeing(fixer.NextStep().text);
    if (mismatch) tokens[2].top.front().bytes = "4";
    fixer.OnVerified(tokens);
    EXPECT_EQ(fixer.NextStep().kind, mismatch ? Kind::kVerify : Kind::kConvert);
    EXPECT_EQ(fixer.NextStep().text, mismatch ? "2" : "2年3ヶ月");
  }
}

TEST(ZenzVerifyFixerTest,
     RerankNearbyRequiresTwoCloseAlternativesAndFreeContext) {
  for (int mode : {0, 1, 2, 3}) {
    ZenzProtectedRanges ranges{{0, 1}};
    if (mode == 1) ranges.emplace_back(2, 4);
    ZenzVerifyFixer fixer("彼は道を公開する", 1.0f, ranges);
    fixer.SupplyFocus(
        {}, 0,
        {{"彼"}, {"は"}, {"道を"}, {"公開する", "航海する", "後悔する"}});
    auto tokens = Agreeing(fixer.sentence());
    tokens[4] =
        Token("公", -6,
              {{"航", -0.2f}, {"後", mode == 2 ? -2.0f : -0.5f}, {"公", -6}});
    fixer.OnVerified(tokens);
    auto plan = fixer.NearbySpellings();
    if (mode == 1 || mode == 2) {
      EXPECT_FALSE(plan);
      continue;
    }
    ASSERT_TRUE(plan);
    EXPECT_EQ(plan->segment, 3);
    fixer.StartLocalComparison(std::move(*plan));
    fixer.FinishRerank(mode == 3 ? 3 : 2);
    EXPECT_EQ(fixer.HasReviewWinner(), mode != 3);
    EXPECT_EQ(fixer.FocusWinner(), mode == 3 ? "" : "彼は道を後悔する");
    EXPECT_EQ(fixer.sentence(), "彼は道を公開する");
  }
}

TEST(ZenzVerifyFixerTest, RerankNearbyPreservesNumbersInCompounds) {
  struct Alternatives {
    std::string original;
    std::string second;
    std::string third;
  };
  for (const auto& [original, second, third] :
       std::vector<Alternatives>{{"三回", "散会", "山海"},
                                 {"散会", "三回", "山海"},
                                 {"零時", "例示", "励磁"},
                                 {"例示", "励磁", "零時"}}) {
    SCOPED_TRACE(original);
    ZenzVerifyFixer fixer("彼は道を" + original, 1.0f, {{0, 1}});
    fixer.SupplyFocus({}, 0,
                      {{"彼"}, {"は"}, {"道を"}, {original, second, third}});
    auto tokens = Agreeing(fixer.sentence());
    const std::string first = original.substr(0, 3);
    tokens[4] = Token(first, -6,
                      {{second.substr(0, 3), -0.2f},
                       {third.substr(0, 3), -0.5f},
                       {first, -6}});
    fixer.OnVerified(tokens);
    EXPECT_FALSE(fixer.NearbySpellings());
  }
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

ZenzVerifyFixer RerankExample(bool enabled, bool filtered = true) {
  ZenzVerifyFixer fixer("朝の雨を", 1.0f);
  ZenzVerifyFixer::Groups groups{{"朝"}, {"の"}, {"雨を", "飴を", "天を"}};
  fixer.SupplyFocus(groups, 0, filtered ? groups : ZenzVerifyFixer::Groups{});
  auto tokens = Agreeing("朝の雨を");
  tokens[2] = Token("雨", -6, {{"飴", -0.1f}, {"雨", -6}});
  fixer.OnVerified(tokens);
  EXPECT_EQ(fixer.NextStep().kind, Kind::kConvert);
  fixer.SupplyFocus({{"朝"}, {"の"}, {"飴を"}}, 1);
  fixer.OnConverted({"朝の飴を", true, false});
  fixer.OnVerified(Agreeing("朝の飴を"));
  fixer.StartFocus(fixer.sentence(), enabled);
  return fixer;
}

TEST(ZenzVerifyFixerTest, TwoWordReviewKeepsTheOriginalChoices) {
  enum Case {
    kPair,
    kRestore,
    kAbort,
    kNoContext,
    kChangedReading,
    kDroppedContext,
    kProtected,
    kFiltered,
    kNumber,
    kEnding,
    kLength,
    kFirstTie,
    kSecondTie
  };
  for (auto mode : {kPair, kRestore, kAbort, kNoContext, kChangedReading,
                    kDroppedContext, kProtected, kFiltered, kNumber, kEnding,
                    kLength, kFirstTie, kSecondTie}) {
    SCOPED_TRACE(mode);
    ZenzVerifyFixer fixer("後援を聞いた", 1.0f);
    ZenzVerifyFixer::Groups first{{"後援を", "講演を"}, {"聞いた", "聴いた"}};
    if (mode == kFiltered) first[0] = {"後援を", "", "講演を"};
    if (mode == kNumber) first[0][1] = "講一を";
    if (mode == kEnding) first[1][1] = "聴いて";
    if (mode == kLength) first[1][1] = "聴取いた";
    fixer.SupplyFocus({}, 0, first);
    auto tokens = Agreeing("後援を聞いた");
    tokens[0] =
        Token("後", -1, {{"講", mode == kFirstTie ? -1.f : -.8f}, {"後", -1}});
    tokens[3] = Token(
        "聞", -3,
        {{"き", -.1f}, {"聴", mode == kSecondTie ? -3.f : -1.f}, {"聞", -3}});
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    const std::string answer = "後援をきいた";
    fixer.OnConverted({answer, true, false,
                       mode == kProtected ? ZenzProtectedRanges{{0, 2}}
                                          : ZenzProtectedRanges{}});
    fixer.SupplyFocus({}, 1, {{"後援を"}, {"きいた"}});
    fixer.OnVerified(Agreeing(answer));
    ASSERT_EQ(fixer.stop(), Stop::kPassed);
    const std::vector<std::string> keys{"こうえんを", "きいた"};
    auto original = keys;
    if (mode == kChangedReading) original[0] = "ごえんを";
    if (mode == kDroppedContext)
      fixer.RecordPromptCoverage("verify incomplete");
    const auto context = mode == kNoContext ? FocusContext::kNoPrompt
                                            : FocusContext::kWithPrompt;
    fixer.StartFocus(answer, true, keys, context, original);
    const auto choices = fixer.StartRerank();
    if (mode == kProtected) {
      EXPECT_EQ(fixer.TwoWordChoice(), 0);
      EXPECT_TRUE(choices.empty());
      continue;
    }
    std::vector<std::string> expected{answer, "後援を聞いた"};
    const bool pair = mode == kPair || mode == kRestore || mode == kAbort;
    if (pair) expected.push_back("講演を聴いた");
    EXPECT_EQ(choices, expected);
    EXPECT_EQ(fixer.TwoWordChoice(), pair ? 2 : 0);
    EXPECT_EQ(fixer.FirstStrictChoice(), 2);
    EXPECT_EQ(fixer.InitialReplayCandidate(), nullptr);
    if (mode == kAbort)
      fixer.AbortFocus();
    else
      fixer.FinishRerank(mode == kPair ? 2 : 1);
    EXPECT_EQ(fixer.TwoWordChoice(), 0);
    EXPECT_EQ(fixer.WinnerReplay() == SegmentReplay::kReplaceBoth,
              mode == kPair);
    EXPECT_NE(fixer.WinnerReplay(), SegmentReplay::kJoinLastEdits);
    if (mode == kAbort) {
      EXPECT_TRUE(fixer.FocusWinner().empty());
      continue;
    }
    EXPECT_EQ(fixer.FocusSource(), 0);
    EXPECT_TRUE(fixer.HasReviewWinner());
    EXPECT_EQ(fixer.FocusWinner(), expected[mode == kPair ? 2 : 1]);
    EXPECT_EQ(fixer.FocusChanges().size(), mode == kPair ? 2 : 0);
  }
}

TEST(ZenzVerifyFixerTest, RerankLinksOnlyLostStemsWithMatchingReadings) {
  for (int mode = 0; mode <= 10; ++mode) {
    SCOPED_TRACE(mode);
    ZenzVerifyFixer fixer("快感の公園感で", 1, {}, mode == 9);
    ZenzVerifyFixer::Groups first{
        {"快感", "会館"},
        {"の"},
        {"公園", mode == 3 ? "七円" : "講演"},
        {"感で", "艦で", mode == 4 ? "館に" : "館で"}};
    fixer.SupplyFocus({}, 0, first);
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("快感の公園", 0, {}), Token("感", -6, {{"艦", -1}, {"感", -6}}),
        Token("で", 0, {}), End(0)});
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    const std::string answer = "快感の公園艦で";
    fixer.OnConverted(
        {answer, true, false,
         mode == 5 ? ZenzProtectedRanges{{3, 5}} : ZenzProtectedRanges{}});
    ZenzVerifyFixer::Groups last{{"快感", "会館"}, {"の"}, {"公園"}, {"艦で"}};
    if (mode == 2) last[2].push_back("講演");
    fixer.SupplyFocus({}, 1, last);
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("快感", -1, {{"会館", mode == 6 ? -2.f : -1.2f}, {"快感", -1}}),
        Token("の公園艦で", 0, {}), End(0)});
    ASSERT_EQ(fixer.stop(), Stop::kPassed);
    const std::vector<std::string> keys{"かいかん", "の", "こうえん", "かんで"};
    auto original = keys;
    if (mode == 1) original[2] = "こう";
    if (mode == 7) fixer.RecordPromptCoverage("verify incomplete");
    fixer.StartFocus(answer, true, keys, FocusContext::kNoPrompt, original);
    const auto choices = fixer.StartRerank();
    if (mode && mode != 8 && mode != 10) {
      EXPECT_EQ(fixer.LinkedSourceChoice(), 0);
      if (mode == 9) {
        ASSERT_LT(fixer.FirstStrictChoice(), choices.size());
        EXPECT_EQ(choices[fixer.FirstStrictChoice()], "会館の公園艦で");
      }
      EXPECT_EQ(fixer.FirstLinkedChoice(), 0);
      continue;
    }
    ASSERT_NE(fixer.FirstLinkedChoice(), 0);
    ASSERT_EQ(choices.size(), fixer.FirstLinkedChoice() + 1);
    EXPECT_EQ(fixer.LinkedSourceChoice(), fixer.FirstStrictChoice());
    if (mode == 10) {
      fixer.AbortFocus();
      EXPECT_EQ(fixer.FirstLinkedChoice(), 0);
      EXPECT_EQ(fixer.LinkedSourceChoice(), 0);
      continue;
    }
    EXPECT_EQ(choices.front(), answer);
    EXPECT_EQ(choices[fixer.FirstStrictChoice()], "会館の公園艦で");
    EXPECT_EQ(choices.back(), "会館の講演館で");
    fixer.FinishRerank(mode ? fixer.FirstStrictChoice() : choices.size() - 1);
    EXPECT_EQ(fixer.FirstLinkedChoice(), 0);
    EXPECT_EQ(fixer.LinkedSourceChoice(), 0);
    EXPECT_EQ(fixer.FocusSource(), mode ? 1 : 0);
    EXPECT_EQ(fixer.WinnerReplay() == SegmentReplay::kJoinLastEdits, mode == 0);
    EXPECT_EQ(fixer.FocusChanges().size(), mode ? 1 : 3);
  }
}

TEST(ZenzVerifyFixerTest, RerankRestoresLostWordBeforeSameCounter) {
  for (int mode = 0; mode <= 9; ++mode) {
    SCOPED_TRACE(mode);
    const std::string start = mode == 9 ? "" : mode == 5 ? "新" : "、";
    const std::string initial = start + "公園二時";
    const std::string final = start + "公園2時";
    ZenzVerifyFixer fixer(initial, 1, {}, false);
    ZenzVerifyFixer::Groups first{{start},
                                  {"公園", mode == 4 ? "七円" : "講演"},
                                  {"二時", mode == 3 ? "3時" : "2時"}};
    if (mode == 9) first.erase(first.begin());
    fixer.SupplyFocus({}, 0, first);
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token(start + "公園", 0, {}),
        Token("二時", -12, {{"2", -.1f}, {"二", -12}}), End(0)});
    fixer.OnVerified(std::nullopt);
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    fixer.OnConverted(
        {final, true, false,
         mode == 6 ? ZenzProtectedRanges{{1, 3}} : ZenzProtectedRanges{}});
    ZenzVerifyFixer::Groups last{{start}, {"公園"}, {"2時"}};
    if (mode == 2) last[1].push_back("講演");
    if (mode == 9) last.erase(last.begin());
    fixer.SupplyFocus({}, 1, last);
    fixer.OnVerified(Agreeing(final));
    std::vector<std::string> keys{start, "こうえん",
                                  mode == 7 ? "にふん" : "にじ"};
    if (mode == 9) keys.erase(keys.begin());
    auto original = keys;
    if (mode == 1) original[1] = "こう";
    fixer.StartFocus(final, mode != 8, keys, FocusContext::kNoPrompt, original);
    const auto choices = fixer.StartRerank();
    EXPECT_EQ(fixer.ReviewsBeforeCounter(), mode == 0);
    if (mode) {
      EXPECT_TRUE(choices.empty());
      continue;
    }
    EXPECT_EQ(choices, (std::vector<std::string>{final, "、講演2時"}));
    fixer.FinishRerank(1);
    EXPECT_TRUE(fixer.HasReviewWinner());
    EXPECT_EQ(fixer.FocusSource(), 0);
    EXPECT_EQ(
        fixer.FocusChanges(),
        (std::vector<std::pair<size_t, std::string>>{{1, "講演"}, {2, "2時"}}));
  }
}

TEST(ZenzVerifyFixerTest, RerankSkipsOnlyStrictlyWorseCompleteSuffix) {
  for (int mode : {0, 1, 2}) {
    ZenzVerifyFixer fixer("公園のうえです", 1, {}, false);
    fixer.SupplyFocus({}, 0, {{"公園の", "講演の"}, {"うえ", "上"}, {"です"}});
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("公園", -1, {{"公園", -1}, {"講演", -2.5}}), Token("の", 0, {}),
        Token("うえ", -5, {{"上", -1}, {"うえ", -5}}), Token("です", 0, {}),
        End(0)});
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    fixer.OnConverted({"公園の上です", true, false});
    if (mode == 2) fixer.RecordPromptCoverage("verify incomplete");
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("公園の上です", mode == 1 ? -6 : -7, {}), End(0)});
    ASSERT_EQ(fixer.stop(), Stop::kScoreWorse);
    fixer.StartFocus(fixer.sentence(), true, {}, FocusContext::kWithPrompt);
    std::vector<std::string> expected{"公園のうえです", "講演のうえです"};
    if (mode) expected.push_back("公園の上です");
    EXPECT_EQ(fixer.StartRerank(), expected);
  }
}

TEST(ZenzVerifyFixerTest, RerankLeadingWordStopsAtCompoundBoundary) {
  ZenzVerifyFixer fixer("公園管理の話", 1, {}, false);
  ZenzVerifyFixer::Groups groups{{"公園", "講演"}, {"管理の"}, {"話", "花市"}};
  fixer.SupplyFocus(groups, 0, groups);
  fixer.OnVerified(std::vector<ZenzTokenInfo>{
      Token("公園", -1, {{"公園", -1}, {"講演", -2.5}}), Token("管理の", 0, {}),
      Token("話", -5, {{"花市", -1}, {"話", -5}}), End(0)});
  ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
  fixer.OnConverted({"公園管理の花市", true, false});
  fixer.OnVerified(Agreeing("公園管理の花市", -5));
  ASSERT_EQ(fixer.stop(), Stop::kScoreWorse);
  fixer.StartFocus(fixer.sentence(), true, {}, FocusContext::kWithPrompt);
  EXPECT_EQ(fixer.FirstStrictChoice(), 1);
}

TEST(ZenzVerifyFixerTest, RerankLeadingWordAfterRejectedSuffix) {
  for (const int mode : {0, 1, 2}) {
    const bool context = mode != 0;
    ZenzVerifyFixer fixer("公園の橋です", 1, {}, false);
    ZenzVerifyFixer::Groups groups{
        {"公園の", "講演の", "後援の", "公演の", "高円の", "公園で"},
        {"橋", "箸"},
        {"です"}};
    if (mode == 2) groups[0].resize(2);
    fixer.SupplyFocus(groups, 0, groups);
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("公園", -1,
              {{"公園", -1},
               {"講演", -2.5},
               {"後援", -1.2},
               {"公演", -2},
               {"高円", -5}}),
        Token("の", 0, {}), Token("橋", -5, {{"箸", -1}, {"橋", -5}}),
        Token("です", 0, {}), End(0)});
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    fixer.OnConverted({"公園の箸です", true, false});
    fixer.OnVerified(Agreeing("公園の箸です", -5));
    ASSERT_EQ(fixer.stop(), Stop::kScoreWorse);
    fixer.StartFocus(
        fixer.sentence(), true, {},
        context ? FocusContext::kWithPrompt : FocusContext::kNoPrompt);
    while (fixer.focusing())
      fixer.ScoreFocus(Agreeing(fixer.FocusTarget(), -5));
    const auto choices = fixer.StartRerank();
    std::vector<std::string> expected{"公園の橋です"};
    if (context) expected.push_back("講演の橋です");
    EXPECT_EQ(fixer.FirstStrictChoice(), expected.size());
    if (mode != 2) expected.push_back("後援の橋です");
    EXPECT_EQ(choices, expected);
    if (mode == 2) {
      ASSERT_NE(fixer.LeadingReplayCandidate(), nullptr);
      EXPECT_EQ(fixer.LeadingReplayCandidate()->text, "講演の橋です");
      fixer.FinishRerank(0);
      EXPECT_TRUE(fixer.FocusWinner().empty());
    }
    EXPECT_EQ(fixer.LeadingReplayCandidate(), nullptr);
  }
}

TEST(ZenzVerifyFixerTest, SingleKanaAllowsAtMostOneLeadingKana) {
  for (const std::string word :
       {"お待たせしました", "おま他せしました", "お万たせしました",
        "お待たせ致しました", "お待たせしましたか", "御待たせしました"}) {
    SCOPED_TRACE(word);
    const std::string original = "おまたせしました";
    ZenzVerifyFixer fixer(original, 2.0f, {}, false);
    fixer.SupplyFocus({}, 0, {{original, word}});
    // Even a token spanning the prefix and the changed character counts.
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token(original, -.5, {{original, -.5}, {word, -.8}}), End()});
    ASSERT_EQ(fixer.stop(), Stop::kPassed);
    fixer.StartFocus(original, true);
    const auto choices = fixer.StartRerank();
    if (word == "お待たせしました") {
      ASSERT_EQ(choices, (std::vector<std::string>{original, word}));
      ASSERT_NE(fixer.InitialReplayCandidate(), nullptr);
      EXPECT_EQ(fixer.InitialReplayCandidate()->replay,
                SegmentReplay::kSingleKana);
    } else {
      EXPECT_TRUE(choices.empty());
    }
  }
}

TEST(ZenzVerifyFixerTest, ShortPairRequiresLocalEvidenceAndMatchingReadings) {
  enum Mode { kAccept, kHidden, kContext, kWeak, kRank, kReading, kTruncated };
  for (Mode mode :
       {kAccept, kHidden, kContext, kWeak, kRank, kReading, kTruncated}) {
    SCOPED_TRACE(mode);
    ZenzVerifyFixer fixer("雨がふる", 2.0f, {}, false);
    ZenzVerifyFixer::Groups groups{{"雨が"}, {"ふる", "", "降る"}};
    if (mode == kRank) groups[1] = {"ふる", "", "", "降る"};
    fixer.SupplyFocus({}, 0, groups);
    auto tokens = Agreeing("雨がふる");
    tokens[2] =
        Token("ふ", -1, {{"降", mode == kWeak ? -1.1f : -.8f}, {"ふ", -1}});
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.stop(), Stop::kPassed);
    if (mode == kTruncated) fixer.RecordPromptCoverage("verify incomplete");
    auto context = FocusContext::kStandalone;
    if (mode == kContext) context = FocusContext::kWithPrompt;
    if (mode == kHidden) context = FocusContext::kNoPrompt;
    fixer.StartFocus(fixer.sentence(), true, {"あめが", "ふる"}, context,
                     {mode == kReading ? "あめ" : "あめが", "ふる"});
    const auto choices = fixer.StartRerank();
    if (mode != kAccept) {
      EXPECT_TRUE(choices.empty());
      continue;
    }
    ASSERT_EQ(choices, (std::vector<std::string>{"雨がふる", "雨が降る"}));
    EXPECT_EQ(fixer.FirstStrictChoice(), 1);
    fixer.FinishRerank(1);
    EXPECT_EQ(fixer.WinnerReplay(), SegmentReplay::kShortPair);
    EXPECT_TRUE(fixer.HasReviewWinner());
    EXPECT_EQ(fixer.FocusWinner(), "雨が降る");
  }
}

TEST(ZenzVerifyFixerTest, StandalonePairHiraganaRequiresMatchingReadings) {
  for (bool match : {true, false}) {
    SCOPED_TRACE(match);
    ZenzVerifyFixer fixer("雨が降る", 2.0f, {}, false);
    fixer.SupplyFocus({}, 0, {{"雨が"}, {"降る", "ふる"}});
    auto tokens = Agreeing("雨が降る");
    tokens[2] = Token("降", -1, {{"ふ", -.2f}, {"降", -1}});
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.stop(), Stop::kPassed);
    fixer.StartFocus(fixer.sentence(), true, {"あめが", "ふる"},
                     FocusContext::kStandalone,
                     {match ? "あめが" : "あめ", "ふる"});
    const auto choices = fixer.StartRerank();
    if (!match) {
      EXPECT_TRUE(choices.empty());
      continue;
    }
    ASSERT_EQ(choices, (std::vector<std::string>{"雨が降る", "雨がふる"}));
    EXPECT_EQ(fixer.FirstStrictChoice(), 1);
    fixer.FinishRerank(1);
    EXPECT_TRUE(fixer.HasReviewWinner());
    EXPECT_EQ(fixer.WinnerReplay(), SegmentReplay::kShortPair);
    EXPECT_EQ(fixer.FocusWinner(), "雨がふる");
  }
}

TEST(ZenzVerifyFixerTest, StandaloneHiraganaRejectsFoldedAffixes) {
  for (const auto& [from, to] :
       std::vector<std::pair<std::string, std::string>>{
           {"Ａ機会", "Aきかい"},
           {"機会A", "きかいＡ"},
           {"Ａ機会", "Ａきかい"}}) {
    SCOPED_TRACE(from);
    SCOPED_TRACE(to);
    ZenzVerifyFixer fixer("彼は" + from + "を待つ", 2.0f, {}, false);
    fixer.SupplyFocus({}, 0, {{"彼は"}, {from, to}, {"を待つ"}});
    const bool prefix = from.starts_with("Ａ");
    auto tokens = Agreeing(prefix ? "彼はA機会を待つ" : "彼は機会Aを待つ");
    tokens[prefix ? 3 : 2] = Token("機", -1, {{"き", -.2f}, {"機", -1}});
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.stop(), Stop::kPassed);
    fixer.StartFocus(fixer.sentence(), true, {}, FocusContext::kStandalone);
    EXPECT_TRUE(fixer.StartRerank().empty());
  }
}

TEST(ZenzVerifyFixerTest, StandaloneHiraganaOnlyWhenNoOtherEditQualifies) {
  enum Mode {
    kSecond,
    kThird,
    kFourth,
    kWeak,
    kHidden,
    kContext,
    kTruncated,
    kNumber,
    kSymbol,
    kKanjiFirst,
    kKanjiLast
  };
  for (Mode mode : {kSecond, kThird, kFourth, kWeak, kHidden, kContext,
                    kTruncated, kNumber, kSymbol, kKanjiFirst, kKanjiLast}) {
    SCOPED_TRACE(mode);
    const std::string word = mode == kNumber ? "一度" : "機会";
    const std::string text = "彼は" + word + "を待つ";
    ZenzVerifyFixer fixer(text, 2.0f, {}, false);
    ZenzVerifyFixer::Groups groups{{"彼は"}, {word, "きかい"}, {"を待つ"}};
    if (mode == kThird) groups[1] = {word, "", "きかい"};
    if (mode == kFourth) groups[1] = {word, "", "", "きかい"};
    if (mode == kNumber) groups[1] = {word, "いちど"};
    if (mode == kSymbol) groups[1] = {word, "きかい！"};
    if (mode == kKanjiFirst) groups[1] = {word, "器械", "きかい"};
    if (mode == kKanjiLast) groups[1] = {word, "きかい", "器械"};
    fixer.SupplyFocus({}, 0, groups);
    auto tokens = Agreeing(text);
    // Rank two is exactly at the threshold. Check both neighbors as well.
    const float threshold = std::log(2.0f);
    const float gain = mode == kWeak     ? std::nextafter(threshold, 0.0f)
                       : mode == kSecond ? threshold
                                         : std::nextafter(threshold, 1.0f);
    tokens[2] = Token("機", -1, {{"き", gain - 1}, {"器", -.9f}, {"機", -1}});
    if (mode == kNumber)
      tokens[2] = Token("一", -1, {{"い", -.2f}, {"一", -1}});
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.stop(), Stop::kPassed);
    if (mode == kTruncated) fixer.RecordPromptCoverage("verify incomplete");
    auto context = FocusContext::kStandalone;
    if (mode == kContext) context = FocusContext::kWithPrompt;
    if (mode == kHidden) context = FocusContext::kNoPrompt;
    fixer.StartFocus(fixer.sentence(), true, {}, context);
    const auto choices = fixer.StartRerank();
    const bool kanji = mode == kKanjiFirst || mode == kKanjiLast;
    if (!kanji && mode != kSecond && mode != kThird) {
      EXPECT_TRUE(choices.empty());
      continue;
    }
    // A locally stronger kana choice cannot take a slot alongside a kanji edit.
    const std::string expected = kanji ? "彼は器械を待つ" : "彼はきかいを待つ";
    ASSERT_EQ(choices, (std::vector<std::string>{text, expected}));
    EXPECT_EQ(fixer.FirstStrictChoice(), 1);
    fixer.FinishRerank(1);
    EXPECT_TRUE(fixer.HasReviewWinner());
    EXPECT_EQ(fixer.FocusWinner(), expected);
  }
}

TEST(ZenzVerifyFixerTest, ShortPairKeepsRestorationOnOriginalPath) {
  for (const auto& [winner, omitted] : std::vector<std::pair<size_t, bool>>{
           {0, false}, {1, false}, {2, false}, {1, true}}) {
    SCOPED_TRACE(omitted);
    SCOPED_TRACE(winner);
    ZenzVerifyFixer fixer("雨が降る", 1.0f, {}, false);
    fixer.SupplyFocus({}, 0, {{"雨が"}, {"降る"}});
    auto tokens = Agreeing("雨が降る");
    const float score = omitted ? -7.0f : -2.0f;
    tokens[2] = Token("降", score, {{"ふ", -.1f}, {"降", score}});
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    fixer.OnConverted({"雨がふる", true, false});
    fixer.SupplyFocus({}, 1, {{"雨が", "飴が"}, {"ふる", "降る"}});
    tokens = Agreeing("雨がふる");
    tokens[0] = Token("雨", -.5, {{"飴", -.4}, {"雨", -.5}});
    tokens[2] = Token("ふ", -.5, {{"降", -.4}, {"ふ", -.5}});
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.stop(), Stop::kPassed);
    const std::vector<std::string> keys{"あめが", "ふる"};
    fixer.StartFocus(fixer.sentence(), true, keys, FocusContext::kStandalone,
                     keys);
    const auto choices = fixer.StartRerank();
    // An original path omitted by the 100:1 rule must not reappear as a
    // strict edit, even if its spelling is locally supported.
    std::vector<std::string> expected{"雨がふる"};
    if (!omitted) expected.push_back("雨が降る");
    const size_t strict = expected.size();
    expected.push_back("飴がふる");
    ASSERT_EQ(choices, expected);
    EXPECT_EQ(fixer.FirstStrictChoice(), strict);
    fixer.FinishRerank(winner);
    EXPECT_EQ(fixer.WinnerReplay() == SegmentReplay::kShortPair,
              winner == strict);
    if (winner == 0) {
      EXPECT_TRUE(fixer.FocusWinner().empty());
    } else {
      EXPECT_EQ(fixer.FocusWinner(), choices[winner]);
      EXPECT_EQ(fixer.FocusSource(), winner == strict ? 1 : 0);
    }
  }
}

TEST(ZenzVerifyFixerTest, RerankUsesOnlyRetainedFilteredDictionaryPaths) {
  EXPECT_TRUE(RerankExample(false).StartRerank().empty());
  EXPECT_TRUE(RerankExample(true, false).StartRerank().empty());
  auto fixer = RerankExample(true);
  EXPECT_EQ(fixer.StartRerank(),
            (std::vector<std::string>{"朝の飴を", "朝の雨を", "朝の天を"}));
  EXPECT_TRUE(fixer.FocusTarget().empty());
  EXPECT_FALSE(fixer.HasReusableFocusScore());
  EXPECT_TRUE(fixer.StartRerank().empty());
  fixer.FinishRerank(2);
  EXPECT_FALSE(fixer.focusing());
  EXPECT_EQ(fixer.FocusSource(), 0);
  EXPECT_EQ(fixer.sentence(), "朝の飴を");
  ASSERT_EQ(fixer.FocusChanges().size(), 1);
  EXPECT_EQ(fixer.FocusChanges().front().first, 2);
  EXPECT_EQ(fixer.FocusChanges().front().second, "天を");
  fixer.UseFocusWinner();
  EXPECT_EQ(fixer.sentence(), "朝の天を");
}

TEST(ZenzVerifyFixerTest, RerankCancellationInvalidIndexAndNoChangeAreFinal) {
  for (int reply : {-1, 0, 3, 255}) {
    auto fixer = RerankExample(true);
    ASSERT_FALSE(fixer.StartRerank().empty());
    if (reply < 0)
      fixer.AbortFocus();
    else
      fixer.FinishRerank(reply);
    fixer.FinishRerank(2);
    EXPECT_TRUE(fixer.FocusWinner().empty());
    EXPECT_TRUE(fixer.StartRerank().empty());
    EXPECT_EQ(fixer.sentence(), "朝の飴を");
  }
}

TEST(ZenzVerifyFixerTest, RerankRestoresOnlyOriginalKanaFromGeneratedAscii) {
  const auto check = [](const std::string& original, const std::string& revised,
                        bool restore) {
    SCOPED_TRACE(revised);
    const std::string first = original + "の話";
    const std::string next = revised + "の話";
    ZenzVerifyFixer fixer(first, 1.0f);
    fixer.SupplyFocus({}, 0, {{original}, {"の話"}});
    auto tokens = Agreeing(first);
    const auto lead = tokens[0].bytes;
    tokens[0] = Token(lead, -3, {{revised.substr(0, 1), -0.1f}, {lead, -3}});
    fixer.OnVerified(tokens);
    if (fixer.NextStep().kind == Kind::kVerify) {
      fixer.OnVerified(
          std::vector<ZenzTokenInfo>{Token("3", -0.1f, {{"3", -0.1f}}),
                                     Token("", -0.1f, {{"枚", -0.1f}})});
    }
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    fixer.SupplyFocus({}, 1, {{revised}, {"の話"}});
    fixer.OnConverted({next, true, false});
    fixer.OnVerified(Agreeing(next));
    fixer.StartFocus(fixer.sentence(), true);
    const auto choices = fixer.StartRerank();
    if (!restore) {
      EXPECT_TRUE(choices.empty());
      return;
    }
    EXPECT_EQ(choices, (std::vector<std::string>{next, first}));
    EXPECT_EQ(fixer.FirstStrictChoice(), 2);
    fixer.FinishRerank(1);
    EXPECT_EQ(fixer.FocusSource(), 0);
    EXPECT_TRUE(fixer.FocusChanges().empty());
    EXPECT_EQ(fixer.FocusWinner(), first);
  };
  check("ペン", "pen", true);
  check("ペン", "PEN", false);
  check("ペン", "pen2", false);
  check("さんまい", "3枚", false);
  check("さんまい", "3", false);
  check("さんまい", "3月分", false);
  check("三枚", "3枚", false);
}

TEST(ZenzVerifyFixerTest, RerankChecksGeneratedCounterAcrossKanaBoundary) {
  const auto check = [](const std::string& prefix, const std::string& kana,
                        const std::string& counter, bool restore) {
    SCOPED_TRACE(counter);
    const std::string initial = prefix + "に" + kana + "の予定";
    const std::string answer = prefix + "2" + counter + "の予定";
    ZenzVerifyFixer fixer(initial, 1.0f);
    fixer.SupplyFocus({}, 0, {{prefix + "に"}, {kana + "の"}, {"予定"}});
    auto tokens = Agreeing(initial);
    tokens[Agreeing(prefix).size() - 1] =
        Token("に", -3, {{"2", -0.1f}, {"に", -3}});
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.NextStep().kind, Kind::kVerify);
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token(prefix + "2", -0.1f, {}), Token("", -0.1f, {{counter, -0.1f}})});
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    fixer.SupplyFocus({}, 1, {{prefix}, {"2"}, {counter + "の"}, {"予定"}});
    fixer.OnConverted({answer, true, false});
    fixer.OnVerified(Agreeing(answer));
    fixer.StartFocus(fixer.sentence(), true);
    const auto choices = fixer.StartRerank();
    if (!restore) {
      EXPECT_TRUE(choices.empty());
      return;
    }
    EXPECT_EQ(choices, (std::vector<std::string>{answer, initial}));
    EXPECT_EQ(fixer.FirstStrictChoice(), 2);
  };
  check("ため", "ほん", "本", true);
  check("週", "ほん", "本", false);
  check("ため", "かい", "回", false);
  check("ため", "がつ", "月", false);
  check("ため", "まい", "枚", false);
}

TEST(ZenzVerifyFixerTest, RerankRestoresOnlyOriginalOnShortPath) {
  ZenzVerifyFixer fixer("雨です", 1.0f);
  ZenzVerifyFixer::Groups groups{{"雨", "天"}, {"です"}};
  fixer.SupplyFocus({}, 0, groups);
  auto tokens = Agreeing("雨です");
  tokens[0] = Token("雨", -3, {{"飴", -0.1f}, {"雨", -3}});
  fixer.OnVerified(tokens);
  ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
  fixer.SupplyFocus({}, 1, {{"飴"}, {"です"}});
  fixer.OnConverted({"飴です", true, false});
  fixer.OnVerified(Agreeing("飴です"));
  fixer.StartFocus(fixer.sentence(), true);
  EXPECT_EQ(fixer.StartRerank(),
            (std::vector<std::string>{"飴です", "雨です"}));
  fixer.FinishRerank(1);
  EXPECT_TRUE(fixer.FocusChanges().empty());
  EXPECT_EQ(fixer.FocusSource(), 0);
}

TEST(ZenzVerifyFixerTest, RerankLocalOptionsKeepDictionaryRanks) {
  const auto dates = ZenzVerifyFixer::InitialAlternatives(
      {{"会社は"}, {"3月"}, {"5"}, {"課", "日", ""}}, "会社は3月5課",
      "会社は3月5か");
  ASSERT_EQ(dates.size(), 3);
  EXPECT_EQ(dates[2].text, "会社は3月5日");
  ASSERT_EQ(dates[2].changed.size(), 1);
  EXPECT_EQ(dates[2].changed.front().first, 3);
}

TEST(ZenzVerifyFixerTest, RerankSkipsStronglyDisfavoredShortRestoration) {
  ZenzVerifyFixer fixer("雨です", 1.0f);
  fixer.SupplyFocus({}, 0, {{"雨"}, {"です"}});
  auto tokens = Agreeing("雨です");
  tokens[0] = Token("雨", -6, {{"飴", -0.1f}, {"雨", -6}});
  fixer.OnVerified(tokens);
  ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
  fixer.SupplyFocus({}, 1, {{"飴"}, {"です"}});
  fixer.OnConverted({"飴です", true, false});
  fixer.OnVerified(Agreeing("飴です"));
  fixer.StartFocus(fixer.sentence(), true);
  EXPECT_TRUE(fixer.StartRerank().empty());
}

TEST(ZenzVerifyFixerTest, RerankSeparatesEditsOnlyInTheSafeDirection) {
  for (bool visible : {false, true}) {
    ZenzVerifyFixer fixer("雨の町にあとが", 1.0f);
    ZenzVerifyFixer::Groups first{
        {"雨の", "飴の"}, {"町に"}, {"あとが", visible ? "跡が" : ""}};
    fixer.SupplyFocus({}, 0, first);
    auto tokens = Agreeing("雨の町にあとが");
    tokens[0] = Token("雨", -4, {{"飴", -0.1f}, {"雨", -4}});
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    ZenzVerifyFixer::Groups last{{"飴の"}, {"町に"}, {"跡が"}};
    fixer.SupplyFocus(last, 1, last);
    fixer.OnConverted({"飴の町に跡が", true, false});
    fixer.OnVerified(Agreeing("飴の町に跡が"));
    ASSERT_EQ(fixer.VerifiedSource(), 1);
    fixer.StartFocus(fixer.sentence(), true);
    if (!visible) {
      EXPECT_TRUE(fixer.StartRerank().empty());
      continue;
    }
    EXPECT_EQ(fixer.StartRerank(),
              (std::vector<std::string>{"飴の町に跡が", "雨の町に跡が"}));
    ASSERT_NE(fixer.InitialReplayCandidate(), nullptr);
    EXPECT_EQ(fixer.InitialReplayCandidate()->text, "雨の町に跡が");
    const auto changes = fixer.InitialReplayCandidate()->changed;
    fixer.FinishRerank(1);
    EXPECT_EQ(fixer.InitialReplayCandidate(), nullptr);
    EXPECT_EQ(fixer.FocusSource(), 0);
    EXPECT_EQ(fixer.FocusChanges(), changes);
    ASSERT_EQ(fixer.FocusChanges().size(), 1);
    EXPECT_EQ(fixer.FocusChanges()[0].first, 2);
  }
}

TEST(ZenzVerifyFixerTest, RerankKeepsThePathOfEachMixedChoice) {
  for (size_t winner : {0, 1, 2}) {
    ZenzVerifyFixer fixer("雨の町を", 1.0f);
    ZenzVerifyFixer::Groups first{{"雨の"}, {"町を"}};
    fixer.SupplyFocus({}, 0, first);
    auto tokens = Agreeing("雨の町を");
    tokens[0] =
        Token("雨", winner == 0 ? -10 : -3, {{"飴", -0.1f}, {"雨", -3}});
    fixer.OnVerified(tokens);
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    ZenzVerifyFixer::Groups last{{"飴"}, {"の"}, {"町を", "街を"}};
    fixer.SupplyFocus(last, 1, last);
    fixer.OnConverted({"飴の町を", true, false});
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("飴", -0.1f, {}), Token("の町", -0.5f, {{"の街", -0.8f}}),
        Token("を", -0.1f, {}), End()});
    fixer.StartFocus(fixer.sentence(), true);
    if (winner == 0) {
      // A large score lead rules out restoring the original two segments.
      // The only challenger uses the revised three-segment path.
      EXPECT_FALSE(fixer.StrictReplayChoice());
      ASSERT_EQ(fixer.StartRerank(),
                (std::vector<std::string>{"飴の町を", "飴の街を"}));
      const auto choice = fixer.StrictReplayChoice();
      ASSERT_TRUE(choice);
      EXPECT_EQ(choice->source, 1);
      EXPECT_EQ(choice->candidate.text, "飴の街を");
      const auto changes = choice->candidate.changed;
      fixer.FinishRerank(1);
      EXPECT_FALSE(fixer.StrictReplayChoice());
      EXPECT_EQ(fixer.FocusSource(), 1);
      EXPECT_EQ(fixer.FocusChanges(), changes);
      continue;
    }
    EXPECT_EQ(fixer.StartRerank(),
              (std::vector<std::string>{"飴の町を", "雨の町を", "飴の街を"}));
    EXPECT_EQ(fixer.FirstStrictChoice(), 2);
    EXPECT_EQ(fixer.InitialReplayCandidate(), nullptr);
    EXPECT_FALSE(fixer.StrictReplayChoice());
    fixer.FinishRerank(winner);
    EXPECT_EQ(fixer.FocusSource(), winner - 1);
    EXPECT_EQ(fixer.FocusChanges().size(), winner - 1);
  }
}

TEST(ZenzVerifyFixerTest, RerankSkipsOnlyTheAlreadyRejectedFullSentence) {
  for (bool enabled : {false, true}) {
    SCOPED_TRACE(enabled);
    ZenzVerifyFixer fixer("その橋です", 1, {}, false);
    ZenzVerifyFixer::Groups groups{{"その"}, {"橋", "箸", "端"}, {"です"}};
    fixer.SupplyFocus(groups, 0, groups);
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("その", 0, {}),
        Token("橋", -5, {{"箸", -1}, {"端", -2}, {"橋", -5}}),
        Token("です", 0, {}), End(0)});
    ASSERT_EQ(fixer.NextStep().kind, Kind::kConvert);
    fixer.OnConverted({"その箸です", true, false});
    fixer.OnVerified(
        std::vector<ZenzTokenInfo>{Token("その箸です", -6, {}), End(0)});
    ASSERT_EQ(fixer.stop(), Stop::kScoreWorse);
    fixer.StartFocus(fixer.sentence(), enabled);
    EXPECT_EQ(fixer.FocusTarget(), enabled ? "その端です" : "その箸です");
    EXPECT_EQ(fixer.FocusScored(), 0);
    EXPECT_TRUE(fixer.FocusWinner().empty());
  }
}

TEST(ZenzVerifyFixerTest, RerankDistinguishesLexicalKanjiFromNumbers) {
  for (const auto& word : std::vector<std::string>{"四方", "４方", "4方",
                                                   "四十", "四", "四六方"}) {
    SCOPED_TRACE(word);
    ZenzVerifyFixer fixer("司法の話", 1.0f);
    ZenzVerifyFixer::Groups groups{{"司法", word}, {"の"}, {"話"}};
    fixer.SupplyFocus(groups, 0, groups);
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token("司法", -0.5f, {{"司法", -0.5f}, {word, -0.8f}}),
        Token("の話", -0.1f, {}), End()});
    fixer.StartFocus(fixer.sentence(), true);
    EXPECT_EQ(fixer.StartRerank().size(), word == "四方" ? 2 : 0);
  }
}

TEST(ZenzVerifyFixerTest, RerankDoesNotExtendNumbersAcrossSegments) {
  for (const auto& number : std::vector<std::string>{"3", "３", "三"}) {
    SCOPED_TRACE(number);
    ZenzVerifyFixer fixer(number + "司法の話", 1.0f);
    ZenzVerifyFixer::Groups groups{{number}, {"司法", "四方"}, {"の話"}};
    fixer.SupplyFocus(groups, 0, groups);
    fixer.OnVerified(std::vector<ZenzTokenInfo>{
        Token(number == "三" ? "三" : "3", -0.1f, {}),
        Token("司法", -0.5f, {{"司法", -0.5f}, {"四方", -0.8f}}),
        Token("の話", -0.1f, {}), End()});
    fixer.StartFocus(fixer.sentence(), true);
    EXPECT_TRUE(fixer.StartRerank().empty());
  }
}

TEST(ZenzVerifyFixerTest, RerankCloseAlternativesPreserveNumbersAndLetters) {
  for (const auto& word : std::vector<std::string>{"雨", "3", "A"}) {
    ZenzVerifyFixer fixer("朝の" + word + "を", 1.0f);
    ZenzVerifyFixer::Groups groups{{"朝"}, {"の"}, {word + "を", "飴を"}};
    fixer.SupplyFocus(groups, 0, groups);
    auto tokens = Agreeing("朝の" + word + "を");
    tokens[2] = Token(word, -0.5f, {{word, -0.5f}, {"飴", -1.0f}});
    fixer.OnVerified(tokens);
    fixer.StartFocus(fixer.sentence(), true);
    EXPECT_EQ(fixer.StartRerank().size(), word == "雨" ? 2 : 0);
  }
}

}  // namespace
}  // namespace mozc::session
