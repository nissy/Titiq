// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "base/stored_file.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cstddef>
#include <cstdio>
#include <optional>
#include <string>

#include "absl/cleanup/cleanup.h"
#include "absl/status/status.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "base/file_util.h"

namespace mozc {
namespace {

std::atomic<StoredFileCalls*> g_calls = nullptr;

StoredFileCalls& Calls() {
  static StoredFileCalls* const real = new StoredFileCalls();
  StoredFileCalls* calls = g_calls.load();
  return calls ? *calls : *real;
}

FileReading::Identity GetIdentity(const struct stat& info) {
#ifdef __APPLE__
  const timespec& modified = info.st_mtimespec;
#else   // __APPLE__
  const timespec& modified = info.st_mtim;
#endif  // __APPLE__
  return {.device = info.st_dev,
          .inode = info.st_ino,
          .size = info.st_size,
          .modified_sec = modified.tv_sec,
          .modified_nsec = modified.tv_nsec};
}

// open() also reports ENOENT for a dangling link or a folder that is gone,
// as when a disk is not connected.
bool IsCertainlyMissing(const std::string& path) {
  const std::string folder = FileUtil::Dirname(path);
  const int fd = Calls().Open(folder.empty() ? "." : folder.c_str(),
                              O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0);
  if (fd < 0) return false;
  ::close(fd);
  struct stat info;
  return ::lstat(path.c_str(), &info) != 0 && errno == ENOENT;
}

}  // namespace

int StoredFileCalls::Open(const char* path, int flags, mode_t mode) {
  return ::open(path, flags, mode);
}
ssize_t StoredFileCalls::Read(int fd, void* buffer, size_t size) {
  return ::read(fd, buffer, size);
}
ssize_t StoredFileCalls::Write(int fd, const void* buffer, size_t size) {
  return ::write(fd, buffer, size);
}
int StoredFileCalls::Rename(const char* from, const char* to) {
  return ::rename(from, to);
}
void StoredFileCalls::SetForUnitTest(StoredFileCalls* calls) {
  g_calls.store(calls);
}

FileReading ReadStoredFile(const std::string& path, size_t max_size) {
  FileReading reading;
  // O_NONBLOCK: a pipe in place of the file must not hold up the server.
  const int fd =
      Calls().Open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK, 0);
  if (fd < 0) {
    if (errno == ENOENT && IsCertainlyMissing(path)) {
      reading.result = FileReading::kMissing;
    }
    return reading;
  }
  const absl::Cleanup closer = [fd] { ::close(fd); };

  struct stat before;
  if (::fstat(fd, &before) != 0 || !S_ISREG(before.st_mode)) return reading;
  reading.identity = GetIdentity(before);
  const size_t size = static_cast<size_t>(before.st_size);
  if (size > max_size) {
    reading.result = FileReading::kTooLarge;
    return reading;
  }

  // One more byte than expected finds a file that is growing.
  std::string contents(size + 1, '\0');
  size_t total = 0;
  while (total < contents.size()) {
    const ssize_t n =
        Calls().Read(fd, contents.data() + total, contents.size() - total);
    if (n < 0 && errno == EINTR) continue;
    if (n < 0) return reading;
    if (n == 0) break;
    total += n;
  }
  struct stat after;
  if (total != size || ::fstat(fd, &after) != 0 ||
      GetIdentity(after) != reading.identity) {
    return reading;
  }
  contents.resize(size);
  reading.contents = std::move(contents);
  reading.result = FileReading::kRead;
  return reading;
}

absl::Status ReplaceStoredFile(const std::string& path,
                               absl::string_view contents, mode_t mode) {
  const std::string temporary = TemporaryFilePath(path);
  // One left by a crash can be read-only.
  if (::unlink(temporary.c_str()) != 0 && errno != ENOENT) {
    return absl::ErrnoToStatus(errno, "cannot remove the temporary file");
  }
  const int fd = Calls().Open(temporary.c_str(),
                              O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
  if (fd < 0) {
    return absl::ErrnoToStatus(errno, "cannot make the temporary file");
  }
  absl::Cleanup remover = [&temporary] { ::unlink(temporary.c_str()); };

  int error = 0;
  while (error == 0 && !contents.empty()) {
    const ssize_t n = Calls().Write(fd, contents.data(), contents.size());
    if (n > 0) {
      contents.remove_prefix(std::min<size_t>(n, contents.size()));
    } else if (n == 0 || errno != EINTR) {
      error = n == 0 ? EIO : errno;
    }
  }
  if (error == 0 && (::fsync(fd) != 0 || ::fchmod(fd, mode) != 0)) {
    error = errno;
  }
  if (::close(fd) != 0 && error == 0) error = errno;
  if (error != 0) {
    return absl::ErrnoToStatus(error, "cannot write the temporary file");
  }
  if (Calls().Rename(temporary.c_str(), path.c_str()) != 0) {
    return absl::ErrnoToStatus(errno, "cannot replace the file");
  }
  std::move(remover).Cancel();
  return absl::OkStatus();
}

std::string BrokenFilePath(absl::string_view path) {
  return absl::StrCat(path, ".broken");
}

std::string TemporaryFilePath(absl::string_view path) {
  return absl::StrCat(path, ".tmp");
}

bool IsSameFile(const std::string& path,
                const FileReading::Identity& identity) {
  struct stat info;
  return ::stat(path.c_str(), &info) == 0 && GetIdentity(info) == identity;
}

absl::Status MoveBrokenFileAside(const std::string& path) {
  if (::chmod(path.c_str(), 0600) != 0) {
    return absl::ErrnoToStatus(errno, "cannot change the mode");
  }
  if (Calls().Rename(path.c_str(), BrokenFilePath(path).c_str()) != 0) {
    return absl::ErrnoToStatus(errno, "cannot rename the broken file");
  }
  return absl::OkStatus();
}

absl::Status RemoveStoredFile(const std::string& path) {
  if (::unlink(path.c_str()) == 0) return absl::OkStatus();
  const int error = errno;
  if (error == ENOENT && IsCertainlyMissing(path)) return absl::OkStatus();
  return absl::ErrnoToStatus(error, absl::StrCat("cannot remove ", path));
}

StoredFileJudge::State StoredFileJudge::Judge(const FileReading& reading,
                                              bool valid) {
  const std::optional<Suspicion> previous = suspicion_;
  suspicion_.reset();
  switch (reading.result) {
    case FileReading::kMissing:
      return kMissing;
    case FileReading::kUnavailable:
      return kUnavailable;
    case FileReading::kRead:
      if (valid && !reading.contents.empty()) return kGood;
      break;
    case FileReading::kTooLarge:
      break;
  }
  const bool empty =
      reading.result == FileReading::kRead && reading.contents.empty();
  suspicion_ = {empty ? kMissing : kBroken, reading.identity};
  return suspicion_ == previous ? suspicion_->state : kUnavailable;
}

}  // namespace mozc
