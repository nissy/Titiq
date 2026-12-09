#include "session/zenz_confidence_gate.h"

#include <optional>
#include <string>
#include <vector>

#include "testing/gunit.h"
#include "zenz/zenz_token_info.h"

namespace mozc::session {
namespace {

using zenz::ZenzTokenInfo;

ZenzTokenInfo Token(std::string bytes, float logprob,
                    std::vector<zenz::ZenzTokenAlternative> top) {
  ZenzTokenInfo token;
  token.bytes = std::move(bytes);
  token.logprob = logprob;
  token.top = std::move(top);
  return token;
}

ZenzTokenInfo End() { return Token("", -0.001f, {{"", -0.001f}}); }

TEST(ZenzConfidenceGateTest, MeasuresMozcCandidateAtFirstDifference) {
  // 鬱だ (Mozc) and うつだ (Zenz) part at the first character.
  const std::vector<ZenzTokenInfo> tokens = {
      Token("う", -0.59f, {{"う", -0.59f}, {"鬱", -1.75f}, {"ウ", -2.17f}}),
      Token("つ", -0.001f, {{"つ", -0.001f}}),
      Token("だ", -0.001f, {{"だ", -0.001f}}), End()};
  const std::optional<ZenzDivergence> divergence =
      MeasureZenzDivergence(tokens, "うつだ", "鬱だ");
  ASSERT_TRUE(divergence.has_value());
  EXPECT_EQ(divergence->mozc_offset, 0);
  EXPECT_TRUE(divergence->mozc_seen);
  EXPECT_NEAR(divergence->margin, 1.16f, 1e-4);
}

TEST(ZenzConfidenceGateTest, FollowsCommonPrefix) {
  // 機関設計 (Mozc) and 基幹設計 (Zenz): multi-character tokens.
  const std::vector<ZenzTokenInfo> tokens = {
      Token("設計", -0.1f, {{"設計", -0.1f}}),
      Token("の", -0.2f, {{"の", -0.2f}, {"は", -0.9f}}), End()};
  const std::optional<ZenzDivergence> divergence =
      MeasureZenzDivergence(tokens, "設計の", "設計は");
  ASSERT_TRUE(divergence.has_value());
  EXPECT_EQ(divergence->mozc_offset, std::string("設計").size());
  EXPECT_NEAR(divergence->margin, 0.7f, 1e-4);
}

TEST(ZenzConfidenceGateTest, TakesBestTokenThatContinuesMozc) {
  // Both "管" and "管理" continue Mozc's 管理; the likelier one counts.
  const std::vector<ZenzTokenInfo> tokens = {
      Token("監", -0.3f, {{"監", -0.3f}, {"管", -2.0f}, {"管理", -1.5f}}),
      End()};
  const std::optional<ZenzDivergence> divergence =
      MeasureZenzDivergence(tokens, "監", "管理");
  ASSERT_TRUE(divergence.has_value());
  EXPECT_NEAR(divergence->margin, 1.2f, 1e-4);
}

TEST(ZenzConfidenceGateTest, BoundsUnseenMozcCandidate) {
  const std::vector<ZenzTokenInfo> tokens = {
      Token("ジ", -0.77f, {{"ジ", -0.77f}, {"じ", -1.13f}, {"十", -2.34f}}),
      End()};
  const std::optional<ZenzDivergence> divergence =
      MeasureZenzDivergence(tokens, "ジ", "実店舗");
  ASSERT_TRUE(divergence.has_value());
  EXPECT_FALSE(divergence->mozc_seen);
  EXPECT_NEAR(divergence->margin, 1.57f, 1e-4);
}

TEST(ZenzConfidenceGateTest, ComparesEndOfText) {
  // Zenz stops where Mozc goes on.
  const std::vector<ZenzTokenInfo> shorter = {
      Token("雨", -0.01f, {{"雨", -0.01f}}),
      Token("", -0.2f, {{"", -0.2f}, {"だ", -1.4f}})};
  std::optional<ZenzDivergence> divergence =
      MeasureZenzDivergence(shorter, "雨", "雨だ");
  ASSERT_TRUE(divergence.has_value());
  EXPECT_NEAR(divergence->margin, 1.2f, 1e-4);

  // Zenz goes on where Mozc stops; a control character also ends the text.
  const std::vector<ZenzTokenInfo> longer = {
      Token("雨", -0.01f, {{"雨", -0.01f}}),
      Token("だ", -0.4f, {{"だ", -0.4f}, {"\xEE\xB8\x80", -0.6f}})};
  divergence = MeasureZenzDivergence(longer, "雨だ", "雨");
  ASSERT_TRUE(divergence.has_value());
  EXPECT_NEAR(divergence->margin, 0.2f, 1e-4);
}

TEST(ZenzConfidenceGateTest, NothingToMeasure) {
  // The same text.
  EXPECT_FALSE(MeasureZenzDivergence(
                   {Token("雨", -0.01f, {{"雨", -0.01f}}), End()}, "雨", "雨")
                   .has_value());
  // The tokens end before the texts differ.
  EXPECT_FALSE(
      MeasureZenzDivergence({Token("雨", -0.01f, {{"雨", -0.01f}})}, "雨",
                            "雨だ")
          .has_value());
  // No candidates at the position.
  EXPECT_FALSE(
      MeasureZenzDivergence({Token("飴", -0.01f, {})}, "飴", "雨").has_value());
  EXPECT_FALSE(MeasureZenzDivergence({}, "", "雨").has_value());
}

TEST(ZenzConfidenceGateTest, NeedsTokensThatSpellTheText) {
  const std::vector<ZenzTokenInfo> tokens = {
      Token("う", -0.59f, {{"う", -0.59f}, {"鬱", -1.75f}}),
      Token("つ", -0.001f, {{"つ", -0.001f}}), End()};
  EXPECT_TRUE(MeasureZenzDivergence(tokens, "うつ", "鬱").has_value());
  // The text was trimmed or repaired after generation.
  EXPECT_FALSE(MeasureZenzDivergence(tokens, "うつだ", "鬱").has_value());
  EXPECT_FALSE(MeasureZenzDivergence(tokens, "う", "鬱").has_value());
  // Half a character held back: the first token has no bytes of its own.
  const std::vector<ZenzTokenInfo> held = {
      Token("", -0.3f, {{"", -0.3f}, {"鬱", -1.75f}}),
      Token("うつ", -0.001f, {{"うつ", -0.001f}}), End()};
  EXPECT_FALSE(MeasureZenzDivergence(held, "うつ", "鬱").has_value());
}

TEST(ZenzConfidenceGateTest, NeedsMoreForShortReadingWithoutContext) {
  EXPECT_EQ(ZenzConfidenceMarginFor("うつだ", false),
            kZenzConfidenceMarginShortWithoutContext);
  EXPECT_EQ(ZenzConfidenceMarginFor("うつだ", true), kZenzConfidenceMargin);
  EXPECT_EQ(ZenzConfidenceMarginFor("きょうはいいてんきです", false),
            kZenzConfidenceMargin);
  EXPECT_EQ(ZenzConfidenceMarginFor("かんりめいがら", false),
            kZenzConfidenceMarginShortWithoutContext);
}

}  // namespace
}  // namespace mozc::session
