// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "engine/zenz_rejection_store.h"

#ifndef _WIN32
#include <sys/stat.h>
#endif  // !_WIN32

#include <atomic>
#include <cstdint>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include "absl/status/status.h"
#include "absl/status/statusor.h"
#include "absl/strings/string_view.h"
#include "base/file/temp_dir.h"
#include "base/file_util.h"
#include "base/file_util_mock.h"
#include "base/system_util.h"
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

TEST(ZenzPlacedChangesBetweenTest, PlacesEachChangeInTheReading) {
  const std::vector<ZenzSegment> mozc = {Seg("かた|が", "方|が"),
                                         Seg("こる", "こる"), Seg("はし", "橋")};
  const std::vector<ZenzSegment> zenz = {Seg("かた|が", "肩|が"),
                                         Seg("こる", "こる"), Seg("はし", "箸")};
  const std::vector<ZenzPlacedChange> placed =
      ZenzPlacedChangesBetween(mozc, zenz);
  ASSERT_EQ(placed.size(), 2);
  EXPECT_EQ(placed[0].begin, 0);
  EXPECT_EQ(placed[0].end, std::string("かたが").size());
  EXPECT_EQ(placed[1].begin, std::string("かたがこる").size());
  EXPECT_EQ(placed[1].end, std::string("かたがこるはし").size());

  // Mozc's word put back where the change is: the content word, whatever
  // follows it; the other change by its whole text.
  EXPECT_TRUE(ZenzSegmentsShow({Seg("かた|は", "方|は")}, placed[0], "方", "肩"));
  EXPECT_FALSE(
      ZenzSegmentsShow({Seg("かた|が", "肩|が")}, placed[0], "方", "肩"));
  EXPECT_TRUE(ZenzSegmentsShow(mozc, placed[1], "橋", "箸"));
  EXPECT_FALSE(ZenzSegmentsShow(zenz, placed[1], "橋", "箸"));
  // Segments that end before the change, or split it differently.
  EXPECT_FALSE(ZenzSegmentsShow({Seg("かたが", "方が")}, placed[1], "橋", "箸"));
  EXPECT_FALSE(ZenzSegmentsShow({Seg("かたがこるは", "方がこるは"), Seg("し", "し")},
                                placed[1], "橋", "箸"));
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
    store.Record({kata});
    store.Record({kata});
    EXPECT_TRUE(store.Contains(kata));
    // Not another reading, nor another word in its place.
    EXPECT_FALSE(store.Contains({"ほう", "方", "肩"}));
    store.Record({hashi});
    EXPECT_FALSE(store.Contains({"はし", "橋", "端"}));
  }
  {
    // Taken back with the same key, from the file.
    ZenzRejectionStore store(path);
    EXPECT_TRUE(store.ContainsAny({{"x", "y", "z"}, hashi}));
    store.Record({}, {hashi, {"x", "y", "z"}});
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
  store.Record({{"かた", "方", "肩"}});
  ASSERT_TRUE(FileUtil::FileExists(path).ok());
  // The same change again, already the newest: the file is not written.
  ASSERT_TRUE(FileUtil::SetContents(path, "かた\t方\t肩\nmark\n").ok());
  auto reaffirmed = store.Record({{"かた", "方", "肩"}}, {}, /*undoable=*/true);
  ASSERT_TRUE(reaffirmed);
  EXPECT_EQ(*FileUtil::GetContents(path), "かた\t方\t肩\nmark\n");
  store.Undo(reaffirmed);
  EXPECT_EQ(*FileUtil::GetContents(path), "かた\t方\t肩\nmark\n");
  // A new one is.
  store.Record({{"はし", "橋", "箸"}});
  EXPECT_EQ(*FileUtil::GetContents(path), "かた\t方\t肩\nはし\t橋\t箸\n");
}

TEST(ZenzRejectionStoreTest, ACommitHasOneDecisionPerChange) {
  ZenzRejectionStore store("");
  const ZenzChange kata{"かた", "方", "肩"};
  const ZenzChange hashi{"はし", "橋", "箸"};
  // The same correction appeared at several spans. As before, selection
  // of the correction wins over rejection within that one commit.
  auto mixed =
      store.Record({kata, hashi, kata, hashi}, {kata, kata}, /*undoable=*/true);
  EXPECT_FALSE(store.Contains(kata));
  EXPECT_TRUE(store.Contains(hashi));
  store.Undo(mixed);
  EXPECT_FALSE(store.Contains(kata));
  EXPECT_FALSE(store.Contains(hashi));
}

