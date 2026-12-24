// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_BASE_STORED_FILE_H_
#define MOZC_BASE_STORED_FILE_H_

#include <sys/types.h>

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>

#include "absl/status/status.h"
#include "absl/strings/string_view.h"

// Files that hold what the user has taught Titiq. A file that cannot be read
// now may be readable later, so it must never be taken for a missing one and
// replaced (#492).
namespace mozc {

// What one attempt to read a file found.
struct FileReading {
  enum Result {
    kMissing,      // Certainly not there.
    kRead,         // All bytes are in `contents`. They may still be wrong.
    kTooLarge,     // Larger than the limit. Not read.
    kUnavailable,  // Anything else: it may be readable later.
  };
  // Tells whether the file is the same as at another reading.
  struct Identity {
    dev_t device = 0;
    ino_t inode = 0;
    off_t size = 0;
    int64_t modified_sec = 0;
    int64_t modified_nsec = 0;
    bool operator==(const Identity&) const = default;
  };
  Result result = kUnavailable;
  std::string contents;
  Identity identity;
};

// Reads with ordinary reads. Mmap would turn a failed read into SIGBUS.
FileReading ReadStoredFile(const std::string& path, size_t max_size);

// Replaces `path` through a synchronized temporary file, so that the old
// contents stay when any step fails. `mode` is the final mode.
absl::Status ReplaceStoredFile(const std::string& path,
                               absl::string_view contents, mode_t mode = 0600);

// Where a broken file is kept. Only the latest one is kept.
std::string BrokenFilePath(absl::string_view path);
// The temporary file of ReplaceStoredFile().
std::string TemporaryFilePath(absl::string_view path);

// Whether the file is still the one of an earlier reading.
bool IsSameFile(const std::string& path, const FileReading::Identity& identity);

// Renames a broken file to BrokenFilePath(). Fails without changing `path`.
absl::Status MoveBrokenFileAside(const std::string& path);

// Fails also when the file may exist in a folder that is not there now.
absl::Status RemoveStoredFile(const std::string& path);

// Decides what a stored file is from consecutive readings.
class StoredFileJudge {
 public:
  enum State {
    kMissing,
    kGood,
    kBroken,
    // Not known yet. The file must not be touched.
    kUnavailable,
  };

  // `valid` tells whether contents that were read are correct. Broken contents
  // may be a file being written, so they count only when an unchanged file
  // gives the same answer twice in a row. Until then the file is unavailable.
  // An empty file is a missing one, by the same rule.
  State Judge(const FileReading& reading, bool valid);

 private:
  struct Suspicion {
    State state;
    FileReading::Identity identity;
    bool operator==(const Suspicion&) const = default;
  };
  std::optional<Suspicion> suspicion_;
};

// The system calls used above, replaced in tests to make them fail.
class StoredFileCalls {
 public:
  virtual ~StoredFileCalls() = default;
  virtual int Open(const char* path, int flags, mode_t mode);
  virtual ssize_t Read(int fd, void* buffer, size_t size);
  virtual ssize_t Write(int fd, const void* buffer, size_t size);
  virtual int Rename(const char* from, const char* to);

  // nullptr restores the real calls.
  static void SetForUnitTest(StoredFileCalls* calls);
};

}  // namespace mozc

#endif  // MOZC_BASE_STORED_FILE_H_
