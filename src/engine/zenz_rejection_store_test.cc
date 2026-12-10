// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "engine/zenz_rejection_store.h"

#include <string>
#include <vector>

#include "absl/status/statusor.h"
#include "base/file/temp_dir.h"
#include "base/file_util.h"
#include "testing/gunit.h"

namespace mozc::engine {
namespace {

// key/value of a segment; the content word is what comes before '|' when
// there is one (かた|が, 方|が).
ZenzSegment Seg(const std::string& key, const std::string& value) {
  ZenzSegment s;
  const size_t k = key.find('|'), v = value.find('|');
  s.key = key.substr(0, k) + (k == std::string::npos ? "" : key.substr(k + 1));
  s.value =
      value.substr(0, v) + (v == std::string::npos ? "" : value.substr(v + 1));
  s.content_key = key.substr(0, k);
  s.content_value = value.substr(0, v);
  return s;
}

TEST(ZenzChangesBetweenTest, ContentWord) {
  // 方がこる → 肩がこる and 方はこる → 肩はこる are the same change.
  const std::vector<ZenzChange> want = {{"かた", "方", "肩"}};
  EXPECT_EQ(ZenzChangesBetween({Seg("かた|が", "方|が"), Seg("こる", "こる")},
                               {Seg("かた|が", "肩|が"), Seg("こる", "こる")}),
            want);
  EXPECT_EQ(ZenzChangesBetween({Seg("かた|は", "方|は"), Seg("こる", "こる")},
                               {Seg("かた|は", "肩|は"), Seg("こる", "こる")}),
            want);
}

TEST(ZenzChangesBetweenTest, SplitOfOneSide) {
  // Mozc has 方が as one word, Zenz's conversion 肩 + が.
  EXPECT_EQ(ZenzChangesBetween({Seg("かたが", "方が")},
                               {Seg("かた|が", "肩|が")}),
            (std::vector<ZenzChange>{{"かた", "方", "肩"}}));
  // Neither side splits: the whole segment.
  EXPECT_EQ(ZenzChangesBetween({Seg("かたが", "方が")},
                               {Seg("かたが", "肩が")}),
            (std::vector<ZenzChange>{{"かたが", "方が", "肩が"}}));
}

TEST(ZenzChangesBetweenTest, OtherReadingIsAnotherChange) {
  // 方 read ほう is not 方 read かた.
  EXPECT_EQ(ZenzChangesBetween({Seg("ほう|が", "方|が")},
                               {Seg("ほう|が", "法|が")}),
            (std::vector<ZenzChange>{{"ほう", "方", "法"}}));
}

TEST(ZenzChangesBetweenTest, OnlyWhatFollowsTheContentWord) {
  // The whole segment: 今日は → 今日が says nothing of other words' は.
  EXPECT_EQ(ZenzChangesBetween({Seg("きょう|は", "今日|は")},
                               {Seg("きょう|が", "今日|が")}),
            (std::vector<ZenzChange>{{"きょうは", "今日は", "今日が"}}));
}

TEST(ZenzChangesBetweenTest, SplitDifferently) {
  // One segment against two: the change covers their reading.
  EXPECT_EQ(
      ZenzChangesBetween({Seg("きしゃ|が", "記者|が"), Seg("きた", "来た")},
                         {Seg("きしゃ", "汽車"), Seg("が", "が"),
                          Seg("きた", "来た")}),
      (std::vector<ZenzChange>{{"きしゃが", "記者が", "汽車が"}}));
}

TEST(ZenzChangesBetweenTest, SeveralAndNone) {
  EXPECT_EQ(ZenzChangesBetween({Seg("はし|を", "橋|を"), Seg("わたる", "渡る"),
                                Seg("かた|が", "方|が")},
                               {Seg("はし|を", "箸|を"), Seg("わたる", "渡る"),
                                Seg("かた|が", "肩|が")}),
            (std::vector<ZenzChange>{{"はし", "橋", "箸"},
                                     {"かた", "方", "肩"}}));
  EXPECT_TRUE(ZenzChangesBetween({Seg("きょう|は", "今日|は")},
                                 {Seg("きょう|は", "今日|は")})
                  .empty());
}

std::string NewPath(const TempDirectory& dir) {
  return FileUtil::JoinPath(dir.path(), "r.tsv");
}

TEST(ZenzRejectionStoreTest, AddRemoveAndKeepOnDisk) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  const std::string path = NewPath(*made);
  const ZenzChange kata{"かた", "方", "肩"};
  const ZenzChange hashi{"はし", "橋", "箸"};
  {
    ZenzRejectionStore store(path);
    EXPECT_FALSE(store.Contains(kata));
    EXPECT_EQ(store.Add({kata}), std::vector<ZenzChange>{kata});
    EXPECT_TRUE(store.Add({kata}).empty());
    EXPECT_TRUE(store.Contains(kata));
    // Not another reading, nor another word in its place.
    EXPECT_FALSE(store.Contains({"ほう", "方", "肩"}));
    store.Add({hashi});
    EXPECT_FALSE(store.Contains({"はし", "橋", "端"}));
  }
  {
    // Taken back with the same key, from the file.
    ZenzRejectionStore store(path);
    EXPECT_TRUE(store.ContainsAny({{"x", "y", "z"}, hashi}));
    EXPECT_EQ(store.Remove({hashi, {"x", "y", "z"}}),
              std::vector<ZenzChange>{hashi});
    EXPECT_FALSE(store.Contains(hashi));
    store.Clear();
    EXPECT_FALSE(store.Contains(kata));
  }
  EXPECT_FALSE(ZenzRejectionStore(path).Contains(kata));
  EXPECT_FALSE(FileUtil::FileExists(path).ok());
}

TEST(ZenzRejectionStoreTest, WritesOnlyWhenItChanges) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  const std::string path = NewPath(*made);
  ZenzRejectionStore store(path);
  store.Add({{"かた", "方", "肩"}});
  ASSERT_TRUE(FileUtil::FileExists(path).ok());
  // The same change again, already the newest: the file is not written.
  ASSERT_TRUE(FileUtil::SetContents(path, "かた\t方\t肩\nmark\n").ok());
  store.Add({{"かた", "方", "肩"}});
  EXPECT_EQ(*FileUtil::GetContents(path), "かた\t方\t肩\nmark\n");
  // A new one is.
  store.Add({{"はし", "橋", "箸"}});
  EXPECT_EQ(*FileUtil::GetContents(path), "かた\t方\t肩\nはし\t橋\t箸\n");
}