TEST(ZenzRejectionStoreTest, AFinishedDecisionStopsOlderUndo) {
  const ZenzChange change{"はし", "橋", "箸"};
  for (bool keep_rejection : {false, true}) {
    for (bool drops_body_undo : {false, true}) {
      SCOPED_TRACE(keep_rejection);
      SCOPED_TRACE(drops_body_undo);
      ZenzRejectionStore store("");
      const auto record = [&](bool reject, bool undoable) {
        return reject ? store.Record({change}, {}, undoable)
                      : store.Record({}, {change}, undoable);
      };
      auto a = record(!keep_rejection, /*undoable=*/true);
      auto b = record(keep_rejection, /*undoable=*/drops_body_undo);
      auto c = record(!keep_rejection, /*undoable=*/true);
      b.reset();  // The other session lost its text Undo or never had one.
      store.Undo(a);
      EXPECT_NE(store.Contains(change), keep_rejection);
      store.Undo(c);
      EXPECT_EQ(store.Contains(change), keep_rejection);
    }
  }
}

TEST(ZenzRejectionStoreTest, UndoCannotRestoreAcrossClearOrStoreRestart) {
  auto directory = TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(directory.ok());
  const std::string path = NewPath(*directory);
  const ZenzChange change{"はし", "橋", "箸"};
  ZenzRejectionStore store(path);
  auto a = store.Record({change}, {}, /*undoable=*/true);
  auto b = store.Record({}, {change}, /*undoable=*/true);
  store.Clear();
  auto c = store.Record({change}, {}, /*undoable=*/true);
  store.Undo(a);
  store.Undo(b);
  EXPECT_TRUE(store.Contains(change));
  {
    ZenzRejectionStore reopened(path);
    reopened.Undo(c);
    EXPECT_TRUE(
        reopened.Contains(change));  // Receipts are process/store local.
  }
  store.Undo(c);
  EXPECT_FALSE(store.Contains(change));
  EXPECT_FALSE(ZenzRejectionStore(path).Contains(change));
}

TEST(ZenzRejectionStoreTest, UndoDoesNotRecreateEvictedDecisions) {
  const ZenzChange old{"はし", "橋", "箸"};
  const ZenzChange new_edit{"かた", "方", "肩"};
  std::vector<ZenzChange> fill;
  for (size_t i = 0; i < ZenzRejectionStore::kMaxEntries; ++i) {
    fill.push_back({std::to_string(i), "元", "先"});
  }
  ZenzRejectionStore store("");
  auto original = store.Record({old}, {}, /*undoable=*/true);
  store.Record(fill);
  ASSERT_FALSE(store.Contains(old));  // Evicted while the receipt was live.
  auto reaffirmed = store.Record({old}, {}, /*undoable=*/true);
  store.Undo(reaffirmed);
  EXPECT_FALSE(store.Contains(old));  // Not restored from the old receipt.
  store.Undo(original);
  EXPECT_FALSE(store.Contains(old));

  store.Clear();
  store.Record({old});
  auto lifted = store.Record({}, {old}, /*undoable=*/true);
  store.Record(fill);
  store.Undo(lifted);
  EXPECT_FALSE(store.Contains(old));  // Not at the cost of a later rejection.
  EXPECT_TRUE(store.Contains(fill.front()));
  EXPECT_TRUE(store.Contains(fill.back()));

  // But a simultaneous addition and lift can exchange their own slots.
  store.Clear();
  store.Record(fill);
  auto replacement =
      store.Record({new_edit}, {fill.front()}, /*undoable=*/true);
  ASSERT_TRUE(store.Contains(new_edit));
  ASSERT_FALSE(store.Contains(fill.front()));
  store.Undo(replacement);
  EXPECT_FALSE(store.Contains(new_edit));
  EXPECT_TRUE(store.Contains(fill.front()));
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
  store.Record({{"はし", "橋", "箸"}});
  EXPECT_EQ(*FileUtil::GetContents(path), "かた\t方\t肩\nはし\t橋\t箸\n");
}

