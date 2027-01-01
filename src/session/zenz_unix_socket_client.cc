#include "session/zenz_unix_socket_client.h"

#include <fcntl.h>
#include <poll.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <charconv>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <optional>
#include <string>
#include <string_view>
#include <utility>

#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "zenz/zenz_token_info.h"
#include "zenz/zenz_unix_socket_path.h"
#include "zenz/zenz_wire_protocol.h"

#if defined(__APPLE__)
#include <bsm/libbsm.h>
#include <libproc.h>

#include <climits>
#endif  // __APPLE__

namespace mozc {
namespace session {
namespace {

using ::mozc::zenz::kZenzWireKindRequest;
using ::mozc::zenz::kZenzWireKindResponse;
using ::mozc::zenz::kZenzWireMagic;
using ::mozc::zenz::kZenzWireStatusOk;
using ::mozc::zenz::kZenzWireStatusTimeout;
using ::mozc::zenz::kZenzWireMaxTokenInfoBytes;
using ::mozc::zenz::kZenzWireVersion;
using ::mozc::zenz::kZenzWireVersionVerify;
using ::mozc::zenz::kZenzWireMaxVerifyTargetBytes;
using ::mozc::zenz::ZenzWireVerifyHeader;
using ::mozc::zenz::ZenzWireRequestHeader;
using ::mozc::zenz::ZenzWireResponseHeader;
using ::mozc::zenz::ZenzWireTokenInfoHeader;

constexpr uint32_t kMaxResponseValueBytes = 1024 * 1024;
constexpr uint32_t kMaxResponseDebugBytes = 64 * 1024;

class ScopedFd {
 public:
  explicit ScopedFd(int fd) : fd_(fd) {}
  ~ScopedFd() {
    if (fd_ >= 0) {
      ::close(fd_);
    }
  }

  ScopedFd(const ScopedFd&) = delete;
  ScopedFd& operator=(const ScopedFd&) = delete;

  int get() const { return fd_; }
  void Reset(int fd) {
    if (fd_ >= 0) ::close(fd_);
    fd_ = fd;
  }

