// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_IPC_FIXED_PEER_SOCKET_IO_H_
#define MOZC_IPC_FIXED_PEER_SOCKET_IO_H_

#include <poll.h>
#include <sys/socket.h>
#include <sys/types.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <span>

#include "ipc/fixed_peer_frame.h"

namespace mozc::ipc::fixed_peer_wire {

struct IoObservation {
  size_t bytes = 0;
  int poll_result = -2, poll_error = 0, poll_events = 0;
  ssize_t transfer_result = -2;
  int transfer_error = 0;
  bool deadline_elapsed = false;
};

inline bool Ready(int fd, short event, Deadline deadline, IoObservation* observed = nullptr) {
  while (Clock::now() < deadline) {
    const auto left =
        std::chrono::duration_cast<std::chrono::milliseconds>(deadline - Clock::now());
    const int ms = static_cast<int>(std::clamp(left, std::chrono::milliseconds(1),
        std::chrono::milliseconds(std::numeric_limits<int>::max())).count());
    pollfd poll_fd{fd, event, 0};
    const int result = poll(&poll_fd, 1, ms);
    const int error = result < 0 ? errno : 0;
    if (observed) {
      observed->poll_result = result;
      observed->poll_error = error;
      observed->poll_events = poll_fd.revents;
    }
    if (result == 1) return (poll_fd.revents & (event | POLLHUP)) != 0;
    if (result >= 0 || error != EINTR) return false;
  }
  if (observed) observed->deadline_elapsed = true;
  return false;
}

// Completing the unwritten/unread suffix is within one frame; this never
// starts a new call or rewinds an interrupted edit. Callers must ensure each
// syscall is nonblocking and suppresses SIGPIPE on send, using socket setup
// or per-call flags appropriate to their platform.
inline bool TransferWithFlags(int fd, std::span<uint8_t> frame, bool write, Deadline deadline,
                              int flags, bool* eof = nullptr, size_t* progress = nullptr,
                              IoObservation* observed = nullptr) {
  size_t done = 0;
  while (done < frame.size() && Ready(fd, write ? POLLOUT : POLLIN, deadline, observed)) {
    const ssize_t count = write ? send(fd, frame.data() + done, frame.size() - done, flags) :
                                  recv(fd, frame.data() + done, frame.size() - done, flags);
    const int error = count < 0 ? errno : 0;
    if (observed) {
      observed->transfer_result = count;
      observed->transfer_error = error;
    }
    if (count <= 0) {
      if (count < 0 && (error == EAGAIN || error == EINTR)) continue;
      if (eof && !write && count == 0) *eof = true;
      return false;
    }
    done += static_cast<size_t>(count);
    if (progress) *progress += static_cast<size_t>(count);
    if (observed) observed->bytes += static_cast<size_t>(count);
  }
  return done == frame.size();
}

// Existing callers own nonblocking sockets with SIGPIPE already suppressed.
inline bool Transfer(int fd, std::span<uint8_t> frame, bool write, Deadline deadline,
                     bool* eof = nullptr, size_t* progress = nullptr,
                     IoObservation* observed = nullptr) {
  return TransferWithFlags(fd, frame, write, deadline, 0, eof, progress, observed);
}

}  // namespace mozc::ipc::fixed_peer_wire

#endif  // MOZC_IPC_FIXED_PEER_SOCKET_IO_H_