TEST(ZenzRejectionStoreTest, DropsTheOldestPastTheLimit) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  ZenzRejectionStore store(NewPath(*made));
  for (size_t i = 0; i <= ZenzRejectionStore::kMaxEntries; ++i) {
    store.Record({{"a" + std::to_string(i), "b", "c"}});
  }
  EXPECT_FALSE(store.Contains({"a0", "b", "c"}));
  EXPECT_TRUE(store.Contains({"a1", "b", "c"}));
  // Turning one down again makes it the newest.
  store.Record({{"a1", "b", "c"}});
  store.Record({{"new", "b", "c"}});
  EXPECT_TRUE(store.Contains({"a1", "b", "c"}));
  EXPECT_FALSE(store.Contains({"a2", "b", "c"}));
}


TEST(ZenzRejectionStoreTest, BrokenFileKeepsItsWholeRows) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  const std::string path = NewPath(*made);
  // A whole row, binary junk, an empty field, too many fields, and a row cut
  // off in the middle (no Zenz word, no newline).
  std::string broken = "かた\t方\t肩\n";
  broken += std::string("\0\xff\xfe\t\x01\n", 6);
  broken += "\t方\t肩\n";
  broken += "a\tb\tc\td\n";
  broken += "はし\t橋";
  ASSERT_TRUE(FileUtil::SetContents(path, broken).ok());
  ZenzRejectionStore store(path);
  EXPECT_TRUE(store.Contains({"かた", "方", "肩"}));
  EXPECT_FALSE(store.Contains({"はし", "橋", ""}));
  EXPECT_FALSE(store.Contains({"a", "b", "c"}));
  // The next write keeps only the whole rows.
  store.Record({{"はし", "橋", "箸"}});
  EXPECT_EQ(*FileUtil::GetContents(path), "かた\t方\t肩\nはし\t橋\t箸\n");
}

TEST(ZenzRejectionStoreTest, TooLargeFileStartsEmpty) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  const std::string path = NewPath(*made);
  std::string large = "かた\t方\t肩\n";
  large.append(1024 * 1024, 'x');
  ASSERT_TRUE(FileUtil::SetContents(path, large).ok());
  ZenzRejectionStore store(path);
  EXPECT_FALSE(store.Contains({"かた", "方", "肩"}));
  store.Record({{"はし", "橋", "箸"}});
  EXPECT_EQ(*FileUtil::GetContents(path), "はし\t橋\t箸\n");
}

// The file cannot be read while a directory is in its place.
class UnreadableRejectionsTest : public ::testing::Test {
 protected:
  void SetUp() override {
    absl::StatusOr<TempDirectory> made =
        TempDirectory::Default().CreateTempDirectory();
    ASSERT_TRUE(made.ok());
    directory_ = std::make_unique<TempDirectory>(*std::move(made));
    path_ = NewPath(*directory_);
    kept_ = path_ + ".kept";
  }

  void Write(const std::string& contents) {
    ASSERT_TRUE(FileUtil::SetContents(path_, contents).ok());
  }
  void MakeUnreadable() {
    if (FileUtil::FileExists(path_).ok()) {
      ASSERT_TRUE(FileUtil::AtomicRename(path_, kept_).ok());
    }
    ASSERT_TRUE(FileUtil::CreateDirectory(path_).ok());
  }
  void MakeReadable() {
    ASSERT_TRUE(FileUtil::RemoveDirectory(path_).ok());
    if (FileUtil::FileExists(kept_).ok()) {
      ASSERT_TRUE(FileUtil::AtomicRename(kept_, path_).ok());
    }
  }
  std::string Contents() { return FileUtil::GetContents(path_).value_or(""); }

  const ZenzChange kata_{"かた", "方", "肩"};
  const ZenzChange hashi_{"はし", "橋", "箸"};
  const ZenzChange ame_{"あめ", "雨", "飴"};
  const ZenzChange kumo_{"くも", "雲", "蜘蛛"};
  std::unique_ptr<TempDirectory> directory_;
  std::string path_;
  std::string kept_;
};

TEST_F(UnreadableRejectionsTest, NewDecisionsJoinTheFile) {
  Write("かた\t方\t肩\n");
  MakeUnreadable();
  ZenzRejectionStore store(path_);
  EXPECT_FALSE(store.Contains(kata_));
  store.Record({hashi_});
  store.Record({ame_});
  EXPECT_TRUE(store.Contains(hashi_));
  EXPECT_TRUE(FileUtil::DirectoryExists(path_).ok());
  EXPECT_FALSE(FileUtil::FileExists(path_ + ".tmp").ok());

  MakeReadable();
  // Looking up reads nothing again; the next decision does.
  EXPECT_FALSE(store.Contains(kata_));
  EXPECT_EQ(Contents(), "かた\t方\t肩\n");
  store.Record({kumo_});
  EXPECT_EQ(Contents(),
            "かた\t方\t肩\nはし\t橋\t箸\nあめ\t雨\t飴\nくも\t雲\t蜘蛛\n");
  EXPECT_TRUE(store.Contains(kata_));
}