 private:
  int fd_;
};

bool IsCancelled(int fd) {
  pollfd descriptor = {};
  descriptor.fd = fd;
  descriptor.events = POLLIN;
  return ::poll(&descriptor, 1, 0) > 0;
}

int RemainingTimeoutMsec(absl::Time deadline) {
  const absl::Duration remaining = deadline - absl::Now();
  if (remaining <= absl::ZeroDuration()) {
    return 0;
  }
  const int64_t remaining_msec =
      std::max<int64_t>(1, absl::ToInt64Milliseconds(remaining));
  return static_cast<int>(std::min<int64_t>(
      remaining_msec, std::numeric_limits<int>::max()));
}

bool WaitForFd(int fd, short events, absl::Time deadline, bool* timed_out,
               int cancellation_fd) {
  while (!IsCancelled(cancellation_fd)) {
    const int timeout_msec = RemainingTimeoutMsec(deadline);
    if (timeout_msec == 0) {
      *timed_out = true;
      return false;
    }

    pollfd descriptors[2] = {};
    descriptors[0].fd = fd;
    descriptors[0].events = events;
    descriptors[1].fd = cancellation_fd;
    descriptors[1].events = POLLIN;
    const int result = ::poll(descriptors, 2, timeout_msec);
    if (result > 0) {
      if (descriptors[1].revents != 0) {
        errno = ECANCELED;
        return false;
      }
      return true;
    }
    if (result == 0) {
      continue;
    }
    if (errno != EINTR) {
      return false;
    }
  }
  errno = ECANCELED;
  return false;
}

bool SetNonBlockingAndCloseOnExec(int fd) {
  const int descriptor_flags = ::fcntl(fd, F_GETFD, 0);
  if (descriptor_flags < 0 ||
      ::fcntl(fd, F_SETFD, descriptor_flags | FD_CLOEXEC) < 0) {
    return false;
  }

  const int status_flags = ::fcntl(fd, F_GETFL, 0);
  return status_flags >= 0 &&
         ::fcntl(fd, F_SETFL, status_flags | O_NONBLOCK) == 0;
}

bool DisableSigPipe(int fd) {
#if defined(SO_NOSIGPIPE)
  const int enabled = 1;
  return ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled,
                      sizeof(enabled)) == 0;
#else
  return true;
#endif
}

bool ConnectWithDeadline(int fd, const std::string& socket_path,
                         absl::Time deadline, bool* timed_out,
                         int* connect_error, int cancellation_fd) {
  *connect_error = 0;

  sockaddr_un address = {};
  address.sun_family = AF_UNIX;
  std::memcpy(address.sun_path, socket_path.c_str(), socket_path.size() + 1);
  const socklen_t address_length = static_cast<socklen_t>(
      offsetof(sockaddr_un, sun_path) + socket_path.size() + 1);
#if defined(__APPLE__)
  address.sun_len = static_cast<uint8_t>(address_length);
#endif

  if (::connect(fd, reinterpret_cast<const sockaddr*>(&address),
                address_length) == 0) {
    return true;
  }

  const int initial_error = errno;
  if (initial_error != EINPROGRESS && initial_error != EAGAIN &&
      initial_error != EWOULDBLOCK) {
    *connect_error = initial_error;
    return false;
  }
  if (!WaitForFd(fd, POLLOUT, deadline, timed_out, cancellation_fd)) {
    *connect_error = *timed_out ? ETIMEDOUT : errno;
    return false;
  }

  int socket_error = 0;
  socklen_t socket_error_size = sizeof(socket_error);
  if (::getsockopt(fd, SOL_SOCKET, SO_ERROR, &socket_error,
                   &socket_error_size) != 0) {
    *connect_error = errno;
    return false;
  }

  *connect_error = socket_error;
  return socket_error == 0;
}

bool IsColdStartConnectError(int error) {
  return error == ENOENT || error == ECONNREFUSED;
}

// The lock a serving scorer holds for its whole life, next to the socket
// (PosixZenzScorerServer::Lock() in zenz_scorer/posix_server.cc).
constexpr char kScorerLockFileName[] = "scorer.lock";

// True when a scorer holds the lock next to |socket_path|. A refused
// connection then means that scorer's queue of waiting connections is full,
// not that no scorer is running: launching another would only end in
// "lock_busy". False when the lock is free or cannot be checked, which keeps
// the launch for a socket left behind by a scorer that crashed.
bool IsScorerLockHeld(const std::string& socket_path) {
  const size_t slash = socket_path.rfind('/');
  if (slash == std::string::npos || slash == 0) {
    return false;
  }
  const std::string lock_path =
      socket_path.substr(0, slash + 1) + kScorerLockFileName;
  // Never creates the file: that is the scorer's.
  int flags = O_RDONLY;
#ifdef O_CLOEXEC
  flags |= O_CLOEXEC;
#endif
#ifdef O_NOFOLLOW
  flags |= O_NOFOLLOW;
#endif
  int fd = -1;
  do {
    fd = ::open(lock_path.c_str(), flags);
  } while (fd < 0 && errno == EINTR);
  if (fd < 0) {
    return false;
  }
  ScopedFd lock_fd(fd);
  // Shared and released at once; a scorer taking the lock at this moment
  // tries again for a little while (OpenPrivateLockFile in posix_server.cc).
  int result = -1;
  do {
    result = ::flock(lock_fd.get(), LOCK_SH | LOCK_NB);
  } while (result != 0 && errno == EINTR);
  if (result == 0) {
    ::flock(lock_fd.get(), LOCK_UN);
    return false;
  }
  return errno == EWOULDBLOCK;
}

ZenzUnixSocketClient::SocketIdentity ReadSocketIdentity(
    const std::string& socket_path) {
  ZenzUnixSocketClient::SocketIdentity identity;
  struct stat status = {};
  if (::lstat(socket_path.c_str(), &status) != 0) {
    return identity;
  }
  identity.exists = true;
  identity.device = static_cast<uint64_t>(status.st_dev);
  identity.inode = static_cast<uint64_t>(status.st_ino);
#if defined(__APPLE__)
  const timespec& change_time = status.st_ctimespec;
#else
  const timespec& change_time = status.st_ctim;
#endif
  identity.change_time_nsec =
      static_cast<int64_t>(change_time.tv_sec) * 1000000000 +
      change_time.tv_nsec;
  return identity;
}

struct SocketConnectResult {
  int fd = -1;
  int error = 0;
  bool timed_out = false;
  const char* debug = nullptr;
};

SocketConnectResult OpenConnectedSocket(const std::string& socket_path,
                                        absl::Time deadline,
                                        int cancellation_fd) {
  SocketConnectResult result;
  if (IsCancelled(cancellation_fd)) {
    result.error = ECANCELED;
    result.debug = "socket_cancelled";
    return result;
  }

  const int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) {
    result.error = errno;
    result.debug = "socket_create_failed";
    return result;
  }

