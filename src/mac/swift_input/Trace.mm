// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/Trace.h"

#import <Carbon/Carbon.h>

#include <fcntl.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include <cerrno>
#include <mutex>
#include <string_view>

namespace {
bool IsDiagnosticTag(NSString *line) {
  // Exact ASCII vocabulary, not just a prefix check. In particular reject
  // legacy tags, extra fields and embedded newlines before opening the file.
  static NSRegularExpression *const allowed = [NSRegularExpression
      regularExpressionWithPattern:
          @"\\At221-v2 (?:"
          @"activation (?:entered|imk-accepted|imk-rejected|core-accepted|core-not-accepted|prepared|prepare-failed|deactivating|field-failed|settings-failed|bind-failed)|"
          @"input (?:received|imk-rejected|driver-rejected|inactive|preparing|unprepared|character|unmapped|other|handled|returned)|"
          @"consumed (?:yes|no|missing)|"
          @"kana (?:before|after) (?:direct|hiragana|fullKatakana|halfASCII|fullASCII|halfKatakana)|"
          @"converter (?:testKey|key|submit|resetContext|toggleKana|commitRaw|getStatus|turnOff|turnOn|"
          @"mode|correct|callback|candidate|reconvert|prepareUndo|undo) (?:not-dispatched|no-reply|sent|failed)|"
          @"mark (?:present|absent|unknown))\\z"
                            options:0
                              error:nullptr];
  return line && allowed &&
         [allowed numberOfMatchesInString:line options:0 range:NSMakeRange(0, line.length)] == 1;
}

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
  if (!guest || IsSecureEventInputEnabled() || !IsDiagnosticTag(line)) return;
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
      dprintf(fd, "%llu %s\n", ++sequence, line.UTF8String);
    }
    close(fd);
  }
}

void TitiqTrace(NSString *line) {
  const int saved = errno;
  AppendTrace(line);
  errno = saved;
}
