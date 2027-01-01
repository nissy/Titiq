#include "session/zenz_confidence_gate.h"

#include "testing/gunit.h"

namespace mozc::session {
namespace {

TEST(ZenzConfidenceGateTest, NeedsMoreForShortReadingWithoutContext) {
  EXPECT_EQ(ZenzConfidenceMarginFor("うつだ", false),
            kZenzConfidenceMarginShortWithoutContext);
  EXPECT_EQ(ZenzConfidenceMarginFor("うつだ", true), kZenzConfidenceMargin);
  EXPECT_EQ(ZenzConfidenceMarginFor("きょうはいいてんきです", false),
            kZenzConfidenceMargin);
  EXPECT_EQ(ZenzConfidenceMarginFor("かんりめいがら", false),
            kZenzConfidenceMarginShortWithoutContext);
}

TEST(ZenzConfidenceGateTest, KanjiPairRequiresBothCharactersToBeKanji) {
  EXPECT_TRUE(IsZenzKanjiPair("機会"));
  EXPECT_FALSE(IsZenzKanjiPair("機に"));
  EXPECT_FALSE(IsZenzKanjiPair("お茶"));
}

TEST(ZenzConfidenceGateTest, ContextOnlyLowersTheMarginForShortKanjiWords) {
  EXPECT_EQ(ZenzConfidenceMarginFor("しょうがい", true, "障害"), 0.5f);
  EXPECT_EQ(ZenzConfidenceMarginFor("しょうがい", false, "障害"),
            kZenzConfidenceMarginShortWithoutContext);
  EXPECT_EQ(ZenzConfidenceMarginFor("しょうがい", true, "しょうがい"),
            kZenzConfidenceMargin);
  EXPECT_EQ(ZenzConfidenceMarginFor("こうかいし", true, "公開し"),
            kZenzConfidenceMargin);
  EXPECT_EQ(ZenzConfidenceMarginFor("かみ", true, "紙"), kZenzConfidenceMargin);
  EXPECT_EQ(ZenzConfidenceMarginFor("こうしょうにん", true, "公証人"),
            kZenzConfidenceMargin);
  EXPECT_EQ(ZenzConfidenceMarginFor("きょうそうじょう", true, "競争"), 0.5f);
  EXPECT_EQ(ZenzConfidenceMarginFor("しょうがいしゃよう", true, "障害"),
            kZenzConfidenceMargin);
}

}  // namespace
}  // namespace mozc::session
