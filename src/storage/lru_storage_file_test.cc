// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "storage/lru_storage_file.h"

#include <sys/stat.h>

#include <cerrno>
#include <cstdint>
#include <string>

#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "base/clock.h"
#include "base/clock_mock.h"
#include "base/config_file_stream.h"
#include "base/file_util.h"
#include "base/stored_file.h"
#include "storage/lru_storage.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"
#include "testing/test_peer.h"

namespace mozc::storage {

class LruStorageFileTestPeer : public testing::TestPeer<LruStorageFile> {
 public:
  explicit LruStorageFileTestPeer(LruStorageFile& file)
      : testing::TestPeer<LruStorageFile>(file) {}
  void Wait() { value_.checker_.Wait(); }
};

namespace {

constexpr LruStorage::Format kFormat = {
    .value_size = 4, .size = 10, .seed = 0x76fef};

void Keep(LruStorage&) {}

class LruStorageFileTest : public testing::TestWithTempUserProfile {
 protected:
  void SetUp() override { Clock::SetClockForUnitTest(&clock_); }
  void TearDown() override {
    ::chmod(path_.c_str(), 0600);
    ::chmod(pending_.c_str(), 0600);
    StoredFileCalls::SetForUnitTest(nullptr);
    Clock::SetClockForUnitTest(nullptr);
  }

  static std::string Contents(const std::string& path) {
    return FileUtil::GetContents(path).value_or("(none)");
  }
  static void Write(const std::string& path, absl::string_view contents) {
    ASSERT_OK(FileUtil::UnlinkIfExists(path));
    ASSERT_OK(FileUtil::SetContents(path, contents));
  }
  static void Seed(const std::string& path, absl::string_view key,
                   const char* value, LruStorage::Format format = kFormat) {
    ASSERT_OK(FileUtil::UnlinkIfExists(path));
    ASSERT_TRUE(LruStorage::CreateStorageFile(path.c_str(), format.value_size,
                                              format.size, format.seed));
    LruStorage storage;
    ASSERT_TRUE(storage.Open(path.c_str()));
    ASSERT_TRUE(storage.Insert(key, value));
  }
  // Learns until the check in the background is over.
  static bool LearnTwice(LruStorageFile& file) {
    file.Prepare(Keep);
    LruStorageFileTestPeer(file).Wait();
    return file.Prepare(Keep);
  }
  static absl::string_view Lookup(const LruStorageFile& file,
                                  absl::string_view key) {
    return file.storage().LookupAsString(key);
  }

  ClockMock clock_{absl::FromUnixSeconds(1000)};
  const std::string path_ = ConfigFileStream::GetFileName("user://test.db");
  const std::string pending_ = path_ + ".merge_pending";
};

TEST_F(LruStorageFileTest, UnreadableFileIsOpenedLater) {
  Seed(path_, "old", "aaaa");
  const std::string original = Contents(path_);
  ASSERT_EQ(::chmod(path_.c_str(), 0), 0);
  LruStorageFile file(path_, kFormat, /*has_pending=*/false);
  EXPECT_FALSE(file.storage().IsOpen());
  EXPECT_FALSE(LearnTwice(file));
  EXPECT_FALSE(file.storage().IsOpen());
  ASSERT_EQ(::chmod(path_.c_str(), 0600), 0);
  EXPECT_EQ(Contents(path_), original);

  // The next check waits.
  EXPECT_FALSE(LearnTwice(file));
  EXPECT_FALSE(file.storage().IsOpen());
  clock_.Advance(absl::Seconds(30));
  EXPECT_TRUE(LearnTwice(file));
  EXPECT_EQ(Lookup(file, "old"), "aaaa");
  EXPECT_TRUE(file.storage().Insert("new", "bbbb"));

  LruStorageFile next(path_, kFormat, /*has_pending=*/false);
  EXPECT_EQ(Lookup(next, "old"), "aaaa");
  EXPECT_EQ(Lookup(next, "new"), "bbbb");
}

TEST_F(LruStorageFileTest, BrokenFileIsKept) {
  Write(path_, "broken");
  LruStorageFile file(path_, kFormat, /*has_pending=*/false);
  EXPECT_FALSE(file.storage().IsOpen());
  EXPECT_EQ(Contents(path_), "broken");
  LearnTwice(file);
  EXPECT_TRUE(file.storage().IsOpen());
  EXPECT_EQ(Contents(BrokenFilePath(path_)), "broken");

  EXPECT_TRUE(file.Erase());
  EXPECT_EQ(Contents(BrokenFilePath(path_)), "(none)");
  EXPECT_TRUE(file.storage().IsOpen());
}

TEST_F(LruStorageFileTest, EmptyFileIsNotKept) {
  Write(path_, "");
  LruStorageFile file(path_, kFormat, /*has_pending=*/false);
  EXPECT_FALSE(file.storage().IsOpen());
  LearnTwice(file);
  EXPECT_TRUE(file.storage().IsOpen());
  EXPECT_EQ(Contents(BrokenFilePath(path_)), "(none)");
}

TEST_F(LruStorageFileTest, AnotherFormatIsReplaced) {
  Seed(path_, "old", "aaaa", {.value_size = 4, .size = 20, .seed = 1});
  LruStorageFile file(path_, kFormat, /*has_pending=*/false);
  EXPECT_TRUE(file.storage().IsOpen());
  EXPECT_EQ(file.storage().size(), kFormat.size);
  EXPECT_EQ(Lookup(file, "old"), "");
  EXPECT_EQ(Contents(BrokenFilePath(path_)), "(none)");
}

class FailWrite : public StoredFileCalls {
 public:
  FailWrite() { SetForUnitTest(this); }
  ~FailWrite() override { SetForUnitTest(nullptr); }
  ssize_t Write(int fd, const void* buffer, size_t size) override {
    if (written_) {
      errno = ENOSPC;
      return -1;
    }
    written_ = true;
    return StoredFileCalls::Write(fd, buffer, size / 2);
  }

