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

#include "base/system_util.h"

#include <cstdint>
#include <cstring>
#include <string>

#include "absl/base/const_init.h"
#include "absl/base/no_destructor.h"
#include "absl/base/thread_annotations.h"
#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/status/status.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"
#include "base/const.h"
#include "base/environ.h"
#include "base/file_util.h"
#include "base/port.h"

#ifdef __ANDROID__
#include "base/android_util.h"
#endif  // __ANDROID__

#ifdef __APPLE__
#include <TargetConditionals.h>  // for TARGET_OS_*
#include <sys/stat.h>
#include <sys/sysctl.h>

#include <cerrno>

#include "base/mac/mac_util.h"
#endif  // __APPLE__

#include <pwd.h>
#include <sys/mman.h>
#include <unistd.h>

#include "absl/container/fixed_array.h"

namespace mozc {
namespace {

#if defined(MOZC_SERVER_DIR)
constexpr absl::string_view kMozcServerDir = MOZC_SERVER_DIR;
#else  // MOZC_SERVER_DIR
constexpr absl::string_view kMozcServerDir = "/usr/lib/mozc";
#endif  // MOZC_SERVER_DIR

#if defined(MOZC_DOCUMENT_DIR)
constexpr absl::string_view kMozcDocumentDir = MOZC_DOCUMENT_DIR;
#else  // MOZC_DOCUMENT_DIR
constexpr absl::string_view kMozcDocumentDir = "/usr/lib/mozc/documents";
#endif  // MOZC_DOCUMENT_DIR

class ProgramInvocationNameHolder final {
 public:
  static ProgramInvocationNameHolder *GetInstance() {
    static absl::NoDestructor<ProgramInvocationNameHolder> impl;
    return impl.get();
  }

  void Set(absl::string_view name) {
    absl::MutexLock l(mutex_);
    name_ = std::string(name);
  }

  std::string Get() const {
    absl::MutexLock l(mutex_);
    return name_;
  }

 private:
  friend class absl::NoDestructor<ProgramInvocationNameHolder>;

  ProgramInvocationNameHolder() = default;
  ~ProgramInvocationNameHolder() = default;

  std::string name_;
  mutable absl::Mutex mutex_;
};

class UserProfileDirectoryImpl final {
 public:
  static UserProfileDirectoryImpl *GetInstance() {
    static absl::NoDestructor<UserProfileDirectoryImpl> impl;
    return impl.get();
  }

  std::string GetDir();
  void SetDir(const std::string& dir);

 private:
  friend class absl::NoDestructor<UserProfileDirectoryImpl>;

  UserProfileDirectoryImpl() = default;
  ~UserProfileDirectoryImpl() = default;

  std::string GetUserProfileDirectory() const;

