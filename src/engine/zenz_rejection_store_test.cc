// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "engine/zenz_rejection_store.h"

#include <initializer_list>
#include <string>
#include <utility>
#include <vector>

#include "base/file/temp_dir.h"
#include "base/file_util.h"
#include "testing/gunit.h"

namespace mozc::engine {
namespace {

std::vector<ZenzChange> Changes(
    std::initializer_list<std::pair<const char*, const char*>> pairs) {
  std::vector<ZenzChange> changes;
  for (const auto& [mozc, zenz] : pairs) changes.push_back({mozc, zenz});
  return changes;
}

TEST(DiffZenzFixTest, OneWord) {
  EXPECT_EQ(DiffZenzFix("方がこる", "肩がこる"), Changes({{"方", "肩"}}));
}

TEST(DiffZenzFixTest, TakesTheWholeWordItCuts) {
  EXPECT_EQ(DiffZenzFix("真相を追究する", "真相を追求する"),
            Changes({{"追究", "追求"}}));
}

TEST(DiffZenzFixTest, SeveralChanges) {
  EXPECT_EQ(DiffZenzFix("橋を渡る方が", "箸を渡る肩が"),
            Changes({{"橋", "箸"}, {"方", "肩"}}));
}

TEST(DiffZenzFixTest, Unchanged) {
  EXPECT_TRUE(DiffZenzFix("今日は", "今日は").empty());
}

TEST(ZenzRejectionStoreTest, AddRemoveAndKeepOnDisk) {
  absl::StatusOr<TempDirectory> made = TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  const TempDirectory& dir = *made;
  const std::string path = FileUtil::JoinPath(dir.path(), "r.tsv");
  {
    ZenzRejectionStore store(path);
    EXPECT_FALSE(store.Contains({"方", "肩"}));
    EXPECT_EQ(store.Add(Changes({{"方", "肩"}})), Changes({{"方", "肩"}}));
    EXPECT_TRUE(store.Add(Changes({{"方", "肩"}})).empty());
    EXPECT_TRUE(store.Contains({"方", "肩"}));
    // Only that change: 橋 → 箸 turned down says nothing about 橋 → 端.
    store.Add(Changes({{"橋", "箸"}}));
    EXPECT_FALSE(store.Contains({"橋", "端"}));
    // The same change with the same words around it.
    EXPECT_TRUE(store.Contains({"最近方", "最近肩"}));
    EXPECT_FALSE(store.Contains({"最近方", "今日肩"}));
  }
  {
    ZenzRejectionStore store(path);
    EXPECT_TRUE(store.ContainsAny(Changes({{"x", "y"}, {"橋", "箸"}})));
    EXPECT_EQ(store.Remove(Changes({{"石橋", "石箸"}, {"x", "y"}})),
              Changes({{"橋", "箸"}}));
    EXPECT_FALSE(store.Contains({"橋", "箸"}));
    store.Clear();
    EXPECT_FALSE(store.Contains({"方", "肩"}));
  }
  EXPECT_FALSE(ZenzRejectionStore(path).Contains({"方", "肩"}));
}

TEST(ZenzRejectionStoreTest, DropsTheOldestPastTheLimit) {
  absl::StatusOr<TempDirectory> made = TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  const TempDirectory& dir = *made;
  ZenzRejectionStore store(FileUtil::JoinPath(dir.path(), "r.tsv"));
  for (size_t i = 0; i <= ZenzRejectionStore::kMaxEntries; ++i) {
    store.Add({{"a" + std::to_string(i), "b"}});
  }
  EXPECT_FALSE(store.Contains({"a0", "b"}));
  EXPECT_TRUE(store.Contains({"a1", "b"}));
  // Turning one down again makes it the newest.
  store.Add({{"a1", "b"}});
  store.Add({{"new", "b"}});
  EXPECT_TRUE(store.Contains({"a1", "b"}));
  EXPECT_FALSE(store.Contains({"a2", "b"}));
}

}  // namespace
}  // namespace mozc::engine
