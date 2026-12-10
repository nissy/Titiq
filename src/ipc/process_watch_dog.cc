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

#include "ipc/process_watch_dog.h"

#include <utility>

#include "absl/log/log.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/time.h"
#include "base/port.h"
#include "base/thread.h"

#include <errno.h>
#include <signal.h>

namespace mozc {

ProcessWatchDog::ProcessWatchDog(Handler handler)
    : handler_(std::move(handler)) {
  thread_ = Thread([this] { ThreadMain(); });
}

ProcessWatchDog::~ProcessWatchDog() {
  {
    absl::MutexLock l(mutex_);
    terminating_ = true;
    SignalControlOperation();
  }

  thread_.Join();
}

bool ProcessWatchDog::SetId(ProcessId process_id, ThreadId thread_id) {
  if constexpr (!port::IsWindows()) {
    LOG_IF(ERROR, thread_id != kUnknownThreadId)
        << "Linux/Mac don't allow to capture ThreadID";
  }

  absl::MutexLock l(mutex_);
  pid_ = process_id;
  tid_ = thread_id;

  return SignalControlOperation();
}

bool ProcessWatchDog::SignalControlOperation() {
  dirty_ = true;

  return true;
}

void ProcessWatchDog::ThreadMain() {
  // Polling-based watch-dog.
  // Unlike WaitForMultipleObjects on Windows, no event-driven API seems to be
  // available on Linux.
  // NOTE In theory, there may possibility that some other process
  // reuse same process id in 250ms or write to terminating_ stays
  // forever in another CPU's local cache.
  // TODO(team): use kqueue with EVFILT_PROC/NOTE_EXIT for Mac.
  while (true) {
    absl::MutexLock l(mutex_);
    // Read this as: sleep for 250ms, or return early if signaled.
    mutex_.AwaitWithTimeout(absl::Condition(&dirty_), absl::Milliseconds(250));
    dirty_ = false;

    if (terminating_) {
      return;
    }

    if (pid_ == kUnknownProcessId) {
      continue;
    }

    if (::kill(pid_, 0) != 0) {
      if (errno == EPERM) {
        handler_(SignalType::PROCESS_ACCESS_DENIED);
      } else if (errno == ESRCH) {
        // Since we are polling the process by nullptr signal,
        // it is essentially impossible to tell the process is not found
        // or terminated.
        handler_(SignalType::PROCESS_SIGNALED);
      } else {
        handler_(SignalType::PROCESS_ERROR);
      }

      pid_ = kUnknownProcessId;
    }
  }
}

}  // namespace mozc