TEST_F(UnreadableRejectionsTest, SavedEvenIfTheNextDecisionChangesNothing) {
  Write("かた\t方\t肩\n");
  MakeUnreadable();
  ZenzRejectionStore store(path_);
  store.Record({hashi_});
  MakeReadable();
  store.Record({hashi_});
  EXPECT_EQ(Contents(), "かた\t方\t肩\nはし\t橋\t箸\n");
}

TEST_F(UnreadableRejectionsTest, AbsentAfterAllIsAnEmptyFile) {
  MakeUnreadable();
  ZenzRejectionStore store(path_);
  store.Record({hashi_});
  MakeReadable();
  store.Record({}, {ame_});
  EXPECT_EQ(Contents(), "はし\t橋\t箸\n");
}

// Undo goes back to the decision before, or to what the file has, whether the
// file can be read again before Undo or after.
TEST_F(UnreadableRejectionsTest, UndoReturnsToTheDecisionBefore) {
  enum class Before { kNothing, kFinalLift, kExpiredLift, kUndoableLift };
  for (const Before before : {Before::kNothing, Before::kFinalLift,
                              Before::kExpiredLift, Before::kUndoableLift}) {
    for (const bool readable_first : {false, true}) {
      SCOPED_TRACE(static_cast<int>(before));
      SCOPED_TRACE(readable_first);
      Write("かた\t方\t肩\n");
      MakeUnreadable();
      ZenzRejectionStore store(path_);
      ZenzRejectionStore::UndoReceipt lift;
      if (before != Before::kNothing) {
        lift = store.Record({}, {kata_}, before != Before::kFinalLift);
        if (before == Before::kExpiredLift) lift.reset();
      }
      const auto reject = store.Record({kata_}, {}, true);
      ASSERT_TRUE(store.Contains(kata_));
      if (readable_first) {
        MakeReadable();
        store.Undo(reject);
      } else {
        store.Undo(reject);
        EXPECT_FALSE(store.Contains(kata_));
        MakeReadable();
        store.Record({ame_});
      }
      // Lifted, it does not come back from the file.
      EXPECT_EQ(store.Contains(kata_), before == Before::kNothing);
      if (before == Before::kUndoableLift) {
        store.Undo(lift);
        EXPECT_TRUE(store.Contains(kata_));
      }
      EXPECT_EQ(ZenzRejectionStore(path_).Contains(kata_),
                store.Contains(kata_));
      store.Clear();
    }
  }
}

TEST_F(UnreadableRejectionsTest, JoinsAtMostTheNewestEntries) {
  std::string rows;
  for (int i = 0; i < 1500; ++i) {
    rows += "f" + std::to_string(i) + "\tb\tc\n";
  }
  Write(rows);
  MakeUnreadable();
  ZenzRejectionStore store(path_);
  store.Record({hashi_});
  store.Record({{"f1499", "b", "c"}});
  MakeReadable();
  store.Record({ame_});
  EXPECT_TRUE(store.Contains(hashi_));
  EXPECT_TRUE(store.Contains(ame_));
  EXPECT_TRUE(store.Contains({"f1499", "b", "c"}));
  EXPECT_FALSE(store.Contains({"f501", "b", "c"}));
  EXPECT_TRUE(store.Contains({"f502", "b", "c"}));
  EXPECT_TRUE(
      Contents().ends_with("はし\t橋\t箸\nf1499\tb\tc\nあめ\t雨\t飴\n"));
}

TEST_F(UnreadableRejectionsTest, ClearDropsWhatWaited) {
  ZenzRejectionStore store(path_);
  MakeUnreadable();
  const auto receipt = store.Record({hashi_}, {}, true);
  EXPECT_FALSE(store.Clear());  // The file may still have records.
  ASSERT_TRUE(FileUtil::RemoveDirectory(path_).ok());
  EXPECT_TRUE(store.Clear());
  store.Undo(receipt);
  store.Record({ame_});
  EXPECT_FALSE(store.Contains(hashi_));
  EXPECT_EQ(Contents(), "あめ\t雨\t飴\n");
}

