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

#include "base/process.h"

#include <cstddef>
#include <cstdlib>
#include <memory>
#include <string>
#include <vector>

#include "absl/log/log.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_split.h"
#include "absl/strings/string_view.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "base/file_util.h"
#include "base/strings/pfchar.h"
#include "base/system_util.h"
#include "base/vlog.h"

#include <fcntl.h>
#include <signal.h>
#include <spawn.h>  // for posix_spawn().
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>

#ifdef __linux
#include <sys/types.h>
#endif  // __linux__

#ifdef __APPLE__
#include <crt_externs.h>

#include "base/mac/mac_process.h"
#endif  // __APPLE__

#ifdef __APPLE__
// We do not use the global environ variable because it is unavailable
// in Mac Framework/dynamic libraries.  Instead call _NSGetEnviron().
// See the "PROGRAMMING" section of http://goo.gl/4Hq0D for the
// detailed information.
static char** environ = *_NSGetEnviron();
#else
// Defined somewhere in libc. We can't pass nullptr as the 6th argument of
// posix_spawn() since Qt applications use (at least) DISPLAY and QT_IM_MODULE
// environment variables.
extern char** environ;
#endif  // !__APPLE__

namespace mozc {

#ifdef __APPLE__
namespace {
// Do not enumerate open descriptors: another thread may create one between
// enumeration and spawn. Darwin applies this allowlist in the child.
int SpawnWithStandardStreamsOnly(pid_t* pid, const char* path,
                                 char* const argv[]) {
  posix_spawnattr_t attr;
  int result = ::posix_spawnattr_init(&attr);
  if (result != 0) {
    return result;
  }
  posix_spawn_file_actions_t actions;
  result = ::posix_spawn_file_actions_init(&actions);
  if (result != 0) {
    ::posix_spawnattr_destroy(&attr);
    return result;
  }
  result = ::posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
  for (int fd = 0; result == 0 && fd <= STDERR_FILENO; ++fd) {
    const int flags = ::fcntl(fd, F_GETFD);
    if (flags < 0 && errno != EBADF) {
      result = errno;
    } else if (flags < 0 || (flags & FD_CLOEXEC) != 0) {
      // Keep missing/close-on-exec standard streams from becoming unrelated
      // descriptors in the child. Do not modify the parent's streams.
      result = ::posix_spawn_file_actions_addopen(
          &actions, fd, "/dev/null", fd == STDIN_FILENO ? O_RDONLY : O_WRONLY,
          0);
    } else {
      result = ::posix_spawn_file_actions_addinherit_np(&actions, fd);
    }
  }
  if (result == 0) {
    result = ::posix_spawn(pid, path, &actions, &attr, argv, environ);
  }
  ::posix_spawn_file_actions_destroy(&actions);
  ::posix_spawnattr_destroy(&attr);
  return result;
}
}  // namespace
#endif  // __APPLE__

bool Process::OpenBrowser(absl::string_view url) {
  // url must start with http:// or https:// or file://
  if (!url.starts_with("http://") && !url.starts_with("https://") &&
      !url.starts_with("file://")) {
    return false;
  }

#ifdef __linux__

#ifndef MOZC_BROWSER_COMMAND
  // xdg-open which uses kfmclient or gnome-open internally works both on KDE
  // and GNOME environments.
#define MOZC_BROWSER_COMMAND "/usr/bin/xdg-open"
#endif  // MOZC_BROWSER_COMMAND

  return SpawnProcess(MOZC_BROWSER_COMMAND, url);
#endif  // __linux__

#ifdef __APPLE__
  return MacProcess::OpenBrowserForMac(url);
#endif  // __APPLE__
  return false;
}

bool Process::SpawnProcess(absl::string_view path, absl::string_view arg,
                           size_t* pid) {
  return SpawnProcessWithFileDescriptorPolicy(
      path, arg, pid, FileDescriptorPolicy::kDefault);
}

bool Process::SpawnProcessWithFileDescriptorPolicy(
    absl::string_view path, absl::string_view arg, size_t* pid,
    FileDescriptorPolicy fd_policy) {
#ifndef __APPLE__
  if (fd_policy != FileDescriptorPolicy::kDefault) {
    return false;
  }
#endif  // !__APPLE__
  pfstring pf_path = to_pfstring(path);

#if defined(__wasm__) || defined(__ANDROID__)
  // Spawning processes is not supported in WASM or Android.
  return false;
#else  // __wasm__ || __ANDROID__

  const std::vector<std::string> arg_tmp =
      absl::StrSplit(arg, ' ', absl::SkipEmpty());
  auto argv = std::make_unique<const char*[]>(arg_tmp.size() + 2);
  argv[0] = pf_path.c_str();
  for (size_t i = 0; i < arg_tmp.size(); ++i) {
    argv[i + 1] = arg_tmp[i].c_str();
  }
  argv[arg_tmp.size() + 1] = nullptr;

  struct stat statbuf;
  if (::stat(pf_path.c_str(), &statbuf) != 0) {
    LOG(ERROR) << "Can't stat " << path << ": " << strerror(errno);
    return false;
  }
#ifdef __APPLE__
  // Check if the "path" is an application or not.  If it's an
  // application, do a special process using mac_process.mm.
  if (S_ISDIR(statbuf.st_mode) && path.size() > 4 && path.ends_with(".app")) {
    // LaunchServices does not expose the native spawn descriptor policy.
    if (fd_policy != FileDescriptorPolicy::kDefault) {
      return false;
    }
    // NSWorkspace opens an application without command line arguments.
    return MacProcess::OpenApplication(path);
  }
#endif  // __APPLE__

#ifdef __linux__
  // Do not call posix_spawn() for obviously bad path.
  if (!S_ISREG(statbuf.st_mode)) {
    LOG(ERROR) << "Not a regular file: " << path;
    return false;
  }
  if ((statbuf.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH)) == 0) {
    LOG(ERROR) << "Not a executable file: " << path;
    return false;
  }