 private:
  bool written_ = false;
};

TEST_F(LruStorageFileTest, FailureToCreateChangesNothing) {
  Seed(path_, "old", "aaaa", {.value_size = 4, .size = 20, .seed = 1});
  Write(BrokenFilePath(path_), "earlier");
  const std::string original = Contents(path_);
  FailWrite fail;
  LruStorageFile file(path_, kFormat, /*has_pending=*/false);
  EXPECT_FALSE(file.storage().IsOpen());
  EXPECT_EQ(Contents(path_), original);
  EXPECT_EQ(Contents(BrokenFilePath(path_)), "earlier");
}

// It has no items and takes none (#496).
void ExpectClosed(LruStorageFile& file) {
  LruStorage& storage = file.storage();
  EXPECT_FALSE(storage.IsOpen());
  EXPECT_EQ(storage.size(), 0);
  EXPECT_FALSE(storage.Insert("test", "bbbb"));
  EXPECT_FALSE(storage.TryInsert("test", "bbbb"));
  EXPECT_EQ(storage.Lookup("test"), nullptr);
  EXPECT_TRUE(storage.Delete("test"));
}

TEST_F(LruStorageFileTest, ClosedWhenANewFileCannotBeCreated) {
  LruStorageFile file(path_ + ".missing/storage.db", kFormat,
                      /*has_pending=*/false);
  ExpectClosed(file);
}

TEST_F(LruStorageFileTest, ClosedWhenAnotherFormatCannotBeCreated) {
  Seed(path_, "old", "aaaa");
  LruStorageFile file(path_, {.value_size = 3, .size = 10, .seed = 1},
                      /*has_pending=*/false);
  ExpectClosed(file);
}

TEST_F(LruStorageFileTest, FileThatCameBackIsNotReplaced) {
  Write(path_, "");
  LruStorageFile file(path_, kFormat, /*has_pending=*/false);
  file.Prepare(Keep);
  LruStorageFileTestPeer(file).Wait();  // Found to be empty again.
  Seed(path_, "old", "aaaa");
  EXPECT_FALSE(file.Prepare(Keep));
  EXPECT_FALSE(file.storage().IsOpen());
  clock_.Advance(absl::Seconds(30));
  EXPECT_TRUE(LearnTwice(file));
  EXPECT_EQ(Lookup(file, "old"), "aaaa");
}

TEST_F(LruStorageFileTest, FileRestoredAfterItWasFoundBrokenIsUsed) {
  Write(path_, "broken");
  LruStorageFile file(path_, kFormat, /*has_pending=*/false);
  file.Prepare(Keep);
  LruStorageFileTestPeer(file).Wait();  // Found to be broken again.
  Seed(path_, "old", "aaaa");
  EXPECT_FALSE(file.Prepare(Keep));
  EXPECT_FALSE(file.storage().IsOpen());
  EXPECT_EQ(Contents(BrokenFilePath(path_)), "(none)");
  clock_.Advance(absl::Seconds(30));
  EXPECT_TRUE(LearnTwice(file));
  EXPECT_EQ(Lookup(file, "old"), "aaaa");
}

TEST_F(LruStorageFileTest, PendingFileRestoredAfterItWasFoundBrokenIsMerged) {
  Seed(path_, "old", "aaaa");
  Write(pending_, "broken");
  LruStorageFile file(path_, kFormat, /*has_pending=*/true);
  file.Prepare(Keep);
  LruStorageFileTestPeer(file).Wait();  // Found to be broken again.
  Seed(pending_, "older", "bbbb");
  EXPECT_FALSE(file.Prepare(Keep));
  EXPECT_EQ(Contents(BrokenFilePath(pending_)), "(none)");
  clock_.Advance(absl::Seconds(30));
  EXPECT_TRUE(LearnTwice(file));
  EXPECT_EQ(Lookup(file, "older"), "bbbb");
  EXPECT_EQ(Contents(pending_), "(none)");
}

TEST_F(LruStorageFileTest, RecordsAreRemovedBeforeUse) {
  Seed(path_, "old", "aaaa");
  Seed(pending_, "older", "bbbb");
  ASSERT_EQ(::chmod(path_.c_str(), 0), 0);
  LruStorageFile file(path_, kFormat, /*has_pending=*/true);
  ASSERT_EQ(::chmod(path_.c_str(), 0600), 0);
  file.RequestCheck();
  LruStorageFileTestPeer(file).Wait();
  file.Prepare([](LruStorage& storage) {
    storage.Delete("old");
    storage.Delete("older");
  });
  EXPECT_TRUE(file.storage().IsOpen());
  EXPECT_EQ(file.storage().used_size(), 0);
}

TEST_F(LruStorageFileTest, EraseClosedFile) {
  Seed(path_, "old", "aaaa");
  Seed(pending_, "older", "bbbb");
  Write(BrokenFilePath(path_), "broken");
  Write(BrokenFilePath(pending_), "broken");
  ASSERT_EQ(::chmod(path_.c_str(), 0), 0);
  LruStorageFile file(path_, kFormat, /*has_pending=*/true);
  EXPECT_TRUE(file.Erase());
  for (const std::string& path :
       {path_, pending_, BrokenFilePath(path_), BrokenFilePath(pending_)}) {
    EXPECT_EQ(Contents(path), "(none)") << path;
  }
  // The next learning is not lost.
  file.Prepare(Keep);
  EXPECT_TRUE(file.storage().Insert("new", "cccc"));
  LruStorageFile next(path_, kFormat, /*has_pending=*/true);
  EXPECT_EQ(Lookup(next, "old"), "");
  EXPECT_EQ(Lookup(next, "older"), "");
  EXPECT_EQ(Lookup(next, "new"), "cccc");
}

#ifdef __APPLE__
TEST_F(LruStorageFileTest, FileThatCannotBeErasedIsNotReadAgain) {
  Seed(path_, "old", "aaaa");
  ASSERT_EQ(::chmod(path_.c_str(), 0), 0);
  LruStorageFile file(path_, kFormat, /*has_pending=*/false);
  ASSERT_EQ(::chmod(path_.c_str(), 0600), 0);
  ASSERT_EQ(::chflags(path_.c_str(), UF_IMMUTABLE), 0);
  EXPECT_FALSE(file.Erase());
  EXPECT_FALSE(LearnTwice(file));
  EXPECT_FALSE(file.storage().IsOpen());
  {
    // Neither by the storage that replaces this one.
    LruStorageFile next(path_, kFormat, /*has_pending=*/false);
    next.TakeOver(file);
    EXPECT_EQ(Lookup(next, "old"), "");
  }
  ASSERT_EQ(::chflags(path_.c_str(), 0), 0);
  clock_.Advance(absl::Seconds(30));
  file.Prepare(Keep);
  EXPECT_TRUE(file.storage().IsOpen());
  EXPECT_EQ(Lookup(file, "old"), "");
}
#endif  // __APPLE__

TEST_F(LruStorageFileTest, MergesPendingFile) {
  Seed(path_, "old", "aaaa");
  Seed(pending_, "older", "bbbb");
  LruStorageFile file(path_, kFormat, /*has_pending=*/true);
  EXPECT_EQ(Lookup(file, "old"), "aaaa");
  EXPECT_EQ(Lookup(file, "older"), "bbbb");
  EXPECT_FALSE(file.HasUnreadFile());
  EXPECT_EQ(Contents(pending_), "(none)");
}

TEST_F(LruStorageFileTest, UnreadablePendingFileIsMergedLater) {
  Seed(path_, "old", "aaaa");
  Seed(pending_, "older", "bbbb");
  ASSERT_EQ(::chmod(pending_.c_str(), 0), 0);
  LruStorageFile file(path_, kFormat, /*has_pending=*/true);
  EXPECT_EQ(Lookup(file, "old"), "aaaa");
  EXPECT_TRUE(file.HasUnreadFile());
  ASSERT_EQ(::chmod(pending_.c_str(), 0600), 0);
  EXPECT_NE(Contents(pending_), "(none)");
  EXPECT_TRUE(LearnTwice(file));
  EXPECT_EQ(Lookup(file, "older"), "bbbb");
  EXPECT_EQ(Contents(pending_), "(none)");
}

TEST_F(LruStorageFileTest, BrokenOrEmptyPendingFile) {
  for (const absl::string_view contents : {"broken", ""}) {
    SCOPED_TRACE(contents);
    ASSERT_OK(FileUtil::UnlinkIfExists(BrokenFilePath(pending_)));
    Seed(path_, "old", "aaaa");
    Write(pending_, contents);
    LruStorageFile file(path_, kFormat, /*has_pending=*/true);
    EXPECT_EQ(Contents(pending_), contents);
    clock_.Advance(absl::Seconds(30));
    LearnTwice(file);
    EXPECT_EQ(Lookup(file, "old"), "aaaa");
    EXPECT_FALSE(file.HasUnreadFile());
    EXPECT_EQ(Contents(pending_), "(none)");
    EXPECT_EQ(Contents(BrokenFilePath(pending_)),
              contents.empty() ? "(none)" : contents);
    EXPECT_EQ(Contents(BrokenFilePath(path_)), "(none)");
  }
}

}  // namespace
}  // namespace mozc::storage
