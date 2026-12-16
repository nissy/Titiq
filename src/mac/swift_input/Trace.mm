// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/Trace.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <mutex>

// The guest creates the private log only for the synthetic document.
// Reopening it also stops collection as soon as the guest moves the log.
void TitiqTrace(NSString *line) {
  static std::mutex lock;
  static unsigned long long sequence = 0;
  const int saved = errno;
  const std::lock_guard<std::mutex> guard(lock);
  NSString *path = [NSHomeDirectory()
      stringByAppendingPathComponent:@"Library/Caches/TitiqSwiftInputTrace.log"];
  const int fd = open(path.fileSystemRepresentation,
                      O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
  if (fd >= 0) {
    struct stat info = {};
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode) &&
        info.st_uid == getuid() && info.st_nlink == 1 &&
        (info.st_mode & 0777) == 0600 && info.st_size < 4 * 1024 * 1024) {
      dprintf(fd, "%d %llu %s\n", getpid(), ++sequence, line.UTF8String);
    }
    close(fd);
  }
  errno = saved;
}