  // We don't want to execute setuid/gid binaries for security reasons.
  if ((statbuf.st_mode & (S_ISUID | S_ISGID)) != 0) {
    LOG(ERROR) << "Can't execute setuid or setgid binaries: " << path;
    return false;
  }

  // Use simple heap corruption checker in child processes. This setenv() does
  // not affect current process behavior since Glibc never check the variable
  // after main().
  // (www.gnu.org/software/libc/manual/html_node/Heap-Consistency-Checking.html)
  constexpr int kOverwrite = 0;  // Do not overwrite.
  ::setenv("MALLOC_CHECK_", "2", kOverwrite);
#endif  // __linux__
  pid_t tmp_pid = 0;

  // Spawn new process.
  // NOTE:
  // posix_spawn returns 0 even if kMozcServer doesn't exist, because
  // the return value of posix_spawn is basically determined
  // by the return value of fork().
  const int result =
#ifdef __APPLE__
      fd_policy == FileDescriptorPolicy::kStandardStreamsOnly
          ? SpawnWithStandardStreamsOnly(
                &tmp_pid, pf_path.c_str(), const_cast<char* const*>(argv.get()))
          :
#endif  // __APPLE__
            ::posix_spawn(&tmp_pid, pf_path.c_str(), nullptr, nullptr,
                          const_cast<char* const*>(argv.get()), environ);
  if (result == 0) {
    MOZC_VLOG(1) << "posix_spawn: child pid is " << tmp_pid;
  } else {
    LOG(ERROR) << "posix_spawn failed: " << strerror(result);
  }

  if (pid != nullptr) {
    *pid = tmp_pid;
  }
  return result == 0;
#endif  // __wasm__ || __ANDROID__
}

bool Process::SpawnMozcProcess(absl::string_view filename,
                               absl::string_view arg, size_t* pid) {
  return Process::SpawnProcess(
      FileUtil::JoinPath(SystemUtil::GetServerDirectory(), filename), arg, pid);
}

bool Process::WaitProcess(size_t pid, int timeout) {
  if (pid == 0) {
    LOG(WARNING) << "pid is 0. ignored";
    return true;
  }

  if (timeout == 0) {
    LOG(ERROR) << "timeout is 0";
    return false;
  }

#if defined(__wasm__)
  // Process handling is not supported in WASM.
  return false;
#else   // __wasm__
  pid_t processe_id = static_cast<pid_t>(pid);
  constexpr int kPollingDuration = 250;
  int left_time = timeout < 0 ? 1 : timeout;
  while (left_time > 0) {
    absl::SleepFor(absl::Milliseconds(kPollingDuration));
    if (::kill(processe_id, 0) != 0) {
      if (errno == EPERM) {
        return false;  // access defined
      }
      return true;  // process not found
    }
    if (timeout > 0) {
      left_time -= kPollingDuration;
    }
  }

  LOG(ERROR) << pid << " didn't terminate within " << timeout << " msec";
  return false;
#endif  // __wasm__
}

bool Process::IsProcessAlive(size_t pid, bool default_result) {
  if (pid == 0) {
    return default_result;
  }

#if defined(__wasm__)
  // Process handling is not supported in WASM.
  return false;
#else  // __wasm__
  constexpr int kSig = 0;
  if (::kill(static_cast<pid_t>(pid), kSig) == -1) {
    if (errno == EPERM || errno == EINVAL) {
      // permission denied or invalid signal.
      return default_result;
    }
    return false;
  }

  return true;
#endif  // __wasm__
}

bool Process::IsThreadAlive(size_t thread_id, bool default_result) {
  // On Linux/Mac, there is no way to check the status of thread id from
  // other process.
  return default_result;
}

bool Process::LaunchErrorMessageDialog(absl::string_view error_type) {
#ifdef __APPLE__
  if (!MacProcess::LaunchErrorMessageDialog(error_type)) {
    LOG(ERROR) << "cannot error message dialog";
    return false;
  }
#endif  // __APPLE__

#if defined(__linux__) && !defined(__ANDROID__)
  constexpr char kMozcTool[] = "mozc_tool";
  const std::string arg =
      absl::StrCat("--mode=error_message_dialog --error_type=", error_type);
  size_t pid = 0;
  if (!Process::SpawnProcess(SystemUtil::GetToolPath(), arg, &pid)) {
    LOG(ERROR) << "cannot launch " << kMozcTool;
    return false;
  }
#endif  // __linux__ && !__ANDROID__

  return true;
}
}  // namespace mozc