  if (!SetNonBlockingAndCloseOnExec(fd) || !DisableSigPipe(fd)) {
    result.error = errno;
    result.debug = "socket_configure_failed";
    ::close(fd);
    return result;
  }

  if (!ConnectWithDeadline(fd, socket_path, deadline, &result.timed_out,
                           &result.error, cancellation_fd)) {
    result.debug = result.timed_out ? "socket_connect_timeout"
                                    : "socket_connect_failed";
    ::close(fd);
    return result;
  }

  result.fd = fd;
  return result;
}

int SendFlags() {
#if defined(MSG_NOSIGNAL)
  return MSG_NOSIGNAL;
#else
  return 0;
#endif
}

bool WriteAll(int fd, const void* data, uint32_t size, absl::Time deadline,
              bool* timed_out, int cancellation_fd) {
  const uint8_t* current = static_cast<const uint8_t*>(data);
  uint32_t remaining = size;
  while (remaining > 0) {
    if (IsCancelled(cancellation_fd)) {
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
    if (errno == EINTR) {
      continue;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
      if (!WaitForFd(fd, POLLOUT, deadline, timed_out, cancellation_fd)) {
        return false;
      }
      continue;
    }
    return false;
  }
  return true;
}

bool ReadAll(int fd, void* data, uint32_t size, absl::Time deadline,
             bool* timed_out, int cancellation_fd) {
  uint8_t* current = static_cast<uint8_t*>(data);
  uint32_t remaining = size;
  while (remaining > 0) {
    if (IsCancelled(cancellation_fd)) {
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
    if (errno == EINTR) {
      continue;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
      if (!WaitForFd(fd, POLLIN, deadline, timed_out, cancellation_fd)) {
        return false;
      }
      continue;
    }
    return false;
  }
  return true;
}

#if defined(__APPLE__)
bool IsPrivateSocketDirectory(const std::string& socket_path) {
  const size_t slash = socket_path.rfind('/');
  if (slash == std::string::npos || slash == 0) {
    return false;
  }
  const std::string directory = socket_path.substr(0, slash);
  struct stat status = {};
  return ::lstat(directory.c_str(), &status) == 0 &&
         S_ISDIR(status.st_mode) && status.st_uid == ::geteuid() &&
         (status.st_mode & 07777) == 0700;
}

bool IsTrustedScorerPeer(int fd, const std::string& expected_executable,
                         ZenzBranch* peer) {
  uid_t uid = 0;
  gid_t gid = 0;
  if (::getpeereid(fd, &uid, &gid) != 0 || uid != ::geteuid()) {
    return false;
  }
  // Not LOCAL_PEERPID + proc_pidpath(): the audit token carries the PID
  // version, so a recycled PID cannot impersonate the original scorer.
  audit_token_t token = {};
  socklen_t length = sizeof(token);
  if (::getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) != 0 ||
      length != sizeof(token) || ::audit_token_to_euid(token) != ::geteuid()) {
    // Without a required executable retain the UID-only policy, but do
    // not use the optional branch without an authenticated process ID.
    return expected_executable.empty();
  }
  peer->pid = ::audit_token_to_pid(token);
  peer->pid_version = ::audit_token_to_pidversion(token);
  if (expected_executable.empty()) return true;
  char image[PROC_PIDPATHINFO_MAXSIZE] = {};
  if (::proc_pidpath_audittoken(&token, image, sizeof(image)) <= 0 ||
      std::memchr(image, '\0', sizeof(image)) == nullptr) {
    return false;
  }
  char expected[PATH_MAX] = {};
  if (::realpath(expected_executable.c_str(), expected) == nullptr) {
    return false;
  }
  return std::strcmp(image, expected) == 0;
}
#endif  // __APPLE__

std::string HomophoneBatch(const ZenzLiveRequest& request) {
  const auto& choices = request.homophones;
  if (!request.verify || request.rerank || request.stable_prefix ||
      request.preload == ZenzLiveRequest::Preload::kNone ||
      !request.verify_alternative.empty() || choices.size() < 2 ||
      choices.size() > zenz::kMaxHomophones ||
      choices.front() != request.verify_target)
    return {};
  std::string batch;
  for (const auto& choice : choices) {
    if (!batch.empty()) batch.push_back('\0');
    if (choice.empty() || choice.find('\0') != choice.npos ||
        batch.size() >= kZenzWireMaxVerifyTargetBytes ||
        choice.size() > kZenzWireMaxVerifyTargetBytes - batch.size())
      return {};
    batch += choice;
  }
  return batch;
}

std::optional<bool> ProbeHomophones(int fd, absl::Time deadline, int cancel) {
  ZenzWireRequestHeader probe = {};
  probe.magic = kZenzWireMagic;
  probe.version = kZenzWireVersion;
  probe.kind = zenz::kZenzWireKindProbeHomophones;
  ZenzWireResponseHeader ack = {};
  uint8_t version = 0;
  bool timeout = false;
  if (!WriteAll(fd, &probe, sizeof(probe), deadline, &timeout, cancel) ||
      !ReadAll(fd, &ack, sizeof(ack), deadline, &timeout, cancel) ||
      ack.magic != kZenzWireMagic || ack.version != kZenzWireVersion ||
      ack.kind != kZenzWireKindResponse || ack.generation)
    return std::nullopt;
  // Cache a definite refusal, never a timeout or a truncated response.
  if (ack.status == zenz::kZenzWireStatusError && !ack.value_size &&
      ack.debug_size == sizeof("bad_request_header") - 1) {
    std::string error(ack.debug_size, ' ');
    if (ReadAll(fd, error.data(), ack.debug_size, deadline, &timeout, cancel) &&
        error == "bad_request_header")
      return false;
  }
  if (ack.status != kZenzWireStatusOk || ack.value_size != 1 ||
      ack.debug_size ||
      !ReadAll(fd, &version, sizeof(version), deadline, &timeout, cancel) ||
      version != zenz::kZenzWireVersionHomophones)
    return std::nullopt;
  return true;
}

uint32_t BranchId(std::string_view debug) {
  constexpr std::string_view field = " branch_id=";
  const auto pos = debug.find(field);
  if (!debug.starts_with("verify ") || pos == debug.npos ||
      pos != debug.rfind(field))
    return 0;
  debug.remove_prefix(pos + field.size());
  const auto value = debug.substr(0, debug.find(' '));
  uint32_t id = 0;
  const char* end = value.data() + value.size();
  const auto result = std::from_chars(value.data(), end, id);
  return result.ec == std::errc() && result.ptr == end &&
                 zenz::IsZenzBranchId(id)
             ? id
             : 0;
}

}  // namespace

ZenzUnixSocketClient::ZenzUnixSocketClient(std::string socket_path)
    : ZenzUnixSocketClient(std::move(socket_path), ScorerLauncher()) {}

ZenzUnixSocketClient::ZenzUnixSocketClient(
    std::string socket_path, ScorerLauncher scorer_launcher)
    : ZenzUnixSocketClient(std::move(socket_path),
                           std::move(scorer_launcher),
                           absl::Milliseconds(1500)) {}

ZenzUnixSocketClient::ZenzUnixSocketClient(
    std::string socket_path, ScorerLauncher scorer_launcher,
    absl::Duration startup_timeout)
    : ZenzUnixSocketClient(std::move(socket_path), std::move(scorer_launcher),
                           startup_timeout, std::string()) {}

ZenzUnixSocketClient::ZenzUnixSocketClient(
    std::string socket_path, ScorerLauncher scorer_launcher,
    absl::Duration startup_timeout, std::string expected_peer_executable)
    : socket_path_(std::move(socket_path)),
      scorer_launcher_(std::move(scorer_launcher)),
      startup_timeout_(startup_timeout > absl::ZeroDuration()
                           ? startup_timeout
                           : absl::Milliseconds(1)),
      expected_peer_executable_(std::move(expected_peer_executable)) {}

ZenzUnixSocketClient::ZenzUnixSocketClient(
    std::string socket_path, CancellableScorerLauncher scorer_launcher,
    absl::Duration startup_timeout)
    : socket_path_(std::move(socket_path)),
      cancellable_scorer_launcher_(std::move(scorer_launcher)),
      startup_timeout_(startup_timeout > absl::ZeroDuration()
                           ? startup_timeout
                           : absl::Milliseconds(1)) {}

bool ZenzUnixSocketClient::RefusesVerify() {
  if (!verify_unsupported_.load()) {
    return false;
  }
  std::lock_guard<std::mutex> lock(verify_unsupported_mutex_);
  if (ReadSocketIdentity(socket_path_) == refusing_socket_) {
    return true;
  }
  // Another scorer (or none, and the next one launched) is asked again.
  verify_unsupported_.store(false);
  return false;
}

bool ZenzUnixSocketClient::IsAvailable() const {
  return ::mozc::zenz::IsValidZenzUnixSocketPath(socket_path_);
}

ZenzLiveResponse ZenzUnixSocketClient::Convert(
    const ZenzLiveRequest& request) {
  ZenzLiveResponse response;
  response.generation = request.generation;
  response.key = request.key;

  if (!::mozc::zenz::IsValidZenzUnixSocketPath(socket_path_)) {
    response.debug = "invalid_socket_path";
    return response;
  }
  if (request.prompt.size() > std::numeric_limits<uint32_t>::max()) {
    response.debug = "prompt_too_large";
    return response;
  }
  if (request.verify) {
    if (RefusesVerify()) {
      response.debug = "socket_verify_unsupported";
      return response;
    }
    if (request.verify_target.size() > kZenzWireMaxVerifyTargetBytes) {
      response.debug = "verify_target_too_large";
      return response;
    }
  }

  int cancellation_pipe[2];
  if (::pipe(cancellation_pipe) != 0) {
    response.debug = "socket_cancellation_pipe_failed";
    return response;
  }
  ScopedFd cancellation_read(cancellation_pipe[0]);
  ScopedFd cancellation_write(cancellation_pipe[1]);
  if (!SetNonBlockingAndCloseOnExec(cancellation_read.get()) ||
      !SetNonBlockingAndCloseOnExec(cancellation_write.get())) {
    response.debug = "socket_cancellation_pipe_failed";
    return response;
  }
  ScopedInterrupt interrupt(*this, [&] {
    const char byte = 0;
    // Nonblocking: one byte is enough to wake every wait in this conversion.
    while (::write(cancellation_write.get(), &byte, 1) < 0 && errno == EINTR) {
    }
  });

  const absl::Time start = absl::Now();
  const absl::Duration request_timeout =
      absl::Milliseconds(std::max<uint32_t>(1, request.timeout_msec));
  absl::Time request_deadline = start + request_timeout;

  // The socket file of the scorer this request reaches, read before the
  // connection: a scorer that replaces it later is asked again.
  SocketIdentity socket_identity = ReadSocketIdentity(socket_path_);
  if (request.prepare_rerank && socket_identity.exists &&
      socket_identity == prepared_socket_)
    return response;
  SocketConnectResult connection = OpenConnectedSocket(
      socket_path_, request_deadline, cancellation_read.get());

  if (!request.rerank && connection.fd < 0 && !connection.timed_out &&
      (scorer_launcher_ || cancellable_scorer_launcher_) &&
      IsColdStartConnectError(connection.error)) {
    if (connection.error == ECONNREFUSED && IsScorerLockHeld(socket_path_)) {
      // A running scorer with a full queue: neither launch nor wait.
      response.debug = "socket_scorer_busy";
      return response;
    }
    // Process startup and model readiness are not part of the configured
    // inference timeout. The session already polls its asynchronous worker for
    // a longer cold-start window, so wait for the scorer socket separately and
    // give the connected request a fresh inference deadline.
    const CancelCheck is_cancelled = [&] {
      return IsStopRequested() || IsCancelRequested() ||
             IsCancelled(cancellation_read.get());
    };
    const bool launched = cancellable_scorer_launcher_
                              ? cancellable_scorer_launcher_(is_cancelled)
                              : scorer_launcher_();
    if (!launched || is_cancelled()) {
      response.debug = is_cancelled() ? "socket_cancelled"
                                      : "scorer_launch_failed";
      return response;
    }

    const absl::Time startup_deadline = absl::Now() + startup_timeout_;
    while (true) {
      socket_identity = ReadSocketIdentity(socket_path_);
      connection = OpenConnectedSocket(socket_path_, startup_deadline,
                                       cancellation_read.get());
      if (connection.fd >= 0 || connection.timed_out ||
          !IsColdStartConnectError(connection.error)) {
        break;
      }

      const absl::Duration remaining = startup_deadline - absl::Now();
      if (remaining <= absl::ZeroDuration()) {
        connection.timed_out = true;
        break;
      }
      pollfd descriptor = {};
      descriptor.fd = cancellation_read.get();
      descriptor.events = POLLIN;
      ::poll(&descriptor, 1,
             std::min(20, RemainingTimeoutMsec(startup_deadline)));
    }

    if (connection.fd < 0 &&
        (connection.timed_out || absl::Now() >= startup_deadline)) {
      response.timeout = true;
      response.debug = "socket_startup_timeout";
      return response;
    }

    if (connection.fd >= 0) {
      request_deadline = absl::Now() + request_timeout;
    }
  }

  if (connection.fd < 0) {
    response.timeout = connection.timed_out;
    response.debug = connection.debug != nullptr
                         ? connection.debug
                         : "socket_connect_failed";
    return response;
  }

  ScopedFd socket_fd(connection.fd);
  ZenzBranch peer;
  auto authenticate = [&] {
    peer = {};
#if defined(__APPLE__)
    return IsPrivateSocketDirectory(socket_path_) &&
           IsTrustedScorerPeer(socket_fd.get(), expected_peer_executable_,
                               &peer);
#else
    return true;
#endif
  };
  if (!authenticate()) {
    response.debug = "socket_peer_untrusted";
    return response;
  }
  bool timed_out = false;

  ZenzWireRequestHeader request_header = {};
  std::string batch =
      request.prepare_rerank ? std::string() : HomophoneBatch(request);
  if (!batch.empty() || (request.prepare_rerank && request.probe_homophones)) {
    const auto probed = [&] {
      return peer.pid > 0 && peer.pid == probed_peer_.pid &&
             peer.pid_version == probed_peer_.pid_version;
    };
    if (peer.pid > 0 && !probed()) {
      // Old servers reject the empty probe and still receive an ordinary
      // v3 verification. Reauthenticate even if the socket path is unchanged.
      const auto supported = ProbeHomophones(
          socket_fd.get(),
          std::min(request_deadline, absl::Now() + probe_timeout_),
          cancellation_read.get());
      socket_fd.Reset(-1);
      if (IsCancelled(cancellation_read.get())) {
        response.debug = "socket_cancelled";
        return response;
      }
      if (supported.has_value()) {
        probed_peer_ = peer;
        supports_homophones_ = *supported;
      }
      // A supported scorer already starts loading on launch. Only a
      // definite legacy refusal needs the old prepare-only handshake.
      if (request.prepare_rerank) {
        if (!supported.has_value()) return response;
        if (*supported) {
          prepared_socket_ = socket_identity;
          return response;
        }
      }
      connection = OpenConnectedSocket(socket_path_, request_deadline,
                                       cancellation_read.get());
      if (connection.fd < 0) {
        response.timeout = connection.timed_out;
        response.debug = "socket_connect_failed";
        return response;
      }
      socket_fd.Reset(connection.fd);
      if (!authenticate()) {
        response.debug = "socket_peer_untrusted";
        return response;
      }
    }
    if (!probed() || !supports_homophones_) batch.clear();
  }
  if (request.prepare_rerank) {
    request_header.magic = kZenzWireMagic;
    request_header.version = kZenzWireVersion;
    request_header.kind = zenz::kZenzWireKindPrepareRerank;
    ZenzWireResponseHeader ack = {};
    if (WriteAll(socket_fd.get(), &request_header, sizeof(request_header),
                 request_deadline, &timed_out, cancellation_read.get()) &&
        ReadAll(socket_fd.get(), &ack, sizeof(ack), request_deadline,
                &timed_out, cancellation_read.get()) &&
        ack.magic == kZenzWireMagic && ack.version == kZenzWireVersion &&
        ack.kind == kZenzWireKindResponse && ack.generation == 0 &&
        ack.status == kZenzWireStatusOk && !ack.value_size && !ack.debug_size) {
      prepared_socket_ = socket_identity;
    }
    return response;
  }
  // A check is answered with its tokens; text written for a continuation
  // is answered with the text alone.
  uint16_t version = request.verify && request.rerank
                         ? zenz::kZenzWireVersionRerank
                     : request.verify ? kZenzWireVersionVerify
                                      : kZenzWireVersion;
  request_header.magic = kZenzWireMagic;
  request_header.kind = kZenzWireKindRequest;
  request_header.generation = request.generation;
  request_header.timeout_msec = request.timeout_msec;
  request_header.max_output_chars = request.max_output_chars;
  if (request.verify) {
    // Never interpret an ordinary caller's output limit as a branch ID.
    if (zenz::IsZenzBranchId(request_header.max_output_chars))
      request_header.max_output_chars = 0;
    if (peer.pid > 0 && peer.pid == request.branch.pid &&
        peer.pid_version == request.branch.pid_version &&
        zenz::IsZenzBranchId(request.branch.id))
      request_header.max_output_chars = request.branch.id;
  }
  if (version == kZenzWireVersionVerify) {
    if (request.preload == ZenzLiveRequest::Preload::kLive)
      request_header.max_output_chars = zenz::kZenzVerifyLivePreload;
    else if (request.stable_prefix)
      request_header.max_output_chars = zenz::kZenzVerifyStablePrefix;
    else if (request.preload == ZenzLiveRequest::Preload::kSpace)
      request_header.max_output_chars = zenz::kZenzVerifyPreload;
  }
  std::string_view target = request.verify_target;
  if (!batch.empty()) {
    target = batch;
    version = zenz::kZenzWireVersionHomophones;
  }
  const auto& alternative = request.verify_alternative;
  if (version == kZenzWireVersionVerify &&
      zenz::IsZenzBranchId(request_header.max_output_chars) &&
      request.branch.batch_verify && !alternative.empty() && !target.empty() &&
      alternative.size() < kZenzWireMaxVerifyTargetBytes - target.size() &&
      target.find('\0') == target.npos &&
      alternative.find('\0') == alternative.npos) {
    batch = request.verify_target;
    batch.push_back('\0');
    batch.append(alternative);
    target = batch;
    version = zenz::kZenzWireVersionBatchVerify;
  }
  request_header.version = version;
  request_header.prompt_size = static_cast<uint32_t>(request.prompt.size());

  bool ok = WriteAll(socket_fd.get(), &request_header, sizeof(request_header),
                     request_deadline, &timed_out, cancellation_read.get());
  if (ok && request.verify) {
    ZenzWireVerifyHeader verify_header = {};
    verify_header.target_size = static_cast<uint32_t>(target.size());
    ok = WriteAll(socket_fd.get(), &verify_header, sizeof(verify_header),
                  request_deadline, &timed_out, cancellation_read.get());
  }
  if (ok && !request.prompt.empty()) {
    ok = WriteAll(socket_fd.get(), request.prompt.data(),
                  static_cast<uint32_t>(request.prompt.size()),
                  request_deadline, &timed_out, cancellation_read.get());
  }
  if (ok && request.verify && !target.empty()) {
    ok = WriteAll(socket_fd.get(), target.data(),
                  static_cast<uint32_t>(target.size()), request_deadline,
                  &timed_out, cancellation_read.get());
  }
  if (!ok) {
    response.timeout = timed_out;
    response.debug =
        timed_out ? "socket_write_timeout" : "socket_write_failed";
    return response;
  }

  ZenzWireResponseHeader response_header = {};
  ok = ReadAll(socket_fd.get(), &response_header, sizeof(response_header),
               request_deadline, &timed_out, cancellation_read.get());
  if (!ok) {
    response.timeout = timed_out;
    response.debug = timed_out ? "socket_read_header_timeout"
                               : "socket_read_header_failed";
    return response;
  }
  if (response_header.magic != kZenzWireMagic ||
      response_header.kind != kZenzWireKindResponse ||
      response_header.generation != request.generation) {
    response.debug = "socket_response_header_invalid";
    return response;
  }
  if (response_header.version != version) {
    // An older scorer answers a check with an error in its own version.
    // This request is lost; no more checks are asked of it.
    if (version == kZenzWireVersionVerify &&
        response_header.version < version &&
        response_header.status != kZenzWireStatusOk) {
      std::lock_guard<std::mutex> lock(verify_unsupported_mutex_);
      refusing_socket_ = socket_identity;
      verify_unsupported_.store(true);
      response.debug = "socket_verify_unsupported";
    } else {
      response.debug = "socket_response_header_invalid";
    }
    return response;
  }
  ZenzWireTokenInfoHeader token_info_header = {};
  if (request.verify) {
    ok = ReadAll(socket_fd.get(), &token_info_header,
                 sizeof(token_info_header), request_deadline, &timed_out,
                 cancellation_read.get());
    if (!ok) {
      response.timeout = timed_out;
      response.debug = timed_out ? "socket_read_header_timeout"
                                 : "socket_read_header_failed";
      return response;
    }
    if (token_info_header.token_info_size > kZenzWireMaxTokenInfoBytes) {
      response.debug = "socket_response_payload_too_large";
      return response;
    }
  }
  if (response_header.value_size > kMaxResponseValueBytes ||
      response_header.debug_size > kMaxResponseDebugBytes) {
    response.debug = "socket_response_payload_too_large";
    return response;
  }

  std::string value(response_header.value_size, '\0');
  if (response_header.value_size > 0) {
    ok = ReadAll(socket_fd.get(), value.data(), response_header.value_size,
                 request_deadline, &timed_out, cancellation_read.get());
  }
  std::string debug(response_header.debug_size, '\0');
  if (ok && response_header.debug_size > 0) {
    ok = ReadAll(socket_fd.get(), debug.data(), response_header.debug_size,
                 request_deadline, &timed_out, cancellation_read.get());
  }
  std::string token_info(token_info_header.token_info_size, '\0');
  if (ok && !token_info.empty()) {
    ok = ReadAll(socket_fd.get(), token_info.data(),
                 token_info_header.token_info_size,
                 request_deadline, &timed_out, cancellation_read.get());
  }
  if (!ok) {
    response.timeout = timed_out;
    response.debug =
        timed_out ? "socket_read_payload_timeout" : "socket_read_payload_failed";
    return response;
  }
  // Unreadable tokens fail the check below.
  if (!token_info.empty() &&
      !::mozc::zenz::DecodeZenzTokenInfo(token_info, &response.tokens)) {
    response.tokens.clear();
  }

  response.ok = response_header.status == kZenzWireStatusOk;
  response.timeout = response_header.status == kZenzWireStatusTimeout;
  response.value = std::move(value);
  response.debug = std::move(debug);
  response.latency = absl::Now() - start;
  if (request.rerank && response.ok) {
    response.ok = response.value.size() == 1 && token_info.empty();
  } else if (request.verify && response.ok && response.tokens.empty()) {
    // A check is its tokens.
    response.ok = false;
    response.debug = "socket_verify_token_info_invalid";
  }
  if (version == zenz::kZenzWireVersionHomophones) {
    const size_t count = request.homophones.size();
    if (response.ok && count <= zenz::kMaxHomophones &&
        (response.value.size() == 1 || response.value.size() == 2)) {
      const auto index = static_cast<uint8_t>(response.value.front());
      const auto mask = static_cast<uint8_t>(response.value.back());
      if (index < count &&
          (response.value.size() == 1 ||
           (index && mask && !(mask >> count) && !(mask & (1u << index))))) {
        response.homophone_index = index;
        if (response.value.size() == 2) response.homophone_lower_mask = mask;
      }
    }
    response.value.clear();
  }
  if (response.ok && request.verify && !request.rerank && peer.pid > 0 &&
      request.preload != ZenzLiveRequest::Preload::kNone) {
    peer.id = BranchId(response.debug);
    if (peer.id) {
      peer.batch_verify =
          request.preload == ZenzLiveRequest::Preload::kSpace &&
          (response.debug.ends_with(" batch_verify=1") ||
           response.debug.find(" batch_verify=1 ") != std::string::npos);
      response.branch = peer;
    }
  }
  return response;
}

}  // namespace session
}  // namespace mozc
