// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#include "storage/encrypted_string_storage.h"

#if defined(__APPLE__) || defined(__linux__)
#include <sys/resource.h>
#endif
#include <sys/stat.h>

#include <cerrno>
#include <csignal>
#include <cstddef>
#include <cstdlib>
#include <ios>
#include <iostream>
#include <memory>
#include <string>
#include <utility>

#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "base/file_stream.h"
#include "base/file_util.h"
#include "base/stored_file.h"
#include "base/system_util.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

#ifdef __APPLE__
#include "base/mac/mac_util.h"
#endif  // __APPLE__

namespace mozc {
namespace storage {

namespace {
#ifdef __ANDROID__
// Mock the encryption/decryption for android.
// For android, we use Java's library for encryption. However, we cannot use
// them, because we cannot launch JVM from native tests on Android.
class TestEncryptedStringStorage : public EncryptedStringStorage {
 public:
  explicit TestEncryptedStringStorage(absl::string_view filename)
      : EncryptedStringStorage(filename) {}

 protected:
  virtual bool Encrypt(absl::string_view salt, std::string* data) const {
    salt_ = salt;
    original_data_ = *data;
    *data = "123456789012345678901234567890";
    return true;
  }

  virtual bool Decrypt(absl::string_view salt, std::string* data) const {
    if (salt_ != salt) {
      return false;
    }
    CHECK_EQ(*data, "123456789012345678901234567890");
    *data = original_data_;
    return true;
  }

  mutable std::string salt_;
  mutable std::string original_data_;
};
#else   // __ANDROID__
typedef EncryptedStringStorage TestEncryptedStringStorage;
#endif  // __ANDROID__
}  // namespace

class EncryptedStringStorageTest : public testing::TestWithTempUserProfile {
 protected:
  void SetUp() override {
    filename_ = FileUtil::JoinPath(SystemUtil::GetUserProfileDirectory(),
                                   "encrypted_string_storage_for_test.db");

    storage_ = std::make_unique<TestEncryptedStringStorage>(filename_);
  }

  std::string filename_;
  std::unique_ptr<EncryptedStringStorage> storage_;
};

TEST_F(EncryptedStringStorageTest, SaveAndLoad) {
  const char* kData = "abcdefghijklmnopqrstuvwxyz";
  ASSERT_TRUE(storage_->Save(kData));

  std::string output;
  ASSERT_TRUE(storage_->Load(&output));

  EXPECT_EQ(output, kData);
}

TEST_F(EncryptedStringStorageTest, FailedRenameRemovesOnlyTemporaryFile) {
  ASSERT_TRUE(FileUtil::CreateDirectory(filename_).ok());
  EXPECT_FALSE(storage_->Save(std::string(17, 'a')));
  EXPECT_TRUE(FileUtil::DirectoryExists(filename_).ok());
  EXPECT_FALSE(FileUtil::FileExists(filename_ + ".tmp").ok());
}

#ifndef __ANDROID__
#if GTEST_HAS_DEATH_TEST && (defined(__APPLE__) || defined(__linux__))
TEST_F(EncryptedStringStorageTest, FailedWriteKeepsPreviousHistory) {
  const std::string original(17, 'a');
  ASSERT_TRUE(storage_->Save(original));

  // Limit only the child process. The salt alone is 32 bytes, so both a
  // buffered final flush and a large direct write must report failure.
  const rlimit limit = {12, 12};
  for (const int size : {8, 64 * 1024}) {
    SCOPED_TRACE(size);
    const std::string replacement(size, 'b');
    ASSERT_EXIT(
        {
          if (std::signal(SIGXFSZ, SIG_IGN) == SIG_ERR ||
              setrlimit(RLIMIT_FSIZE, &limit) != 0) {
            std::_Exit(2);
          }
          std::_Exit(storage_->Save(replacement) ? 1 : 0);
        },
        ::testing::ExitedWithCode(0), "");
    EXPECT_FALSE(FileUtil::FileExists(filename_ + ".tmp").ok());
    std::string restored;
    ASSERT_TRUE(storage_->Load(&restored));
    EXPECT_TRUE(restored == original);
  }

  const std::string retry(19, 'c');
  ASSERT_TRUE(storage_->Save(retry));
  std::string restored;
  ASSERT_TRUE(storage_->Load(&restored));
  EXPECT_TRUE(restored == retry);
}
#endif

// Note: On Android, we cannot check the behavior of Encryption because
// it depends on the JVM's behavior, which cannot be launched from native test.
TEST_F(EncryptedStringStorageTest, Encrypt) {
  const std::string original_data = "abcdefghijklmnopqrstuvwxyz";
  ASSERT_TRUE(storage_->Save(original_data));

  InputFileStream ifs(filename_, (std::ios::in | std::ios::binary));
  constexpr size_t kBufSize = 128;
  char buf[kBufSize];
  // |ifs.readsome(buf, kBufSize)| returns 0 on Visual C++ because
  // |ifs.rdbuf()->in_avail()| is still 0 just after the file is opened.
  // So we use 'read' and 'gcount' instead.
  ifs.read(buf, kBufSize);
  const size_t read_size = ifs.gcount();
  ifs.peek();
  ASSERT_TRUE(ifs.eof());
  const std::string result(buf, read_size);

  // Saved string is longer than original string since it has some data
  // used for encryption.
  EXPECT_LT(original_data.size(), result.size());
  EXPECT_TRUE(result.find(original_data) == std::string::npos);
}
#endif  // __ANDROID__

#ifndef __ANDROID__
// What the user has learned must survive a file or a password that cannot be
// read for a while, or was cut short (#492).
class EncryptedStringStorageStateTest : public EncryptedStringStorageTest {
 protected:
  using State = EncryptedStringStorage::State;

