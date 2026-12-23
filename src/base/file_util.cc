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

#include "base/file_util.h"

#include <atomic>
#include <cerrno>
#include <cstddef>
#include <cstdio>
#include <cstring>
// Use <filesystem> for multi-platform compatibility.
#include <filesystem>  // NOLINT(build/c++17)
#include <ios>
#include <iterator>
#include <optional>
#include <string>
// Use <system_error> for std::filesystem::equivalent.
#include <system_error>  // NOLINT(build/c++11)
#include <utility>

#include "absl/base/casts.h"
#include "absl/log/log.h"
#include "absl/status/status.h"
#include "absl/status/statusor.h"
#include "absl/strings/resize_and_overwrite.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_format.h"
#include "absl/strings/str_replace.h"
#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "base/file_stream.h"
#include "base/mmap.h"
#include "base/port.h"
#include "base/strings/pfchar.h"

#include <sys/stat.h>
#include <unistd.h>

namespace {

constexpr char kFileDelimiter = '/';

}  // namespace

// Ad-hoc workaround against macro problem on Windows.
// On Windows, following macros, defined when you include <windows.h>,
// should be removed here because they affects the method name definition of
// Util class.
// TODO(yukawa): Use different method name if applicable.
#undef CreateDirectory
#undef RemoveDirectory
#undef CopyFile

