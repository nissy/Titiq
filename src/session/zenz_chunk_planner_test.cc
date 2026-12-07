// Copyright 2026, Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/zenz_chunk_planner.h"

#include <string>
#include <vector>

#include "session/zenz_segment_projection.h"
#include "testing/gmock.h"
#include "testing/gunit.h"

namespace mozc {
namespace session {
namespace {

using ::testing::ElementsAre;
using ::testing::IsEmpty;

std::vector<ZenzBaselineSegment> Segments(
    const std::vector<std::string>& keys) {
  std::vector<ZenzBaselineSegment> segments;
  for (const std::string& key : keys) {
    segments.push_back({key, key});
  }
  return segments;
}

TEST(ZenzChunkPlannerTest, ShortReadingIsNotSplit) {
  EXPECT_THAT(PlanZenzReadingChunks(Segments({"きょうは", "はれです"}),
                                    "きょうははれです", 8),
              IsEmpty());
}

TEST(ZenzChunkPlannerTest, SplitsAtSegmentBoundaries) {
  // 4 + 3 fit in 8 characters; the next segment starts a new chunk.
  EXPECT_THAT(
      PlanZenzReadingChunks(
          Segments({"きょうは", "がっこう", "にいって", "べんきょうした"}),
          "きょうはがっこうにいってべんきょうした", 8),
      ElementsAre("きょうはがっこう", "にいって", "べんきょうした"));
}

TEST(ZenzChunkPlannerTest, ChunksJoinToTheReading) {
  const std::vector<std::string> keys = {"あいう", "えお", "かきくけ", "こ",
                                         "さしすせそ", "た"};
  std::string key;
  for (const std::string& k : keys) {
    key += k;
  }
  const std::vector<std::string> chunks =
      PlanZenzReadingChunks(Segments(keys), key, 5);
  ASSERT_FALSE(chunks.empty());
  std::string joined;
  for (const std::string& chunk : chunks) {
    EXPECT_LE(chunk.size(), std::string("あいうえお").size());
    joined += chunk;
  }
  EXPECT_EQ(joined, key);
}

TEST(ZenzChunkPlannerTest, SegmentLongerThanAChunkIsNotSplit) {
  EXPECT_THAT(PlanZenzReadingChunks(Segments({"あい", "うえおかきくけこ"}),
                                    "あいうえおかきくけこ", 4),
              IsEmpty());
}

TEST(ZenzChunkPlannerTest, SegmentsThatDoNotMatchTheReadingAreNotUsed) {
  EXPECT_THAT(PlanZenzReadingChunks(Segments({"あいう", "えお"}),
                                    "あいうえおか", 3),
              IsEmpty());
  EXPECT_THAT(PlanZenzReadingChunks({}, "あいうえおか", 3), IsEmpty());
  EXPECT_THAT(PlanZenzReadingChunks(Segments({"あいう", "", "えおか"}),
                                    "あいうえおか", 3),
              IsEmpty());
}

TEST(ZenzChunkPlannerTest, LeftContextKeepsTheLastCharacters) {
  EXPECT_EQ(BuildZenzChunkLeftContext("昨日は", "学校に", 24), "昨日は学校に");
  EXPECT_EQ(BuildZenzChunkLeftContext("昨日は", "学校に", 4), "は学校に");
  EXPECT_EQ(BuildZenzChunkLeftContext("昨日は", "学校に", 2), "校に");
  EXPECT_EQ(BuildZenzChunkLeftContext("", "", 4), "");
  EXPECT_EQ(BuildZenzChunkLeftContext("昨日は", "学校に", 0), "");
}

}  // namespace
}  // namespace session
}  // namespace mozc
