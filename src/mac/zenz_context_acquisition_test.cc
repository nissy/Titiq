// Copyright 2026
// Licensed under the same terms as Mozc.

#include "mac/zenz_context_acquisition.h"

#include <optional>

#include "testing/gunit.h"

namespace mozc::mac {
namespace {

TEST(ZenzContextAcquisitionTest, ZeroRequestProducesEmptyNativeRange) {
  const std::optional<ZenzContextNativeRange> range =
      GetZenzPrecedingNativeRange(100, 50, 0, 0);

  ASSERT_TRUE(range.has_value());
  EXPECT_EQ(range->location, 50);
  EXPECT_EQ(range->length, 0);
}

TEST(ZenzContextAcquisitionTest, UsesUtf16Budget) {
  const std::optional<ZenzContextNativeRange> range =
      GetZenzPrecedingNativeRange(100, 50, 0, 24);

  ASSERT_TRUE(range.has_value());
  EXPECT_EQ(range->location, 1);
  EXPECT_EQ(range->length, 49);
}

TEST(ZenzContextAcquisitionTest, ExcludesSelectedText) {
  const std::optional<ZenzContextNativeRange> range =
      GetZenzPrecedingNativeRange(30, 10, 4, 3);

  ASSERT_TRUE(range.has_value());
  EXPECT_EQ(range->location, 3);
  EXPECT_EQ(range->length, 7);
}

TEST(ZenzContextAcquisitionTest, ClampsNativeRangeAtDocumentStart) {
  const std::optional<ZenzContextNativeRange> range =
      GetZenzPrecedingNativeRange(10, 3, 2, 24);

  ASSERT_TRUE(range.has_value());
  EXPECT_EQ(range->location, 0);
  EXPECT_EQ(range->length, 3);
}

TEST(ZenzContextAcquisitionTest, RequestedBoundaryProducesEmptyNativeRange) {
  const std::optional<ZenzContextNativeRange> range =
      GetZenzPrecedingNativeRange(5, 0, 5, 1);

  ASSERT_TRUE(range.has_value());
  EXPECT_EQ(range->location, 0);
  EXPECT_EQ(range->length, 0);
}

TEST(ZenzContextAcquisitionTest, RejectsInvalidSelectionLocation) {
  EXPECT_FALSE(GetZenzPrecedingNativeRange(10, 11, 0, 1).has_value());
}

TEST(ZenzContextAcquisitionTest, RejectsSelectionPastDocumentEnd) {
  EXPECT_FALSE(GetZenzPrecedingNativeRange(10, 8, 3, 1).has_value());
}

TEST(ZenzContextAcquisitionTest, DefensivelyClampsServerRequestLength) {
  const std::optional<ZenzContextNativeRange> range =
      GetZenzPrecedingNativeRange(1000, 500, 0, 4096);

  ASSERT_TRUE(range.has_value());
  EXPECT_EQ(range->location, 243);
  EXPECT_EQ(range->length, 257);
}

TEST(ZenzContextAcquisitionTest, AddsOneUtf16UnitOfEdgePadding) {
  const std::optional<ZenzContextNativeRange> range =
      GetZenzPrecedingNativeRange(100, 50, 0, 1);

  ASSERT_TRUE(range.has_value());
  EXPECT_EQ(range->location, 47);
  EXPECT_EQ(range->length, 3);
}

TEST(ZenzContextAcquisitionTest, TakesTrailingUnicodeCharacters) {
  constexpr char kText[] =
      "\xE7\x94\xB2\xF0\xA0\xAE\x9F\xE4\xB9\x99\xE4\xB8\x99";
  constexpr char kLastTwo[] = "\xE4\xB9\x99\xE4\xB8\x99";

  EXPECT_EQ(TakeTrailingZenzContextCharacters(kText, 2), kLastTwo);
  EXPECT_EQ(TakeTrailingZenzContextCharacters(kText, 99), kText);
  EXPECT_EQ(TakeTrailingZenzContextCharacters(kText, 0), "");
}

}  // namespace
}  // namespace mozc::mac