// An error of the check itself does not mean that there is no file.
TEST_F(UnreadableRejectionsTest, FailedCheckIsNotAnAbsentFile) {
  class FailingCheck : public FileUtilMock {
   public:
    absl::Status FileExists(absl::string_view) const override {
      return absl::PermissionDeniedError("check");
    }
  };
  Write("かた\t方\t肩\n");
  ZenzRejectionStore store(path_);
  {
    FailingCheck failing;
    store.Record({hashi_});
    EXPECT_TRUE(store.Contains(hashi_));
  }
  EXPECT_EQ(Contents(), "かた\t方\t肩\n");
  store.Record({ame_});
  EXPECT_EQ(Contents(), "かた\t方\t肩\nはし\t橋\t箸\nあめ\t雨\t飴\n");
}

#ifndef _WIN32
TEST(ZenzRejectionStoreTest, ClearReportsWhatIsLeftInTheFile) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  const std::string folder(made->path());
  const std::string path = FileUtil::JoinPath(folder, "r.tsv");
  const ZenzChange kata{"かた", "方", "肩"};
  // The file cannot be removed from the folder, but it can be emptied unless
  // it is read-only too.
  for (const bool writable : {true, false}) {
    ASSERT_TRUE(FileUtil::SetContents(path, "かた\t方\t肩\n").ok());
    ZenzRejectionStore store(path);
    ASSERT_TRUE(store.Contains(kata));
    if (!writable) ASSERT_EQ(::chmod(path.c_str(), 0400), 0);
    ASSERT_EQ(::chmod(folder.c_str(), 0500), 0);
    EXPECT_EQ(store.Clear(), writable);
    EXPECT_FALSE(store.Contains(kata));
    // What the next start reads.
    EXPECT_EQ(ZenzRejectionStore(path).Contains(kata), !writable);
    ASSERT_EQ(::chmod(folder.c_str(), 0700), 0);
    // It can be tried again.
    EXPECT_TRUE(store.Clear());
    EXPECT_FALSE(ZenzRejectionStore(path).Contains(kata));
  }
}
#endif  // !_WIN32

// A save that was cut off leaves what it wrote.
TEST(ZenzRejectionStoreTest, ClearRemovesTheTemporaryFile) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  const std::string path = FileUtil::JoinPath(made->path(), "r.tsv");
  const std::string temp = path + ".tmp";
  ASSERT_TRUE(FileUtil::SetContents(temp, "かた\t方\t肩\n").ok());
  ZenzRejectionStore store(path);
  EXPECT_TRUE(store.Clear());
  EXPECT_FALSE(FileUtil::FileExists(temp).ok());

  ASSERT_TRUE(FileUtil::CreateDirectory(temp).ok());
  EXPECT_FALSE(store.Clear());
  ASSERT_TRUE(FileUtil::RemoveDirectory(temp).ok());
}

TEST(ZenzRejectionStoreTest, WriteFailureKeepsWhatIsInMemory) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  // The directory is not there, so neither the temporary file nor the file
  // can be written.
  const std::string path =
      FileUtil::JoinPath({made->path(), "missing", "r.tsv"});
  ZenzRejectionStore store(path);
  const ZenzChange kata{"かた", "方", "肩"};
  const ZenzChange hashi{"はし", "橋", "箸"};
  store.Record({kata, hashi});
  EXPECT_TRUE(store.Contains(kata));
  store.Record({}, {hashi});
  EXPECT_TRUE(store.Contains(kata));
  EXPECT_FALSE(store.Contains(hashi));
  EXPECT_FALSE(FileUtil::FileExists(path).ok());
  EXPECT_FALSE(FileUtil::FileExists(path + ".tmp").ok());
  store.Clear();
  EXPECT_FALSE(store.Contains(kata));
}