  void SetUp() override {
    EncryptedStringStorageTest::SetUp();
    key_ = FileUtil::JoinPath(SystemUtil::GetUserProfileDirectory(),
                              ".encrypt_key.db");
  }
  static std::string Contents(const std::string& path) {
    return FileUtil::GetContents(path).value_or("(none)");
  }
  static void Write(const std::string& path, const std::string& contents) {
    FileUtil::UnlinkIfExists(path).IgnoreError();
    ASSERT_TRUE(FileUtil::SetContents(path, contents).ok());
  }
  static void Remove(const std::string& path) {
    ASSERT_TRUE(FileUtil::UnlinkIfExists(path).ok());
  }
  // As at the start of the server.
  void Restart() {
    storage_ = std::make_unique<EncryptedStringStorage>(filename_);
  }
  State Read() {
    std::string output;
    return storage_->Read(&output, [](absl::string_view) { return true; });
  }
  std::string LoadAfterRestart() {
    Restart();
    std::string output;
    return storage_->Load(&output) ? output : "(not loaded)";
  }

  std::string key_;
};

TEST_F(EncryptedStringStorageStateTest, UnreadableFileIsNotReplaced) {
  ASSERT_TRUE(storage_->Save("old"));
  const std::string original = Contents(filename_);

  ASSERT_EQ(::chmod(filename_.c_str(), 0), 0);
  Restart();
  std::string output;
  EXPECT_FALSE(storage_->Load(&output));
  EXPECT_FALSE(storage_->Save("new"));

  ASSERT_EQ(::chmod(filename_.c_str(), 0600), 0);
  EXPECT_EQ(Contents(filename_), original);
  EXPECT_EQ(LoadAfterRestart(), "old");
}

TEST_F(EncryptedStringStorageStateTest, UnreadableKeyIsNotReplaced) {
  ASSERT_TRUE(storage_->Save("old"));
  const std::string original = Contents(filename_);
  const std::string key = Contents(key_);

  ASSERT_EQ(::chmod(key_.c_str(), 0), 0);
  Restart();
  std::string output;
  EXPECT_FALSE(storage_->Load(&output));
  EXPECT_FALSE(storage_->Load(&output));
  EXPECT_FALSE(storage_->Save("new"));

  ASSERT_EQ(::chmod(key_.c_str(), 0400), 0);
  EXPECT_EQ(Contents(filename_), original);
  EXPECT_EQ(Contents(key_), key);
  EXPECT_EQ(LoadAfterRestart(), "old");
}

// Another reading may still be under way when the contents are in use.
TEST_F(EncryptedStringStorageStateTest, LateFailureToReadDoesNotStopSaving) {
  ASSERT_TRUE(storage_->Save("old"));
  for (const bool saved : {false, true}) {
    SCOPED_TRACE(saved);
    Restart();
    ASSERT_EQ(Read(), State::kLoaded);
    if (saved) {
      ASSERT_TRUE(storage_->Save("old"));
    }
    ASSERT_EQ(::chmod(filename_.c_str(), 0), 0);
    EXPECT_EQ(Read(), State::kUnavailable);
    EXPECT_TRUE(storage_->Save("new"));
    EXPECT_EQ(LoadAfterRestart(), "new");
  }

  Remove(filename_);
  Restart();
  ASSERT_EQ(Read(), State::kMissing);
  ASSERT_TRUE(storage_->PrepareForNew());
  Write(filename_, "broken");
  EXPECT_EQ(Read(), State::kSuspected);
  EXPECT_TRUE(storage_->Save("newer"));
  EXPECT_EQ(LoadAfterRestart(), "newer");
}

TEST_F(EncryptedStringStorageStateTest, KeyLostWhileRunningIsWrittenBack) {
  ASSERT_TRUE(storage_->Save("old"));
  std::string output;
  ASSERT_TRUE(storage_->Load(&output));

  for (const absl::string_view lost : {"missing", "empty", "broken"}) {
    SCOPED_TRACE(lost);
    Remove(key_);
    if (lost != "missing") Write(key_, lost == "empty" ? "" : "broken");
    ASSERT_TRUE(storage_->Save("new"));
    EXPECT_EQ(LoadAfterRestart(), "new");
  }
}

TEST_F(EncryptedStringStorageStateTest, FailedSaveAfterLosingTheKey) {
  ASSERT_TRUE(storage_->Save("old"));
  std::string output;
  ASSERT_TRUE(storage_->Load(&output));
  Remove(key_);

  class FailFile : public StoredFileCalls {
   public:
    explicit FailFile(std::string path) : path_(std::move(path)) {
      SetForUnitTest(this);
    }
    ~FailFile() override { SetForUnitTest(nullptr); }
    int Rename(const char* from, const char* to) override {
      if (path_ != to) return StoredFileCalls::Rename(from, to);
      errno = EIO;
      return -1;
    }

   private:
    const std::string path_;
  };
  {
    FailFile fail(filename_);
    EXPECT_FALSE(storage_->Save("new"));
  }
  EXPECT_EQ(LoadAfterRestart(), "old");

  // Without its key on the disk the file would be lost.
  ASSERT_TRUE(storage_->Load(&output));
  Remove(key_);
  {
    FailFile fail(key_);
    EXPECT_FALSE(storage_->Save("new"));
  }
  ASSERT_TRUE(storage_->Save("newer"));
  EXPECT_EQ(LoadAfterRestart(), "newer");
}

TEST_F(EncryptedStringStorageStateTest, NothingIsBrokenWithoutSerialNumber) {
  ASSERT_TRUE(storage_->Save("old"));
#ifdef __APPLE__
  MacUtil::SetSerialNumberForUnitTest("");
  Restart();
  EXPECT_EQ(Read(), State::kUnavailable);
  EXPECT_EQ(Read(), State::kUnavailable);
  EXPECT_FALSE(storage_->PrepareForNew());
  EXPECT_FALSE(storage_->Save("new"));
  MacUtil::SetSerialNumberForUnitTest(nullptr);
#endif  // __APPLE__
  EXPECT_EQ(Read(), State::kLoaded);
}

// The rows of the table in the design: what is done before the first save.
// The state of the key, that of the file, and what is left of them.
TEST_F(EncryptedStringStorageStateTest, NewFileAfterEachState) {
  const std::string old_key_copy = "copy of an earlier key";
  enum Before { kNone, kEmpty, kGood, kBad };
  struct Row {
    Before key;
    Before file;
    State expected;
    bool file_kept;
    bool key_kept;    // As it was, under the other name.
    bool key_copied;  // The key in use can read the kept file.
    bool old_copy_kept;
  };
  for (const Row& row : {
           Row{kGood, kNone, State::kMissing, false, false, false, true},
           Row{kGood, kEmpty, State::kMissing, false, false, false, true},
           Row{kGood, kBad, State::kBroken, true, true, true, false},
           Row{kNone, kNone, State::kMissing, false, false, false, true},
           Row{kEmpty, kNone, State::kMissing, false, false, false, true},
           Row{kBad, kNone, State::kMissing, false, true, false, false},
           Row{kNone, kGood, State::kBroken, true, false, false, false},
           Row{kNone, kBad, State::kBroken, true, false, false, false},
           Row{kBad, kGood, State::kBroken, true, true, false, false},
           Row{kBad, kBad, State::kBroken, true, true, false, false},
       }) {
    SCOPED_TRACE(absl::StrCat("key ", row.key, " file ", row.file));
    for (const std::string& path :
         {filename_, key_, BrokenFilePath(filename_), BrokenFilePath(key_)}) {
      Remove(path);
    }
    Restart();
    ASSERT_TRUE(storage_->Save("old"));
    const auto make = [](Before before, const std::string& path) {
      if (before == kGood) return;
      Remove(path);
      if (before != kNone) {
        Write(path, before == kEmpty ? "" : std::string(100, 'x'));
      }
    };
    make(row.key, key_);
    make(row.file, filename_);
    const std::string file = Contents(filename_);
    const std::string key = Contents(key_);
    Write(BrokenFilePath(key_), old_key_copy);

    // The start of the server, and the reading right before the save.
    Restart();
    const bool certain = row.expected == State::kMissing && row.file == kNone &&
                         row.key != kBad && row.key != kEmpty;
    EXPECT_EQ(Read(), certain ? State::kMissing : State::kSuspected);
    EXPECT_EQ(Contents(filename_), file);
    EXPECT_EQ(Contents(key_), key);
    if (!certain) EXPECT_FALSE(storage_->Save("new"));
    ASSERT_EQ(Read(), row.expected);
    ASSERT_TRUE(storage_->PrepareForNew());
    ASSERT_TRUE(storage_->Save("new"));

    EXPECT_EQ(Contents(BrokenFilePath(filename_)),
              row.file_kept ? file : "(none)");
    const std::string kept_key = Contents(BrokenFilePath(key_));
    EXPECT_EQ(kept_key != "(none)" && kept_key == key, row.key_kept);
    EXPECT_EQ(kept_key == old_key_copy, row.old_copy_kept);
    EXPECT_EQ(kept_key == Contents(key_), row.key_copied);
    EXPECT_EQ(LoadAfterRestart(), "new");
  }
}

TEST_F(EncryptedStringStorageStateTest, FailedRenameOfABrokenFile) {
  ASSERT_TRUE(storage_->Save("old"));
  const std::string broken(100, 'x');
  Write(filename_, broken);
  Restart();
  Read();
  ASSERT_EQ(Read(), State::kBroken);
  // Saving over it is refused until it has been put aside.
  EXPECT_FALSE(storage_->Save("new"));

  // A folder that is not empty cannot be replaced.
  const std::string folder = BrokenFilePath(filename_);
  ASSERT_TRUE(FileUtil::CreateDirectory(folder).ok());
  Write(FileUtil::JoinPath(folder, "x"), "x");
  EXPECT_FALSE(storage_->PrepareForNew());
  EXPECT_FALSE(storage_->Save("new"));
  EXPECT_EQ(Contents(filename_), broken);
}

TEST_F(EncryptedStringStorageStateTest, ErasedFileIsNotReadAgain) {
  ASSERT_TRUE(storage_->Save("old"));
  Write(BrokenFilePath(filename_), "broken");
  Write(BrokenFilePath(key_), "key");
  EXPECT_TRUE(storage_->Erase());
  EXPECT_EQ(Contents(filename_), "(none)");
  EXPECT_EQ(Contents(BrokenFilePath(filename_)), "(none)");
  EXPECT_EQ(Contents(BrokenFilePath(key_)), "(none)");
  ASSERT_TRUE(storage_->Save("new"));
  EXPECT_EQ(LoadAfterRestart(), "new");

#ifdef __APPLE__
  // The file that could not be removed is replaced by the next save.
  ASSERT_EQ(::chflags(filename_.c_str(), UF_IMMUTABLE), 0);
  EXPECT_FALSE(storage_->Erase());
  EXPECT_EQ(Read(), State::kUnavailable);
  EXPECT_FALSE(storage_->Save("newer"));
  ASSERT_EQ(::chflags(filename_.c_str(), 0), 0);
  EXPECT_EQ(Read(), State::kUnavailable);
  EXPECT_TRUE(storage_->Save("newest"));
  EXPECT_EQ(LoadAfterRestart(), "newest");
#endif  // __APPLE__
}

// The password is found to be broken only after the file was erased.
TEST_F(EncryptedStringStorageStateTest, EraseBeforeReading) {
  ASSERT_TRUE(storage_->Save("old"));
  Remove(key_);
  Write(key_, "broken");
  Restart();
  ASSERT_EQ(::chmod(key_.c_str(), 0), 0);
  EXPECT_TRUE(storage_->Erase());
  ASSERT_EQ(::chmod(key_.c_str(), 0600), 0);
  EXPECT_FALSE(storage_->Save("new"));  // The key was read only once.
  EXPECT_TRUE(storage_->Save("new"));
  // The broken key is not kept: what it was for was erased.
  EXPECT_EQ(Contents(BrokenFilePath(key_)), "(none)");
  EXPECT_EQ(LoadAfterRestart(), "new");
}

// The server may stop before anything is saved again.
TEST_F(EncryptedStringStorageStateTest, EraseLeavesNoBrokenKeyToTheNextStart) {
  ASSERT_TRUE(storage_->Save("old"));
  const std::string key = Contents(key_);
  Restart();
  EXPECT_TRUE(storage_->Erase());
  EXPECT_EQ(Contents(key_), key);  // It can be used.

  Remove(key_);
  Write(key_, "broken");
#ifdef __APPLE__
  MacUtil::SetSerialNumberForUnitTest("");
  Restart();
  EXPECT_TRUE(storage_->Erase());
  EXPECT_EQ(Contents(key_), "broken");  // It cannot be checked now.
  MacUtil::SetSerialNumberForUnitTest(nullptr);
#endif  // __APPLE__

  Restart();
  EXPECT_TRUE(storage_->Erase());
  Restart();
  EXPECT_EQ(Read(), State::kMissing);
  ASSERT_TRUE(storage_->PrepareForNew());
  ASSERT_TRUE(storage_->Save("new"));
  EXPECT_EQ(Contents(BrokenFilePath(key_)), "(none)");
  EXPECT_EQ(LoadAfterRestart(), "new");
}

TEST_F(EncryptedStringStorageStateTest, ContentsAreCheckedByTheOwner) {
  ASSERT_TRUE(storage_->Save("old"));
  std::string output;
  const auto wrong = [](absl::string_view) { return false; };
  EXPECT_EQ(storage_->Read(&output, wrong), State::kSuspected);
  EXPECT_EQ(storage_->Read(&output, wrong), State::kBroken);
  EXPECT_EQ(Read(), State::kLoaded);
}
#endif  // __ANDROID__

}  // namespace storage
}  // namespace mozc
