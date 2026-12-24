// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "base/stored_file.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include <cerrno>
#include <cstddef>
#include <string>

#include "absl/strings/str_cat.h"
#include "base/file/temp_dir.h"
#include "base/file_util.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc {
namespace {

constexpr size_t kMaxSize = 100;

class FailingCalls : public StoredFileCalls {
 public:
  FailingCalls() { SetForUnitTest(this); }
  ~FailingCalls() override { SetForUnitTest(nullptr); }

  int Open(const char* path, int flags, mode_t mode) override {
    if (open_error == 0) return StoredFileCalls::Open(path, flags, mode);
    errno = open_error;
    return -1;
  }
  ssize_t Read(int fd, void* buffer, size_t size) override {
    if (read_error != 0) {
      errno = read_error;
      return -1;
    }
    if (short_read) return 0;
    return StoredFileCalls::Read(fd, buffer, size);
  }
  ssize_t Write(int fd, const void* buffer, size_t size) override {
    if (write_error == 0) return StoredFileCalls::Write(fd, buffer, size);
    errno = write_error;
    return -1;
  }
  int Rename(const char* from, const char* to) override {
    if (rename_error == 0) return StoredFileCalls::Rename(from, to);
    errno = rename_error;
    return -1;
  }

  int open_error = 0;
  int read_error = 0;
  bool short_read = false;
  int write_error = 0;
  int rename_error = 0;
};

class StoredFileTest : public ::testing::Test {
 protected:
  void Write(const std::string& contents) {
    ASSERT_OK(FileUtil::SetContents(path_, contents));
  }
  std::string Contents(const std::string& path) {
    return FileUtil::GetContents(path).value_or("(unreadable)");
  }
  static mode_t Mode(const std::string& path) {
    struct stat info;
    return ::stat(path.c_str(), &info) == 0 ? info.st_mode & 0777 : 0;
  }