  std::string dir_;
  absl::Mutex mutex_;
};

std::string UserProfileDirectoryImpl::GetDir() {
  absl::MutexLock l(mutex_);
  if (!dir_.empty()) {
    return dir_;
  }
  const std::string dir = GetUserProfileDirectory();
  if (absl::Status s = FileUtil::CreateDirectory(dir);
      !s.ok() && !absl::IsAlreadyExists(s)) {
    LOG(ERROR) << "Failed to create directory: " << dir << ": " << s;
  }
  if (absl::Status s = FileUtil::DirectoryExists(dir); !s.ok()) {
    LOG(ERROR) << "User profile directory doesn't exist: " << dir << ": " << s;
  }

  dir_ = dir;
  return dir_;
}

void UserProfileDirectoryImpl::SetDir(const std::string& dir) {
  absl::MutexLock l(mutex_);
  dir_ = dir;
}

std::string UserProfileDirectoryImpl::GetUserProfileDirectory() const {
  if constexpr (port::IsChromeos()) {
    // TODO(toka): Must use passed in user profile dir which passed in. If mojo
    // platform the user profile is determined on runtime.
    // It's hack, the user profile dir should be passed in. Although the value
    // in NaCL platform is correct.
    return "/mutable";
  } else if constexpr (port::IsWasm()) {
    // Use a temporary directory as the data is not persisted.
    return "/tmp";
  } else if constexpr (port::IsAndroid()) {
    // For android, we do nothing here because user profile directory,
    // of which the path depends on active user,
    // is injected from Java layer.
    return "";
  } else {
#if defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE
    // On iOS, use Caches directory instead of Application Support directory
    // because the support directory doesn't exist by default.  Also, it is
    // backed up by iTunes and iCloud.
    return FileUtil::JoinPath({MacUtil::GetCachesDirectory(), kProductPrefix});

#elif defined(TARGET_OS_OSX) && TARGET_OS_OSX
    std::string dir = MacUtil::GetApplicationSupportDirectory();
#ifdef GOOGLE_JAPANESE_INPUT_BUILD
    dir = FileUtil::JoinPath(dir, "Google");
    // The permission of ~/Library/Application Support/Google seems to be 0755.
    // TODO(komatsu): nice to make a wrapper function.
    ::mkdir(dir.c_str(), 0755);
    return FileUtil::JoinPath(dir, "JapaneseInput");
#else   //  GOOGLE_JAPANESE_INPUT_BUILD
    return FileUtil::JoinPath(dir, kMacInstanceName);
#endif  //  GOOGLE_JAPANESE_INPUT_BUILD

#elif defined(__linux__)
    // Keep Mozcot's Linux profile separate from upstream Mozc.  In
    // particular, never adopt ~/.mozc even if it exists.  No automatic
    // migration of existing Mozc history or user dictionaries is performed.
    // https://specifications.freedesktop.org/basedir-spec/basedir-spec-latest.html
    const std::string home = Environ::GetEnv("HOME");
    if (home.empty()) {
      char buf[1024];
      struct passwd pw, *ppw;
      const uid_t uid = geteuid();
      CHECK_EQ(0, getpwuid_r(uid, &pw, buf, sizeof(buf), &ppw))
          << "Can't get passwd entry for uid " << uid << ".";
      CHECK_LT(0, strlen(pw.pw_dir))
          << "Home directory for uid " << uid << " is not set.";
      return FileUtil::JoinPath(pw.pw_dir, ".mozcot");
    }

    const std::string xdg_config_home = Environ::GetEnv("XDG_CONFIG_HOME");
    if (!xdg_config_home.empty()) {
      return FileUtil::JoinPath(xdg_config_home, "mozcot");
    }
    return FileUtil::JoinPath(home, ".config/mozcot");

#else  // Supported platforms
    LOG(ERROR) << "Undefined target platform.";
    return "";

#endif  // Platforms
  }
}

}  // namespace

std::string SystemUtil::GetUserProfileDirectory() {
  return UserProfileDirectoryImpl::GetInstance()->GetDir();
}

std::string SystemUtil::GetLoggingDirectory() {
#ifdef __APPLE__
  std::string dir = MacUtil::GetLoggingDirectory();
  if (absl::Status s = FileUtil::CreateDirectory(dir); !s.ok()) {
    LOG(ERROR) << s;
  }
  return dir;
#else   // __APPLE__
  return GetUserProfileDirectory();
#endif  // __APPLE__
}

void SystemUtil::SetUserProfileDirectory(const std::string& path) {
  UserProfileDirectoryImpl::GetInstance()->SetDir(path);
}

namespace {

ABSL_CONST_INIT absl::Mutex g_server_directory_for_testing_mutex(
    absl::kConstInit);

std::string& ServerDirectoryForTesting()
    ABSL_EXCLUSIVE_LOCKS_REQUIRED(g_server_directory_for_testing_mutex) {
  static absl::NoDestructor<std::string> directory;
  return *directory;
}

}  // namespace

void SystemUtil::SetServerDirectoryForTesting(absl::string_view path) {
  absl::MutexLock lock(g_server_directory_for_testing_mutex);
  ServerDirectoryForTesting() = std::string(path);
}

std::string SystemUtil::GetServerDirectory() {
  {
    absl::MutexLock lock(g_server_directory_for_testing_mutex);
    if (!ServerDirectoryForTesting().empty()) {
      return ServerDirectoryForTesting();
    }
  }
  if constexpr (port::IsLinuxBase() || port::IsWasm()) {
    return std::string(kMozcServerDir);
  }

#if defined(__APPLE__)
  return MacUtil::GetServerDirectory();

#else  // !__APPLE__
  return "";
#endif  // !__APPLE__
}

std::string SystemUtil::GetServerPath() {
  const std::string server_path = GetServerDirectory();
  // if server path is empty, return empty path
  if (server_path.empty()) {
    return "";
  }
  return FileUtil::JoinPath(server_path, kMozcServerName);
}

std::string SystemUtil::GetRendererPath() {
  const std::string server_path = GetServerDirectory();
  // if server path is empty, return empty path
  if (server_path.empty()) {
    return "";
  }
  return FileUtil::JoinPath(server_path, kMozcRenderer);
}

std::string SystemUtil::GetToolPath() {
  const std::string server_path = GetServerDirectory();
  // if server path is empty, return empty path
  if (server_path.empty()) {
    return "";
  }
  return FileUtil::JoinPath(server_path, kMozcTool);
}

std::string SystemUtil::GetDocumentDirectory() {
  if constexpr (port::IsLinuxBase()) {
    return std::string(kMozcDocumentDir);
  } else if constexpr (port::IsAppleBase()) {
    return GetServerDirectory();
  } else {
    return FileUtil::JoinPath(GetServerDirectory(), "documents");
  }
}

std::string SystemUtil::GetUserNameAsString() {
  int bufsize = sysconf(_SC_GETPW_R_SIZE_MAX);
  if (bufsize == -1) {
    // Not all linux systems have _SC_GETPW_R_SIZE_MAX.
    // e.g. musl libc returns -1.
    bufsize = 1024;
  }
  absl::FixedArray<char> buf(bufsize);
  struct passwd pw, *ppw;
  CHECK_EQ(0, getpwuid_r(geteuid(), &pw, buf.data(), buf.size(), &ppw));
  return pw.pw_name;
}

std::string SystemUtil::GetUserSidAsString() {
  return GetUserNameAsString();
}

std::string SystemUtil::GetDesktopNameAsString() {
#if defined(__linux__) || defined(__wasm__)
  return Environ::GetEnv("DISPLAY");
#endif  // __linux__ || __wasm__

#if defined(__APPLE__)
  return "";
#endif  // __APPLE__

}

// TODO(toshiyuki): move this to the initialization module and calculate
// version only when initializing.
std::string SystemUtil::GetOSVersionString() {
#if defined(__APPLE__)
  // TODO(toshiyuki): get more specific info
  return absl::StrCat("MacOSX ", MacUtil::GetOSVersionString());
#elif defined(__ANDROID__)
  return absl::StrCat("Android ",
                      AndroidUtil::GetSystemProperty(
                          AndroidUtil::kSystemPropertyOsVersion, "Unknown"));
#elif defined(__linux__)
  return "Linux";
#else   // !__APPLE__ && !__linux__
  return "Unknown";
#endif  // __APPLE__, __linux__
}

void SystemUtil::DisableIME() {
}

uint64_t SystemUtil::GetTotalPhysicalMemory() {

#if defined(__APPLE__)
  int mib[] = {CTL_HW, HW_MEMSIZE};
  uint64_t total_memory = 0;
  size_t size = sizeof(total_memory);
  const int error =
      sysctl(mib, std::size(mib), &total_memory, &size, nullptr, 0);
  if (error == -1) {
    const int error = errno;
    LOG(ERROR) << "sysctl with hw.memsize failed. " << "errno: " << error;
    return 0;
  }
  return total_memory;
#endif  // __APPLE__

#if defined(__linux__) || defined(__wasm__)
#if defined(_SC_PAGESIZE) && defined(_SC_PHYS_PAGES)
  const int32_t page_size = sysconf(_SC_PAGESIZE);
  const int32_t number_of_phyisical_pages = sysconf(_SC_PHYS_PAGES);
  if (number_of_phyisical_pages < 0) {
    // likely to be overflowed.
    LOG(FATAL) << number_of_phyisical_pages << ", " << page_size;
    return 0;
  }
  return static_cast<uint64_t>(number_of_phyisical_pages) * page_size;
#else   // defined(_SC_PAGESIZE) && defined(_SC_PHYS_PAGES)
  return 0;
#endif  // defined(_SC_PAGESIZE) && defined(_SC_PHYS_PAGES)
#endif  // __linux__ || __wasm__

  // If none of the above platforms is specified, the compiler raises an error
  // because of no return value.
}

void SystemUtil::SetProgramInvocationName(absl::string_view name) {
  ProgramInvocationNameHolder::GetInstance()->Set(name);
}

std::string SystemUtil::GetProgramRunfilesDirectory() {
  if constexpr (port::IsWasm()) {
    return "/";
  }
  const std::string name = ProgramInvocationNameHolder::GetInstance()->Get();
  if (name.empty()) {
    return "";
  }
  return absl::StrCat(name, ".runfiles");
}

}  // namespace mozc
