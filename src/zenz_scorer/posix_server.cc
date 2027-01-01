#include "zenz_scorer/posix_server.h"

#include <fcntl.h>
#include <poll.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <limits>
#include <string>
#include <string_view>
#include <utility>

#include "zenz/zenz_unix_socket_path.h"
#include "zenz/zenz_wire_protocol.h"

namespace mozc {
namespace zenz_scorer {
namespace {

using ::mozc::zenz::kZenzWireKindRequest;
using ::mozc::zenz::kZenzWireKindResponse;
using ::mozc::zenz::kZenzWireMagic;
using ::mozc::zenz::kZenzWireStatusError;
using ::mozc::zenz::kZenzWireStatusOk;
using ::mozc::zenz::kZenzWireStatusTimeout;
using ::mozc::zenz::kZenzWireMaxTokenInfoBytes;
using ::mozc::zenz::kZenzWireVersion;
using ::mozc::zenz::kZenzWireVersionTokenInfo;
using ::mozc::zenz::kZenzWireVersionVerify;
using ::mozc::zenz::kZenzWireMaxVerifyTargetBytes;
using ::mozc::zenz::ZenzWireVerifyHeader;
using ::mozc::zenz::ZenzWireRequestHeader;
using ::mozc::zenz::ZenzWireResponseHeader;
using ::mozc::zenz::ZenzWireTokenInfoHeader;

constexpr uint32_t kMaxPromptBytes = 8192;
constexpr uint32_t kMaxOutputChars = 256;
constexpr uint32_t kMaxVerifyTargetBytes = kZenzWireMaxVerifyTargetBytes;
// Production live-conversion requests normally carry their own much shorter
// deadline. This is only the defensive upper ceiling accepted by the local
// scorer, and must also permit bounded package/runtime verification on slower
// supported hosts.
constexpr uint32_t kMaxRequestTimeoutMsec = 30000;
constexpr uint32_t kMaxResponseValueBytes = 1024 * 1024;
constexpr uint32_t kMaxResponseDebugBytes = 64 * 1024;
constexpr int kHeaderReadTimeoutMsec = 5000;
constexpr int kResponseWriteTimeoutMsec = 1000;
constexpr char kTransientListenerErrorPrefix[] = "listener_transient_";
constexpr int kLockBusyRetries = 5;
constexpr int kLockBusyRetryIntervalMsec = 2;
// Connections waiting to be accepted. The scorer serves one at a time, and
// a client that gives up closes its connection, which still waits here until
// accepted; while one slow check runs, quick typing can leave several behind.
// A full queue refuses new connections, so leave room for such a run.
// The client's own deadline still bounds how long a waiting request matters.
constexpr int kListenBacklog = 32;
// How long to wait before accepting again after the process or system ran
// out of a resource, so that the failure does not spin.
constexpr int kAcceptRetryDelayMsec = 100;

using Clock = std::chrono::steady_clock;
using Deadline = Clock::time_point;

std::string ErrnoTag(const char* prefix) {
  return std::string(prefix) + "_errno_" + std::to_string(errno);
}

bool SetCloseOnExec(int fd) {
  const int flags = ::fcntl(fd, F_GETFD, 0);
  return flags >= 0 && ::fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0;
}

bool SetNonBlockingAndCloseOnExec(int fd) {
  if (!SetCloseOnExec(fd)) {
    return false;
  }
  const int flags = ::fcntl(fd, F_GETFL, 0);
  return flags >= 0 && ::fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

bool DisableSigPipe(int fd) {
#if defined(SO_NOSIGPIPE)
  const int enabled = 1;
  return ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled,
                      sizeof(enabled)) == 0;
#else
  static_cast<void>(fd);
  return true;
#endif
}

int RemainingMsec(Deadline deadline) {
  const auto remaining =
      std::chrono::duration_cast<std::chrono::milliseconds>(deadline -
                                                            Clock::now());
  if (remaining.count() <= 0) {
    return 0;
  }
  return static_cast<int>(std::min<int64_t>(
      std::max<int64_t>(1, remaining.count()),
      std::numeric_limits<int>::max()));
}

bool WaitForFd(int fd, short events, Deadline deadline, bool* timed_out) {
  while (true) {
    const int timeout_msec = RemainingMsec(deadline);
    if (timeout_msec == 0) {
      *timed_out = true;
      return false;
    }

    pollfd descriptor = {};
    descriptor.fd = fd;
    descriptor.events = events;
    const int result = ::poll(&descriptor, 1, timeout_msec);
    if (result > 0) {
      if ((descriptor.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0 &&
          (descriptor.revents & events) == 0) {
        return false;
      }
      return true;
    }
    if (result == 0) {
      *timed_out = true;
      return false;
    }
    if (errno != EINTR) {
      return false;
    }
  }
}

bool ReadAll(int fd, void* data, uint32_t size, Deadline deadline,
             bool* timed_out) {
  uint8_t* current = static_cast<uint8_t*>(data);
  uint32_t remaining = size;
  while (remaining > 0) {
    if (!WaitForFd(fd, POLLIN, deadline, timed_out)) {
      return false;
    }
    const ssize_t read_size = ::recv(fd, current, remaining, 0);
    if (read_size > 0) {
      current += read_size;
      remaining -= static_cast<uint32_t>(read_size);
      continue;
    }
    if (read_size == 0) {
      return false;
    }
    if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
      return false;
    }
  }
  return true;
}

int SendFlags() {
#if defined(MSG_NOSIGNAL)
  return MSG_NOSIGNAL;
#else
  return 0;
#endif
}

bool WriteAll(int fd, const void* data, uint32_t size, Deadline deadline,
              bool* timed_out) {
  const uint8_t* current = static_cast<const uint8_t*>(data);
  uint32_t remaining = size;
  while (remaining > 0) {
    if (!WaitForFd(fd, POLLOUT, deadline, timed_out)) {
      return false;
    }
    const ssize_t written =
        ::send(fd, current, remaining, SendFlags());
    if (written > 0) {
      current += written;
      remaining -= static_cast<uint32_t>(written);
      continue;
    }
    if (written == 0) {
      return false;
    }
    if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
      return false;
    }
  }
  return true;
}

bool EnsurePrivateDirectory(const std::string& directory,
                            std::string* error) {
  struct stat status = {};
  if (::lstat(directory.c_str(), &status) != 0) {
    if (errno != ENOENT) {
      *error = ErrnoTag("directory_lstat_failed");
      return false;
    }
    if (::mkdir(directory.c_str(), 0700) != 0) {
      *error = ErrnoTag("directory_mkdir_failed");
      return false;
    }
    if (::lstat(directory.c_str(), &status) != 0) {
      *error = ErrnoTag("directory_post_mkdir_lstat_failed");
      return false;
    }
  }

  if (!S_ISDIR(status.st_mode)) {
    *error = "directory_not_directory";
    return false;
  }
  if (status.st_uid != ::geteuid()) {
    *error = "directory_wrong_owner";
    return false;
  }
  if (::chmod(directory.c_str(), 0700) != 0) {
    *error = ErrnoTag("directory_chmod_failed");
    return false;
  }
  return true;
}

int OpenPrivateLockFile(const std::string& lock_path, std::string* error) {
  int flags = O_CREAT | O_RDWR;
#ifdef O_CLOEXEC
  flags |= O_CLOEXEC;
#endif
#ifdef O_NOFOLLOW
  flags |= O_NOFOLLOW;
#endif
  const int fd = ::open(lock_path.c_str(), flags, 0600);
  if (fd < 0) {
    *error = ErrnoTag("lock_open_failed");
    return -1;
  }
  if (!SetCloseOnExec(fd)) {
    *error = ErrnoTag("lock_cloexec_failed");
    ::close(fd);
    return -1;
  }

  struct stat status = {};
  if (::fstat(fd, &status) != 0 || !S_ISREG(status.st_mode) ||
      status.st_uid != ::geteuid()) {
    *error = "lock_invalid";
    ::close(fd);
    return -1;
  }
  if (::fchmod(fd, 0600) != 0) {
    *error = ErrnoTag("lock_chmod_failed");
    ::close(fd);
    return -1;
  }
  // A client checks with a shared lock, held for a moment, whether a scorer
  // is running (zenz_unix_socket_client.cc). Wait that moment out; a scorer
  // that holds the lock still ends this one within a few milliseconds.
  for (int attempt = 0;; ++attempt) {
    if (::flock(fd, LOCK_EX | LOCK_NB) == 0) {
      return fd;
    }
    if (errno == EINTR) {
      continue;
    }
    if (errno != EWOULDBLOCK || attempt >= kLockBusyRetries) {
      *error = errno == EWOULDBLOCK ? "lock_busy"
                                   : ErrnoTag("lock_flock_failed");
      ::close(fd);
      return -1;
    }
    ::poll(nullptr, 0, kLockBusyRetryIntervalMsec);
  }
}

bool RemoveOwnedSocket(const std::string& socket_path, bool require_socket,
                       std::string* error) {
  struct stat status = {};
  if (::lstat(socket_path.c_str(), &status) != 0) {
    if (errno == ENOENT) {
      return true;
    }
    *error = ErrnoTag("socket_lstat_failed");
    return false;
  }
  if (status.st_uid != ::geteuid()) {
    *error = "socket_wrong_owner";
    return false;
  }
  if (require_socket && !S_ISSOCK(status.st_mode)) {
    *error = "socket_path_not_socket";
    return false;
  }
  if (::unlink(socket_path.c_str()) != 0) {
    *error = ErrnoTag("socket_unlink_failed");
    return false;
  }
  return true;
}

bool SendResponse(int fd, uint32_t generation,
                  const PosixZenzResponse& response,
                  uint16_t version = kZenzWireVersion) {
  ZenzWireResponseHeader header = {};
  header.magic = kZenzWireMagic;
  header.version = version;
  header.kind = kZenzWireKindResponse;
  header.generation = generation;
  header.status = response.status;
  header.latency_msec = response.latency_msec;
  header.value_size = static_cast<uint32_t>(response.value.size());
  header.debug_size = static_cast<uint32_t>(response.debug.size());

  const Deadline deadline =
      Clock::now() + std::chrono::milliseconds(kResponseWriteTimeoutMsec);
  bool timed_out = false;
  if (!WriteAll(fd, &header, sizeof(header), deadline, &timed_out)) {
    return false;
  }
  const bool with_token_info = version == kZenzWireVersionTokenInfo ||
                               version == kZenzWireVersionVerify ||
                               version == zenz::kZenzWireVersionHomophones ||
                               version == zenz::kZenzWireVersionBatchVerify ||
                               version == zenz::kZenzWireVersionRerank;
  ZenzWireTokenInfoHeader token_info_header = {};
  if (with_token_info) {
    token_info_header.token_info_size =
        static_cast<uint32_t>(response.token_info.size());
    if (!WriteAll(fd, &token_info_header, sizeof(token_info_header),
                  deadline, &timed_out)) {
      return false;
    }
  }
  if (!response.value.empty() &&
      !WriteAll(fd, response.value.data(), header.value_size, deadline,
                &timed_out)) {
    return false;
  }
  if (!response.debug.empty() &&
      !WriteAll(fd, response.debug.data(), header.debug_size, deadline,
                &timed_out)) {
    return false;
  }
  return !with_token_info || response.token_info.empty() ||
         WriteAll(fd, response.token_info.data(),
                  token_info_header.token_info_size, deadline, &timed_out);
}

PosixZenzResponse ErrorResponse(const std::string& debug) {
  PosixZenzResponse response;
  response.status = kZenzWireStatusError;
  response.debug = debug;
  return response;
}

}  // namespace

PosixZenzScorerServer::PosixZenzScorerServer(
    std::string socket_path, PosixZenzBackend backend)
    : socket_path_(std::move(socket_path)), backend_(std::move(backend)) {}

PosixZenzScorerServer::~PosixZenzScorerServer() {
  ResetListener();
  ReleaseLock();
}

bool PosixZenzScorerServer::IsTransientListenerError(
    const std::string& error) {
  return error.rfind(kTransientListenerErrorPrefix, 0) == 0;
}

bool PosixZenzScorerServer::Lock(std::string* error) {
  if (error == nullptr) {
    return false;
  }
  error->clear();
  if (lock_fd_ >= 0) {
    return true;
  }

  if (!::mozc::zenz::IsValidZenzUnixSocketPath(socket_path_)) {
    *error = "invalid_socket_path";
    return false;
  }
  const size_t slash = socket_path_.find_last_of('/');
  if (slash == std::string::npos || slash == 0) {
    *error = "invalid_socket_directory";
    return false;
  }
  directory_path_ = socket_path_.substr(0, slash);
  lock_path_ = directory_path_ + "/scorer.lock";

  if (!EnsurePrivateDirectory(directory_path_, error)) {
    return false;
  }
  lock_fd_ = OpenPrivateLockFile(lock_path_, error);
  return lock_fd_ >= 0;
}

bool PosixZenzScorerServer::Start(std::string* error) {
  if (error == nullptr) {
    return false;
  }
  if (listen_fd_ >= 0) {
    *error = "already_started";
    return false;
  }
  const bool already_locked = lock_fd_ >= 0;
  if (!Lock(error)) {
    return false;
  }
  if (StartListener(error)) {
    return true;
  }
  ResetListener();
  // A caller that locked before Start may still be loading a model.
  if (!already_locked) {
    ReleaseLock();
  }
  return false;
}

bool PosixZenzScorerServer::StartListener(std::string* error) {
  if (!RemoveOwnedSocket(socket_path_, true, error)) {
    return false;
  }

  listen_fd_ = ::socket(AF_UNIX, SOCK_STREAM, 0);
  if (listen_fd_ < 0 || !SetCloseOnExec(listen_fd_) ||
      !DisableSigPipe(listen_fd_)) {
    *error = listen_fd_ < 0 ? ErrnoTag("socket_create_failed")
                            : ErrnoTag("socket_configure_failed");
    return false;
  }

  sockaddr_un address = {};
  address.sun_family = AF_UNIX;
  std::memcpy(address.sun_path, socket_path_.c_str(),
              socket_path_.size() + 1);
  const socklen_t address_length = static_cast<socklen_t>(
      offsetof(sockaddr_un, sun_path) + socket_path_.size() + 1);
#if defined(__APPLE__)
  address.sun_len = static_cast<uint8_t>(address_length);
#endif

  const mode_t old_umask = ::umask(0077);
  const int bind_result =
      ::bind(listen_fd_, reinterpret_cast<const sockaddr*>(&address),
             address_length);
  ::umask(old_umask);
  if (bind_result != 0) {
    *error = ErrnoTag("socket_bind_failed");
    return false;
  }
  // Snapshot the filesystem identity of the socket we just bound.  A
  // different socket may later occupy this pathname; ResetListener() must not
  // unlink that replacement.  This is an accidental-replacement guard, not a
  // security boundary against other processes running under the same UID.
  struct stat bound_socket = {};
  if (::lstat(socket_path_.c_str(), &bound_socket) != 0 ||
      !S_ISSOCK(bound_socket.st_mode) ||
      bound_socket.st_uid != ::geteuid()) {
    *error = "socket_post_bind_invalid";
    return false;
  }
  socket_device_ = bound_socket.st_dev;
  socket_inode_ = bound_socket.st_ino;
  owns_socket_path_ = true;

  if (::chmod(socket_path_.c_str(), 0600) != 0) {
    *error = ErrnoTag("socket_chmod_failed");
    return false;
  }
  if (::listen(listen_fd_, kListenBacklog) != 0) {
    *error = ErrnoTag("socket_listen_failed");
    return false;
  }
  return true;
}

bool PosixZenzScorerServer::ServeOne(int timeout_msec,
                                     std::string* error) {
  if (error == nullptr || listen_fd_ < 0) {
    return false;
  }
  error->clear();

  pollfd descriptor = {};
  descriptor.fd = listen_fd_;
  descriptor.events = POLLIN;
  int poll_result = 0;
  do {
    poll_result = ::poll(&descriptor, 1, std::max(0, timeout_msec));
  } while (poll_result < 0 && errno == EINTR);

  if (poll_result == 0) {
    return true;
  }
  if (poll_result < 0) {
    if (errno == EAGAIN || errno == ENOMEM) {
      *error = std::string(kTransientListenerErrorPrefix) + "poll_errno_" +
               std::to_string(errno);
      ::poll(nullptr, 0, std::clamp(timeout_msec, 0, kAcceptRetryDelayMsec));
      return true;
    }
    *error = ErrnoTag("listener_poll_failed");
    return false;
  }
  if ((descriptor.revents & POLLIN) == 0 &&
      (descriptor.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) {
    // The listening socket itself is broken; only a restart can recover.
    *error = "listener_poll_invalid";
    return false;
  }

  int client_fd = -1;
  do {
    client_fd = ::accept(listen_fd_, nullptr, nullptr);
  } while (client_fd < 0 && errno == EINTR);
  if (client_fd < 0) {
    const int accept_error = errno;
    switch (accept_error) {
      case EBADF:
      case EINVAL:
      case ENOTSOCK:
      case EOPNOTSUPP:
      case EFAULT:
        // The listening socket itself is unusable.
        *error = ErrnoTag("socket_accept_failed");
        return false;
      case ECONNABORTED:
      case EAGAIN:
#if EWOULDBLOCK != EAGAIN
      case EWOULDBLOCK:
#endif
        // The waiting connection went away; the next one is served.
        break;
      default:
        // EMFILE, ENFILE, ENOBUFS, ENOMEM and the like: the listener is fine
        // but cannot take a connection now. Stopping would reload the model
        // and leave Zenz unavailable for seconds. Wait a little so that a
        // connection still waiting (Linux keeps it; macOS drops it) does not
        // make the loop spin.
        ::poll(nullptr, 0, std::clamp(timeout_msec, 0, kAcceptRetryDelayMsec));
        break;
    }
    *error = std::string(kTransientListenerErrorPrefix) + "accept_errno_" +
             std::to_string(accept_error);
    return true;
  }
  // poll() deadlines are not enforceable with a blocking send() on an
  // accepted stream socket when the peer stops reading a large response.
  if (!SetNonBlockingAndCloseOnExec(client_fd) ||
      !DisableSigPipe(client_fd)) {
    // Only this connection is lost.
    *error = std::string(kTransientListenerErrorPrefix) +
             "client_configure_errno_" + std::to_string(errno);
    ::close(client_fd);
    return true;
  }

  const bool result = HandleClient(client_fd, error);
  ::close(client_fd);
  return result;
}

bool PosixZenzScorerServer::HandleClient(int client_fd,
                                         std::string* error) {
  const auto started = Clock::now();
  bool timed_out = false;
  ZenzWireRequestHeader header = {};
  const Deadline header_deadline =
      Clock::now() + std::chrono::milliseconds(kHeaderReadTimeoutMsec);
  if (!ReadAll(client_fd, &header, sizeof(header), header_deadline,
               &timed_out)) {
    *error = timed_out ? "request_header_timeout"
                       : "request_header_read_failed";
    return true;
  }

  if (header.magic == kZenzWireMagic && header.version == kZenzWireVersion &&
      header.kind == zenz::kZenzWireKindPrepareRerank && !header.generation &&
      !header.timeout_msec && !header.max_output_chars && !header.prompt_size) {
    PosixZenzRequest hint;
    hint.prepare_rerank = true;
    if (backend_) backend_(hint);
    PosixZenzResponse ack;
    ack.status = kZenzWireStatusOk;
    SendResponse(client_fd, 0, ack);
    return true;
  }

  if (header.magic == kZenzWireMagic && header.version == kZenzWireVersion &&
      header.kind == zenz::kZenzWireKindProbeHomophones && !header.generation &&
      !header.timeout_msec && !header.max_output_chars && !header.prompt_size) {
    PosixZenzResponse ack;
    ack.status = kZenzWireStatusOk;
    ack.value.assign(1, zenz::kZenzWireVersionHomophones);
    SendResponse(client_fd, 0, ack);
    return true;
  }
  const bool homophones = header.version == zenz::kZenzWireVersionHomophones;
  if (header.magic != kZenzWireMagic ||
      (!homophones && header.version != kZenzWireVersion &&
       header.version != kZenzWireVersionTokenInfo &&
       header.version != kZenzWireVersionVerify &&
       header.version != zenz::kZenzWireVersionBatchVerify &&
       header.version != zenz::kZenzWireVersionRerank) ||
      header.kind != kZenzWireKindRequest) {
    SendResponse(client_fd, header.generation,
                 ErrorResponse("bad_request_header"));
    return true;
  }
  const uint16_t version = header.version;
  if (header.prompt_size == 0 || header.prompt_size > kMaxPromptBytes) {
    SendResponse(client_fd, header.generation,
                 ErrorResponse(header.prompt_size == 0
                                   ? "empty_prompt"
                                   : "prompt_too_large"),
                 version);
    return true;
  }

  PosixZenzRequest request;
  request.generation = header.generation;
  request.timeout_msec = std::clamp<uint32_t>(
      header.timeout_msec == 0 ? kMaxRequestTimeoutMsec
                               : header.timeout_msec,
      50, kMaxRequestTimeoutMsec);
  request.max_output_chars = std::clamp<uint32_t>(
      header.max_output_chars == 0 ? kMaxOutputChars
                                   : header.max_output_chars,
      1, kMaxOutputChars);
  request.prompt.resize(header.prompt_size);
  request.stable_prefix =
      version == kZenzWireVersionVerify &&
      header.max_output_chars == zenz::kZenzVerifyStablePrefix;
  request.initial_space_batch =
      (version == kZenzWireVersionVerify || homophones) &&
      header.max_output_chars == zenz::kZenzVerifyPreload;
  request.prepare_rerank =
      request.stable_prefix || request.initial_space_batch ||
      ((version == kZenzWireVersionVerify || homophones) &&
       header.max_output_chars == zenz::kZenzVerifyLivePreload);
  request.rerank = version == zenz::kZenzWireVersionRerank;
  if (request.rerank) request.rerank_budget_msec = header.timeout_msec;
  const bool batch = version == zenz::kZenzWireVersionBatchVerify;
  request.verify = version == kZenzWireVersionVerify || request.rerank ||
                   batch || homophones;
  if (request.verify && zenz::IsZenzBranchId(header.max_output_chars))
    request.branch_id = header.max_output_chars;
  request.want_token_info =
      version == kZenzWireVersionTokenInfo || request.verify;

  const Deadline request_deadline =
      Clock::now() + std::chrono::milliseconds(request.timeout_msec);
  ZenzWireVerifyHeader verify_header = {};
  if (request.verify) {
    if (!ReadAll(client_fd, &verify_header, sizeof(verify_header),
                 request_deadline, &timed_out)) {
      SendResponse(client_fd, request.generation,
                   ErrorResponse(timed_out ? "verify_header_read_timeout"
                                           : "verify_header_read_failed"),
                   version);
      return true;
    }
    // An empty sentence asks only what the model writes after the prompt.
    if (verify_header.target_size > kMaxVerifyTargetBytes) {
      SendResponse(client_fd, request.generation,
                   ErrorResponse("verify_target_too_large"), version);
      return true;
    }
    request.verify_target.resize(verify_header.target_size);
  }
  if (!ReadAll(client_fd, request.prompt.data(), header.prompt_size,
               request_deadline, &timed_out) ||
      (request.verify && verify_header.target_size > 0 &&
       !ReadAll(client_fd, request.verify_target.data(),
                verify_header.target_size, request_deadline, &timed_out))) {
    SendResponse(client_fd, request.generation,
                 ErrorResponse(timed_out ? "prompt_read_timeout"
                                         : "prompt_read_failed"),
                 version);
    return true;
  }

  if (homophones) {
    std::string_view rest = request.verify_target;
    auto& choices = request.homophones;
    for (;;) {
      const auto pos = rest.find('\0');
      if (!request.prepare_rerank || rest.empty() || pos == 0 ||
          choices.size() >= zenz::kMaxHomophones ||
          (choices.empty() && pos == rest.npos)) {
        SendResponse(client_fd, request.generation,
                     ErrorResponse("invalid_homophones"), version);
        return true;
      }
      choices.emplace_back(rest.substr(0, pos));
      if (pos == rest.npos) break;
      rest.remove_prefix(pos + 1);
    }
    request.verify_target = choices.front();
  }
  if (batch) {
    auto& target = request.verify_target;
    const auto split = target.find('\0');
    if (!request.branch_id || split == target.npos || split == 0 ||
        split + 1 == target.size() ||
        target.find('\0', split + 1) != target.npos) {
      SendResponse(client_fd, request.generation,
                   ErrorResponse("invalid_verify_batch"), version);
      return true;
    }
    request.verify_alternative = target.substr(split + 1);
    target.resize(split);
  }

  // The synchronous backend can monitor peer closure while it waits for
  // the model. A disconnected client must not occupy the serial scorer.
  request.peer_fd = client_fd;
  PosixZenzResponse response =
      backend_ ? backend_(request)
               : ErrorResponse("backend_unavailable");
  if (response.status != kZenzWireStatusOk &&
      response.status != kZenzWireStatusError &&
      response.status != kZenzWireStatusTimeout) {
    response = ErrorResponse("backend_invalid_status");
  }
  if (response.value.size() > kMaxResponseValueBytes ||
      response.debug.size() > kMaxResponseDebugBytes) {
    response = ErrorResponse("backend_response_too_large");
  }
  if (!request.want_token_info ||
      response.token_info.size() > kZenzWireMaxTokenInfoBytes) {
    response.token_info.clear();
  }
  if (response.latency_msec == 0) {
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        Clock::now() - started);
    response.latency_msec = static_cast<uint32_t>(std::min<int64_t>(
        std::max<int64_t>(0, elapsed.count()),
        std::numeric_limits<uint32_t>::max()));
  }

  if (!SendResponse(client_fd, request.generation, response, version)) {
    *error = "response_write_failed";
  }
  return true;
}

void PosixZenzScorerServer::ResetListener() {
  if (listen_fd_ >= 0) {
    ::close(listen_fd_);
    listen_fd_ = -1;
  }
  if (owns_socket_path_) {
    struct stat current_socket = {};
    if (::lstat(socket_path_.c_str(), &current_socket) == 0 &&
        S_ISSOCK(current_socket.st_mode) &&
        current_socket.st_uid == ::geteuid() &&
        current_socket.st_dev == socket_device_ &&
        current_socket.st_ino == socket_inode_) {
      // The lstat/unlink pair is not atomic.  Same-UID adversarial races are
      // outside this guard's guarantee and require a separate threat model.
      ::unlink(socket_path_.c_str());
    }
    owns_socket_path_ = false;
    socket_device_ = 0;
    socket_inode_ = 0;
  }
}

void PosixZenzScorerServer::ReleaseLock() {
  if (lock_fd_ >= 0) {
    ::flock(lock_fd_, LOCK_UN);
    ::close(lock_fd_);
    lock_fd_ = -1;
  }
}

}  // namespace zenz_scorer
}  // namespace mozc