TEST(ZenzRejectionStoreTest, PassesOverRowsOfTheEarlierForm) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  const std::string path = NewPath(*made);
  // Written by the build before readings were kept: Mozc's and Zenz's words.
  ASSERT_TRUE(
      FileUtil::SetContents(path, "方\t肩\n橋\t箸\nかた\t方\t肩\n").ok());
  ZenzRejectionStore store(path);
  EXPECT_FALSE(store.Contains({"方", "肩", ""}));
  EXPECT_TRUE(store.Contains({"かた", "方", "肩"}));
  store.Add({{"はし", "橋", "箸"}});
  EXPECT_EQ(*FileUtil::GetContents(path), "かた\t方\t肩\nはし\t橋\t箸\n");
}

TEST(ZenzRejectionStoreTest, DropsTheOldestPastTheLimit) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  ZenzRejectionStore store(NewPath(*made));
  for (size_t i = 0; i <= ZenzRejectionStore::kMaxEntries; ++i) {
    store.Add({{"a" + std::to_string(i), "b", "c"}});
  }
  EXPECT_FALSE(store.Contains({"a0", "b", "c"}));
  EXPECT_TRUE(store.Contains({"a1", "b", "c"}));
  // Turning one down again makes it the newest.
  store.Add({{"a1", "b", "c"}});
  store.Add({{"new", "b", "c"}});
  EXPECT_TRUE(store.Contains({"a1", "b", "c"}));
  EXPECT_FALSE(store.Contains({"a2", "b", "c"}));
}

}  // namespace
}  // namespace mozc::engine