  TempDirectory dir_ = testing::MakeTempDirectoryOrDie();
  std::string path_ = FileUtil::JoinPath(dir_.path(), "stored");
};

TEST_F(StoredFileTest, Read) {
  EXPECT_EQ(ReadStoredFile(path_, kMaxSize).result, FileReading::kMissing);
  Write("abc");
  const FileReading reading = ReadStoredFile(path_, kMaxSize);
  EXPECT_EQ(reading.result, FileReading::kRead);
  EXPECT_EQ(reading.contents, "abc");
  EXPECT_EQ(ReadStoredFile(path_, 3).result, FileReading::kRead);
  EXPECT_EQ(ReadStoredFile(path_, 2).result, FileReading::kTooLarge);
}

TEST_F(StoredFileTest, OnlyAConfirmedAbsenceIsMissing) {
  // The folder is gone.
  EXPECT_EQ(ReadStoredFile(absl::StrCat(dir_.path(), "/none/stored"), kMaxSize)
                .result,
            FileReading::kUnavailable);
  // A folder on the way is a file.
  Write("abc");
  EXPECT_EQ(ReadStoredFile(absl::StrCat(path_, "/x"), kMaxSize).result,
            FileReading::kUnavailable);
  // Not a file.
  EXPECT_EQ(ReadStoredFile(std::string(dir_.path()), kMaxSize).result,
            FileReading::kUnavailable);
  // A dangling link.
  const std::string link = FileUtil::JoinPath(dir_.path(), "link");
  ASSERT_EQ(::symlink("/nonexistent/stored", link.c_str()), 0);
  EXPECT_EQ(ReadStoredFile(link, kMaxSize).result, FileReading::kUnavailable);
}

TEST_F(StoredFileTest, FailedReadsAreUnavailable) {
  Write("abc");
  FailingCalls calls;
  for (const int error : {EACCES, EPERM, EIO, EMFILE, ENXIO, ENODEV, ENOENT}) {
    SCOPED_TRACE(error);
    calls.open_error = error;
    EXPECT_EQ(ReadStoredFile(path_, kMaxSize).result,
              FileReading::kUnavailable);
  }
  calls.open_error = 0;
  calls.read_error = EIO;
  EXPECT_EQ(ReadStoredFile(path_, kMaxSize).result, FileReading::kUnavailable);
  calls.read_error = 0;
  calls.short_read = true;
  EXPECT_EQ(ReadStoredFile(path_, kMaxSize).result, FileReading::kUnavailable);
  calls.short_read = false;
  EXPECT_EQ(ReadStoredFile(path_, kMaxSize).result, FileReading::kRead);
}

TEST_F(StoredFileTest, ReplaceKeepsTheOldContentsWhenAStepFails) {
  Write("old");
  {
    FailingCalls calls;
    for (int FailingCalls::* step :
         {&FailingCalls::open_error, &FailingCalls::write_error,
          &FailingCalls::rename_error}) {
      calls.*step = EIO;
      EXPECT_FALSE(ReplaceStoredFile(path_, "new").ok());
      calls.*step = 0;
      EXPECT_EQ(Contents(path_), "old");
      EXPECT_FALSE(FileUtil::FileExists(TemporaryFilePath(path_)).ok());
    }
  }
  EXPECT_OK(ReplaceStoredFile(path_, "new", 0400));
  EXPECT_EQ(Contents(path_), "new");
  EXPECT_EQ(Mode(path_), 0400);
  // Also over a read-only file, and over a read-only temporary file that a
  // crash left behind.
  ASSERT_OK(FileUtil::SetContents(TemporaryFilePath(path_), "part"));
  ASSERT_EQ(::chmod(TemporaryFilePath(path_).c_str(), 0400), 0);
  EXPECT_OK(ReplaceStoredFile(path_, "newer"));
  EXPECT_EQ(Contents(path_), "newer");
  EXPECT_EQ(Mode(path_), 0600);
}

TEST_F(StoredFileTest, OnlyTheLatestBrokenFileIsKept) {
  const std::string broken = BrokenFilePath(path_);
  Write("first");
  ASSERT_EQ(::chmod(path_.c_str(), 0400), 0);
  EXPECT_OK(MoveBrokenFileAside(path_));
  EXPECT_FALSE(FileUtil::FileExists(path_).ok());
  EXPECT_EQ(Contents(broken), "first");
  EXPECT_EQ(Mode(broken), 0600);

  Write("second");
  {
    FailingCalls calls;
    calls.rename_error = EACCES;
    EXPECT_FALSE(MoveBrokenFileAside(path_).ok());
  }
  EXPECT_EQ(Contents(path_), "second");
  EXPECT_EQ(Contents(broken), "first");

  EXPECT_OK(MoveBrokenFileAside(path_));
  EXPECT_EQ(Contents(broken), "second");
}

TEST_F(StoredFileTest, BrokenOnlyWhenTheSameFileFailsTwiceInARow) {
  const auto judge = [&](StoredFileJudge& judge, bool valid) {
    return judge.Judge(ReadStoredFile(path_, 5), valid);
  };
  using Judge = StoredFileJudge;
  {
    Judge j;
    EXPECT_EQ(judge(j, true), Judge::kMissing);
    Write("abc");
    EXPECT_EQ(judge(j, true), Judge::kGood);
    EXPECT_EQ(judge(j, false), Judge::kUnavailable);
    EXPECT_EQ(judge(j, false), Judge::kBroken);
  }
  {
    // Another file in between, as while it is being written.
    Judge j;
    EXPECT_EQ(judge(j, false), Judge::kUnavailable);
    Write("abcd");
    EXPECT_EQ(judge(j, false), Judge::kUnavailable);
    EXPECT_EQ(judge(j, true), Judge::kGood);
    EXPECT_EQ(judge(j, false), Judge::kUnavailable);
  }
  {
    // A failed read in between.
    Judge j;
    EXPECT_EQ(judge(j, false), Judge::kUnavailable);
    EXPECT_EQ(j.Judge(FileReading(), true), Judge::kUnavailable);
    EXPECT_EQ(judge(j, false), Judge::kUnavailable);
    EXPECT_EQ(judge(j, false), Judge::kBroken);
  }
  {
    Write("too large");
    Judge j;
    EXPECT_EQ(judge(j, true), Judge::kUnavailable);
    EXPECT_EQ(judge(j, true), Judge::kBroken);
  }
  {
    Write("");
    Judge j;
    EXPECT_EQ(judge(j, true), Judge::kUnavailable);
    EXPECT_EQ(judge(j, true), Judge::kMissing);
  }
}

}  // namespace
}  // namespace mozc