TEST(ZenzRejectionStoreTest, MatchesTheReadingAndTheWordsExactly) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  ZenzRejectionStore store(NewPath(*made));
  // Turned down in 方がこる → 肩がこる: the content word's change.
  const std::vector<ZenzChange> ga =
      ZenzChangesBetween({Seg("かた|が", "方|が"), Seg("こる", "こる")},
                         {Seg("かた|が", "肩|が"), Seg("こる", "こる")});
  store.Record(ga);
  // The same word with another particle is the same change.
  EXPECT_TRUE(store.ContainsAny(
      ZenzChangesBetween({Seg("かた|は", "方|は")}, {Seg("かた|は", "肩|は")})));
  // A segment Mozc kept whole, and Zenz split, comes to the same.
  EXPECT_TRUE(store.ContainsAny(
      ZenzChangesBetween({Seg("かたを", "方を")}, {Seg("かた|を", "肩|を")})));
  // Neither the other way round, nor another reading or word.
  EXPECT_FALSE(store.Contains({"かた", "肩", "方"}));
  EXPECT_FALSE(store.Contains({"かたが", "方が", "肩が"}));
  EXPECT_FALSE(store.Contains({"ほう", "方", "肩"}));
  EXPECT_FALSE(store.Contains({"かた", "方", "型"}));
  // Nothing, or only others: not turned down.
  EXPECT_FALSE(store.ContainsAny({}));
  EXPECT_FALSE(store.ContainsAny({{"はし", "橋", "箸"}, {"ほう", "方", "法"}}));
  // One of several is enough.
  EXPECT_TRUE(store.ContainsAny({{"はし", "橋", "箸"}, {"かた", "方", "肩"}}));

  // A change only after the content word is the whole segment's: 今日は →
  // 今日が does not turn down 今日を → 今日が.
  store.Record(ZenzChangesBetween({Seg("きょう|は", "今日|は")},
                                  {Seg("きょう|が", "今日|が")}));
  EXPECT_TRUE(store.Contains({"きょうは", "今日は", "今日が"}));
  EXPECT_FALSE(store.ContainsAny(ZenzChangesBetween(
      {Seg("きょう|を", "今日|を")}, {Seg("きょう|が", "今日|が")})));
}

TEST(ZenzRejectionStoreTest, LeavesOutChangesItCannotKeep) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  ZenzRejectionStore store(NewPath(*made));
  EXPECT_FALSE(store.Record({{"", "方", "肩"},
                             {"かた", "方\t", "肩"},
                             {"かた", "方", "肩\n"},
                             {"かた", "方", std::string(257, 'x')}},
                            {}, /*undoable=*/true));
  EXPECT_FALSE(store.Contains({"", "方", "肩"}));
  EXPECT_FALSE(store.Contains({"かた", "方\t", "肩"}));
}

TEST(ZenzRejectionStoreTest, InstanceIsSafeFromSeveralThreads) {
  absl::StatusOr<TempDirectory> made =
      TempDirectory::Default().CreateTempDirectory();
  ASSERT_TRUE(made.ok());
  // Instance() takes its file from the profile when first asked; no other
  // test in this binary uses Instance().
  SystemUtil::SetUserProfileDirectory(made->path());
  constexpr int kThreads = 8;
  constexpr int kChanges = 50;
  std::atomic<int> wrong{0};
  std::vector<std::thread> threads;
  for (int t = 0; t < kThreads; ++t) {
    threads.emplace_back([t, &wrong] {
      ZenzRejectionStore& store = ZenzRejectionStore::Instance();
      for (int i = 0; i < kChanges; ++i) {
        const ZenzChange mine{"t" + std::to_string(t), std::to_string(i), "z"};
        store.Record({mine});
        if (!store.Contains(mine)) {
          ++wrong;
        }
        // Another thread's, which may or may not be there yet.
        store.ContainsAny({{"t" + std::to_string((t + 1) % kThreads),
                            std::to_string(i), "z"}});
        if (i % 10 == 9) {
          store.Record({},
                       {{"t" + std::to_string(t), std::to_string(i - 1), "z"}});
        }
      }
    });
  }
  for (std::thread& thread : threads) {
    thread.join();
  }
  EXPECT_EQ(wrong.load(), 0);
  ZenzRejectionStore& store = ZenzRejectionStore::Instance();
  for (int t = 0; t < kThreads; ++t) {
    for (int i = 0; i < kChanges; ++i) {
      const bool removed = i % 10 == 8;
      EXPECT_EQ(store.Contains({"t" + std::to_string(t), std::to_string(i),
                                "z"}),
                !removed)
          << t << " " << i;
    }
  }
  // Everything that is in memory is on disk, whole.
  const std::string path =
      FileUtil::JoinPath(made->path(), "zenz_rejections.tsv");
  ZenzRejectionStore from_disk(path);
  EXPECT_TRUE(from_disk.Contains({"t0", "0", "z"}));
  EXPECT_TRUE(from_disk.Contains({"t7", "49", "z"}));
  EXPECT_FALSE(from_disk.Contains({"t3", "8", "z"}));
  store.Clear();
}

}  // namespace
}  // namespace mozc::engine
