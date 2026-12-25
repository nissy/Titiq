// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/Trace.h"

#import <Carbon/Carbon.h>
#import <InputMethodKit/InputMethodKit.h>

#include <fcntl.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include <cerrno>
#include <mutex>
#include <string_view>

namespace {
bool IsTestGuest() {
  char model[128] = {};
  size_t size = sizeof(model);
  return sysctlbyname("hw.model", model, &size, nullptr, 0) == 0 &&
         std::string_view(model, size).substr(0, 10) == "VirtualMac" &&
         [NSUserName() isEqualToString:@"admin"] &&
         [NSHomeDirectory() isEqualToString:@"/Users/admin"];
}
}  // namespace

static void AppendTrace(NSString *line) {
  static const bool guest = IsTestGuest();
  if (!guest || IsSecureEventInputEnabled()) return;
  static std::mutex lock;
  static unsigned long long sequence = 0;
  const std::lock_guard<std::mutex> guard(lock);
  const int fd = open("/Users/admin/Library/Caches/TitiqSwiftInputTrace.log",
                      O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK);
  if (fd >= 0) {
    struct stat info = {};
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode) &&
        info.st_uid == getuid() && info.st_nlink == 1 &&
        (info.st_mode & 07777) == 0600 && info.st_size < 4 * 1024 * 1024 &&
        !IsSecureEventInputEnabled()) {
      dprintf(fd, "%d %llu %s\n", getpid(), ++sequence, line.UTF8String);
    }
    close(fd);
  }
}

#if TITIQ_SECURE_PROBE
int TitiqTraceSupportsProperty(id client, uint32_t tag) {
  @try {
    if (![client respondsToSelector:@selector(supportsProperty:)]) return -1;
    return [(id<IMKTextInput>)client supportsProperty:tag] ? 1 : 0;
  } @catch (NSException *) {
    return -1;
  }
}
#endif  // TITIQ_SECURE_PROBE

void TitiqTrace(NSString *line) {
  const int saved = errno;
  AppendTrace(line);
  errno = saved;
}
