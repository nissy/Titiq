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

#include "base/file/temp_dir.h"

#include <cerrno>
#include <optional>
#include <string>
#include <utility>

#include "absl/log/log.h"
#include "absl/status/status.h"
#include "absl/status/statusor.h"
#include "base/environ.h"
#include "base/file/recursive.h"
#include "base/file_util.h"

#include <unistd.h>

namespace mozc {
namespace {

bool TryTempDirectory(const std::string &dir) {
  return FileUtil::DirectoryExists(dir).ok();
}

std::optional<std::string> TryTempEnv(const char *envname) {
  std::string env = Environ::GetEnv(envname);
  if (env.empty()) {
    return std::nullopt;
  }
  if (TryTempDirectory(env)) {
    return env;
  }
  return std::nullopt;
}

}  // namespace

TempFile::~TempFile() {
  if (keep_) {
    return;
  }
  const absl::Status s = FileUtil::UnlinkIfExists(path_);
  if (!s.ok()) {
    LOG(WARNING) << "Failed to remove temporary file (" << path_ << ") :" << s;
  }
}

namespace {
}  // namespace

TempDirectory::~TempDirectory() {
  if (keep_) {
    return;
  }
  const absl::Status s = file::DeleteRecursively(path_);
  if (!s.ok()) {
    LOG(WARNING) << "Failed to remove temporary directory (" << path_
                 << ") :" << s;
  }
}

TempDirectory TempDirectory::Default() {
  // Try TEST_TMPDIR first. This is set by Blaze.
  if (std::optional<std::string> tmpdir = TryTempEnv("TEST_TMPDIR"); tmpdir) {
    return TempDirectory(*std::move(tmpdir));
  }

  if (std::optional<std::string> tmpdir = TryTempEnv("TMPDIR"); tmpdir) {
    return TempDirectory(*std::move(tmpdir));
  }
  if (TryTempDirectory("/tmp")) {
    return TempDirectory("/tmp");
  }

#ifdef __ANDROID__
  // TODO(b/269706946): Android doesn't have /tmp. gtest seems to use /sdcard
  // instead, but ideally it should be obtained by getCacheDir().
  // https://developer.android.com/reference/android/content/ContextWrapper.html#getCacheDir()
  // TempDirectory is only used by native tools and unit tests, so we don't
  // need to worry about this for now.
  if (TryTempDirectory("/sdcard")) {
    return TempDirectory("/sdcard");
  }
#endif  // __ANDROID__

  // We ran out of options. Return the current directory as the best
  // alternative.
  char cwd[PATH_MAX];
  if (getcwd(cwd, sizeof(cwd)) != nullptr && TryTempDirectory(cwd)) {
    return TempDirectory(cwd);
  }

  return TempDirectory("");
}

absl::StatusOr<TempFile> TempDirectory::CreateTempFile() const {
  std::string temp_file = FileUtil::JoinPath(path_, "mozc-XXXXXX");  // six X's
  int fd = mkstemp(temp_file.data());
  if (fd < 0) {
    return absl::ErrnoToStatus(errno, "mkstemp failed");
  }
  if (close(fd) != 0) {
    return absl::ErrnoToStatus(errno, "close failed");
  }
  return TempFile(std::move(temp_file));
}

absl::StatusOr<TempDirectory> TempDirectory::CreateTempDirectory() const {
  std::string new_dir = FileUtil::JoinPath(path_, "mozc-XXXXXX");  // six X's
  if (mkdtemp(new_dir.data()) == nullptr) {
    return absl::ErrnoToStatus(errno, "mkdtemp failed");
  }
  return TempDirectory(std::move(new_dir), false);
}

}  // namespace mozc
