// Copyright 2026, Titiq authors.
// All rights reserved.

#ifndef MOZC_TESTING_FILE_SIZE_LIMIT_H_
#define MOZC_TESTING_FILE_SIZE_LIMIT_H_

#include <signal.h>
#include <sys/resource.h>
#include <sys/types.h>

#include <cstdlib>

namespace mozc::testing {

// Makes this process's file writes beyond `bytes` fail with EFBIG while the
// object lives, the way a full disk would fail them, without filling a disk.
// SIGXFSZ is ignored meanwhile so the failing write returns an error instead
// of ending the process. Both settings are restored on exit; a test process
// that cannot restore them aborts, so no later test runs under the limit.
// Nothing should log to a file inside the scope: such writes fail as well.
class ScopedFileSizeLimit {
 public:
  explicit ScopedFileSizeLimit(rlim_t bytes) {
    struct sigaction ignore = {};
    ignore.sa_handler = SIG_IGN;
    sigemptyset(&ignore.sa_mask);
    if (sigaction(SIGXFSZ, &ignore, &saved_action_) != 0) return;
    saved_signal_ = true;
    if (getrlimit(RLIMIT_FSIZE, &saved_limit_) != 0) return;
    rlimit limit = saved_limit_;
    limit.rlim_cur = bytes;
    ok_ = setrlimit(RLIMIT_FSIZE, &limit) == 0;
  }
  ~ScopedFileSizeLimit() {
    if (ok_ && setrlimit(RLIMIT_FSIZE, &saved_limit_) != 0) std::abort();
    if (saved_signal_ && sigaction(SIGXFSZ, &saved_action_, nullptr) != 0) {
      std::abort();
    }
  }
  ScopedFileSizeLimit(const ScopedFileSizeLimit&) = delete;
  ScopedFileSizeLimit& operator=(const ScopedFileSizeLimit&) = delete;

  bool ok() const { return ok_; }

 private:
  struct sigaction saved_action_ = {};
  rlimit saved_limit_ = {};
  bool saved_signal_ = false;
  bool ok_ = false;
};

}  // namespace mozc::testing

#endif  // MOZC_TESTING_FILE_SIZE_LIMIT_H_