namespace mozc {
namespace {

constinit static std::atomic<FileUtilInterface*> g_mock = nullptr;

}  // namespace

// Macro to reduce boilerplate for mock delegation.
// Each mockable method checks g_mock and delegates if non-null.
#define MAYBE_INVOKE_MOCK(method, ...)                                    \
  if (FileUtilInterface* mock = g_mock.load(std::memory_order_acquire)) { \
    return mock->method(__VA_ARGS__);                                     \
  }

absl::Status FileUtil::CreateDirectory(absl::string_view path) {
  MAYBE_INVOKE_MOCK(CreateDirectory, path);

  const pfstring pf_path = to_pfstring(path);

  // On Windows, this check is skipped to avoid freeze of the host application.
  // This platform dependent behavior is a temporary solution to avoid
  // freeze of the host application.
  // https://github.com/google/mozc/issues/1076
  //
  // If the path already exists, returns OkStatus and does nothing.
  if (const absl::Status status = DirectoryExists(path); status.ok()) {
    return absl::OkStatus();
  }

  if (::mkdir(pf_path.c_str(), 0700) != 0) {
    const int err = errno;
    return absl::ErrnoToStatus(err, "mkdir failed");
  }
  return absl::OkStatus();
}

absl::Status FileUtil::RemoveDirectory(absl::string_view dirname) {
  MAYBE_INVOKE_MOCK(RemoveDirectory, dirname);

  const pfstring pf_dirname = to_pfstring(dirname);

  if (::rmdir(pf_dirname.c_str()) != 0) {
    const int err = errno;
    return absl::ErrnoToStatus(err, "rmdir failed");
  }
  return absl::OkStatus();
}

absl::Status FileUtil::RemoveDirectoryIfExists(absl::string_view dirname) {
  absl::Status s = FileExists(dirname);
  if (s.ok()) {
    return RemoveDirectory(dirname);
  }
  if (absl::IsNotFound(s)) {
    return absl::OkStatus();
  }
  return s;
}

absl::Status FileUtil::Unlink(absl::string_view filename) {
  MAYBE_INVOKE_MOCK(Unlink, filename);

  const pfstring pf_filename = to_pfstring(filename);

  if (::unlink(pf_filename.c_str()) != 0) {
    const int err = errno;
    return absl::UnknownError(
        absl::StrFormat("unlink failed: errno = %d", err));
  }
  return absl::OkStatus();
}

absl::Status FileUtil::UnlinkIfExists(absl::string_view filename) {
  absl::Status s = FileExists(filename);
  if (s.ok()) {
    return Unlink(filename);
  }
  if (absl::IsNotFound(s)) {
    return absl::OkStatus();
  }
  return s;
}

void FileUtil::UnlinkOrLogError(absl::string_view filename) {
  if (absl::Status s = Unlink(filename); !s.ok()) {
    LOG(ERROR) << "Cannot unlink " << filename << ": " << s;
  }
}

absl::Status FileUtil::FileExists(absl::string_view filename) {
  MAYBE_INVOKE_MOCK(FileExists, filename);

  const pfstring pf_filename = to_pfstring(filename);

  struct stat s;
  if (::stat(pf_filename.c_str(), &s) == 0) {
    return absl::OkStatus();
  }
  const int err = errno;
  return absl::ErrnoToStatus(err, absl::StrCat("Cannot stat ", filename));
}

absl::Status FileUtil::DirectoryExists(absl::string_view dirname) {
  MAYBE_INVOKE_MOCK(DirectoryExists, dirname);

  const pfstring pf_dirname = to_pfstring(dirname);

  struct stat s;
  if (::stat(pf_dirname.c_str(), &s) == 0) {
    return S_ISDIR(s.st_mode)
               ? absl::OkStatus()
               : absl::NotFoundError("Path exists but it's not a directory");
  }
  const int err = errno;
  return absl::ErrnoToStatus(err, absl::StrCat("Cannot stat ", dirname));
}

absl::Status FileUtil::CopyFile(absl::string_view from, absl::string_view to) {
  MAYBE_INVOKE_MOCK(CopyFile, from, to);

  InputFileStream ifs(from, std::ios::binary);
  if (!ifs) {
    return absl::UnknownError(absl::StrCat("Can't open input file ", from));
  }

  OutputFileStream ofs(to, std::ios::binary | std::ios::trunc);
  if (!ofs) {
    return absl::UnknownError(absl::StrCat("Can't open output file ", to));
  }

  // TODO(taku): we have to check disk quota in advance.
  if (!(ofs << ifs.rdbuf())) {
    return absl::UnknownError("Can't write data");
  }
  ifs.close();
  ofs.close();

  return absl::OkStatus();
}

absl::StatusOr<bool> FileUtil::IsEqualFile(absl::string_view filename1,
                                           absl::string_view filename2) {
  MAYBE_INVOKE_MOCK(IsEqualFile, filename1, filename2);

  absl::StatusOr<Mmap> mmap1 = Mmap::Map(filename1, Mmap::READ_ONLY);
  if (!mmap1.ok()) {
    return std::move(mmap1).status();
  }
  absl::StatusOr<Mmap> mmap2 = Mmap::Map(filename2, Mmap::READ_ONLY);
  if (!mmap2.ok()) {
    return std::move(mmap2).status();
  }
  return mmap1->span() == mmap2->span();
}

absl::StatusOr<bool> FileUtil::IsEquivalent(absl::string_view filename1,
                                            absl::string_view filename2) {
  MAYBE_INVOKE_MOCK(IsEquivalent, filename1, filename2);

  // If either of filename1 or filename2 does not exist, an error is returned.
  // Because filesystem::equivalent on some environments returns false instead,
  // that case is checked here to keep the consistency.
  if (FileExists(filename1).ok() != FileExists(filename2).ok()) {
    return absl::UnknownError("No such file or directory");
  }

  const std::filesystem::path src = to_pfstring(filename1);
  const std::filesystem::path dst = to_pfstring(filename2);

  std::error_code error_code;
  if (bool is_equiv = std::filesystem::equivalent(src, dst, error_code);
      !error_code) {
    return is_equiv;
  }
  return absl::UnknownError(
      absl::StrCat(error_code.value(), " ", error_code.message()));
}

absl::Status FileUtil::AtomicRename(absl::string_view from,
                                    absl::string_view to) {
  MAYBE_INVOKE_MOCK(AtomicRename, from, to);

  const pfstring pf_from = to_pfstring(from);
  const pfstring pf_to = to_pfstring(to);

  // macOS: use rename(2), but rename(2) on macOS is not properly implemented,
  // atomic rename is POSIX spec though.
  // http://www.weirdnet.nl/apple/rename.html
  if (const int r = rename(pf_from.c_str(), pf_to.c_str()); r != 0) {
    const int err = errno;
    return absl::UnknownError(
        absl::StrFormat("errno(%d): %s", err, std::strerror(err)));
  }
  return absl::OkStatus();
}

absl::Status FileUtil::CreateHardLink(absl::string_view from,
                                      absl::string_view to) {
  MAYBE_INVOKE_MOCK(CreateHardLink, from, to);

  const std::filesystem::path src = to_pfstring(from);
  const std::filesystem::path dst = to_pfstring(to);

  std::error_code error_code;
  std::filesystem::create_hard_link(src, dst, error_code);
  if (error_code) {
    return absl::UnknownError(
        absl::StrCat(error_code.message(), " (code=", error_code.value(), ")"));
  }
  return absl::OkStatus();
}

std::string FileUtil::JoinPath(
    const absl::Span<const absl::string_view> components) {
  std::string output;
  for (const absl::string_view component : components) {
    if (component.empty()) {
      continue;
    }
    if (!output.empty() && output.back() != kFileDelimiter) {
      output.append(1, kFileDelimiter);
    }
    absl::StrAppend(&output, component);
  }
  return output;
}

// TODO(taku): what happens if filename == '/foo/bar/../bar/..
std::string FileUtil::Dirname(absl::string_view filename) {
  const size_t p = filename.find_last_of(kFileDelimiter);
  if (p == absl::string_view::npos) {
    return "";
  }
  return std::string(filename.substr(0, p));
}

std::string FileUtil::Basename(absl::string_view filename) {
  const size_t p = filename.find_last_of(kFileDelimiter);
  if (p == absl::string_view::npos) {
    return std::string(filename);
  }
  return std::string(filename.substr(p + 1));
}

std::string FileUtil::NormalizeDirectorySeparator(absl::string_view path) {
  if constexpr (port::IsWindows()) {
    constexpr absl::string_view kFileDelimiterForUnix = "/";
    constexpr absl::string_view kFileDelimiterForWindows = "\\";
    return absl::StrReplaceAll(
        path, {{kFileDelimiterForUnix, kFileDelimiterForWindows}});
  }
  return std::string(path);
}

absl::StatusOr<FileTimeStamp> FileUtil::GetModificationTime(
    absl::string_view filename) {
  MAYBE_INVOKE_MOCK(GetModificationTime, filename);

  const std::filesystem::path path = to_pfstring(filename);
  std::error_code error_code;
  const std::filesystem::file_time_type last_write_time =
      std::filesystem::last_write_time(path, error_code);
  if (error_code) {
    return absl::ErrnoToStatus(
        error_code.value(), absl::StrCat("last_write_time failed: ", filename,
                                         ": ", error_code.message()));
  }
  return last_write_time.time_since_epoch().count();
}

absl::StatusOr<std::string> FileUtil::ReadSymlink(absl::string_view filename) {
  MAYBE_INVOKE_MOCK(ReadSymlink, filename);

  const std::filesystem::path path = to_pfstring(filename);
  std::error_code error_code;
  const std::filesystem::path link_path =
      std::filesystem::read_symlink(path, error_code);
  if (error_code) {
    return absl::UnknownError(
        absl::StrCat(error_code.message(), " (code=", error_code.value(), ")"));
  }
  return link_path.string();
}

absl::StatusOr<std::optional<std::string>> FileUtil::GetContentsIfExists(
    absl::string_view filename) {
  const absl::Status exists = FileExists(filename);
  if (absl::IsNotFound(exists)) return std::nullopt;
  if (!exists.ok()) return exists;
  // FileExists() also succeeds for a directory.
  const absl::Status directory = DirectoryExists(filename);
  if (directory.ok()) {
    return absl::FailedPreconditionError(
        absl::StrCat("Is a directory: ", filename));
  }
  if (!absl::IsNotFound(directory)) return directory;
  absl::StatusOr<std::string> contents = GetContents(filename);
  if (!contents.ok()) {
    // Its code comes from errno, which can be left from an earlier call.
    return absl::UnavailableError(contents.status().message());
  }
  return *std::move(contents);
}

absl::StatusOr<std::string> FileUtil::GetContents(
    absl::string_view filename, std::ios_base::openmode mode) {
  InputFileStream ifs(filename, mode | std::ios::ate);
  if (ifs.fail()) {
    const int err = errno;
    return absl::ErrnoToStatus(err, absl::StrCat("Cannot open ", filename));
  }
  const ptrdiff_t size = ifs.tellg();
  if (size == -1) {
    const int err = errno;
    return absl::ErrnoToStatus(err, absl::StrCat("tellg failed: ", filename));
  }
  ifs.seekg(0, std::ios_base::beg);
  std::string content;
  if (mode & std::ios::binary) {
    absl::StringResizeAndOverwrite(
        content, size, [&](char* buf, size_t buf_size) {
          ifs.read(buf, buf_size);
          return absl::implicit_cast<size_t>(ifs.gcount());
        });
  } else {
    // In the text mode, the read size can be smaller than the file size as
    // "\r\n" can be translated to "\n" on Windows. Therefore, we just reserve a
    // buffer size and perform sequential read.
    content.reserve(size);
    content.assign(std::istreambuf_iterator<char>(ifs),
                   std::istreambuf_iterator<char>());
  }
  ifs.close();
  if (ifs.fail()) {
    const int err = errno;
    return absl::ErrnoToStatus(err, absl::StrCat("Cannot read ", filename,
                                                 " of size ", size, " bytes"));
  }
  return content;
}

absl::Status FileUtil::SetContents(absl::string_view filename,
                                   absl::string_view content,
                                   std::ios_base::openmode mode) {
  OutputFileStream ofs(filename, mode);
  if (ofs.fail()) {
    const int err = errno;
    return absl::ErrnoToStatus(err, absl::StrCat("Cannot open ", filename));
  }
  ofs << content;
  ofs.close();
  if (ofs.fail()) {
    const int err = errno;
    return absl::ErrnoToStatus(
        err,
        absl::StrCat("Cannot write ", content.size(), " bytes to ", filename));
  }
  return absl::OkStatus();
}

void FileUtil::SetMockForUnitTest(FileUtilInterface* mock) {
  g_mock.store(mock, std::memory_order_release);
}

#undef MAYBE_INVOKE_MOCK

}  // namespace mozc
