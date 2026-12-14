#include <cerrno>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <iostream>
#include <string>
#include <string_view>
#include <thread>

#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include "zenz/zenz_unix_socket_path.h"
#include "zenz_scorer/package_probe.h"

namespace {

// The package verifier must outlive the production scorer's bounded cold-start
// readiness window so it can observe the socket after a near-deadline success.
constexpr int kStartupTimeoutMsec = 240000;

class ScopedFd final {
 public:
  explicit ScopedFd(int fd) : fd_(fd) {}
  ~ScopedFd() {
    if (fd_ >= 0) {
      ::close(fd_);
    }
  }

  ScopedFd(const ScopedFd &) = delete;
  ScopedFd &operator=(const ScopedFd &) = delete;

  int get() const { return fd_; }

 private:
  int fd_;
};

int ConnectOnce(const std::string &socket_path) {
  const int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) {
    return -1;
  }

  sockaddr_un address = {};
  address.sun_family = AF_UNIX;

  if (socket_path.size() >= sizeof(address.sun_path)) {
    ::close(fd);
    errno = ENAMETOOLONG;
    return -1;
  }

  std::memcpy(
      address.sun_path,
      socket_path.c_str(),
      socket_path.size() + 1);

  if (::connect(
          fd,
          reinterpret_cast<const sockaddr *>(&address),
          sizeof(address)) != 0) {
    const int saved_errno = errno;
    ::close(fd);
    errno = saved_errno;
    return -1;
  }

  return fd;
}

int WaitForConnection(const std::string &socket_path) {
  const auto deadline =
      std::chrono::steady_clock::now() +
      std::chrono::milliseconds(kStartupTimeoutMsec);

  int last_errno = 0;

  while (std::chrono::steady_clock::now() < deadline) {
    const int fd = ConnectOnce(socket_path);
    if (fd >= 0) {
      return fd;
    }

    last_errno = errno;

    if (last_errno != ENOENT &&
        last_errno != ECONNREFUSED &&
        last_errno != EAGAIN) {
      std::cerr
          << "Unexpected socket connect error: "
          << std::strerror(last_errno)
          << '\n';
      return -1;
    }

    std::this_thread::sleep_for(std::chrono::milliseconds(100));
  }

  errno = last_errno != 0 ? last_errno : ETIMEDOUT;
  return -1;
}

bool SetIoTimeout(int fd) {
  timeval timeout = {};
  timeout.tv_sec = mozc::zenz_scorer::kProbeTimeoutMsec / 1000;
  timeout.tv_usec = (mozc::zenz_scorer::kProbeTimeoutMsec % 1000) * 1000;

  return ::setsockopt(
             fd,
             SOL_SOCKET,
             SO_SNDTIMEO,
             &timeout,
             sizeof(timeout)) == 0 &&
         ::setsockopt(
             fd,
             SOL_SOCKET,
             SO_RCVTIMEO,
             &timeout,
             sizeof(timeout)) == 0;
}

int AssertUnavailable() {
  const std::string socket_path =
      ::mozc::zenz::GetZenzUnixSocketPath();

  if (socket_path.empty()) {
    std::cerr << "Zenz socket path is empty\n";
    return 1;
  }

  std::cout << "Socket path = " << socket_path << '\n';

  const int fd = ConnectOnce(socket_path);
  if (fd >= 0) {
    ::close(fd);
    std::cerr
        << "A Zenz scorer is already accepting connections. "
        << "Refusing to risk testing the wrong process.\n";
    return 1;
  }

  if (errno != ENOENT && errno != ECONNREFUSED) {
    std::cerr
        << "Unexpected pre-launch socket state: "
        << std::strerror(errno)
        << '\n';
    return 1;
  }

  std::cout << "Pre-launch scorer availability = ABSENT\n";
  return 0;
}

int SendProbeRequest() {
  const std::string socket_path =
      ::mozc::zenz::GetZenzUnixSocketPath();

  if (socket_path.empty()) {
    std::cerr << "Zenz socket path is empty\n";
    return 1;
  }

  std::cout << "Socket path = " << socket_path << '\n';

  const int raw_fd = WaitForConnection(socket_path);
  if (raw_fd < 0) {
    std::cerr
        << "Timed out waiting for packaged scorer: "
        << std::strerror(errno)
        << '\n';
    return 1;
  }

  ScopedFd fd(raw_fd);

  if (!SetIoTimeout(fd.get())) {
    std::cerr << "Failed to configure socket I/O timeout\n";
    return 1;
  }

  if (!mozc::zenz_scorer::VerifyPackagedScorer(fd.get())) {
    return 1;
  }

  std::cout << "Packaged scorer wire request = PASS\n";
  return 0;
}

}  // namespace

int main(int argc, char **argv) {
  if (argc != 2) {
    std::cerr
        << "Usage: " << argv[0]
        << " --assert-unavailable | --request\n";
    return 2;
  }

  const std::string_view mode(argv[1]);

  if (mode == "--assert-unavailable") {
    return AssertUnavailable();
  }

  if (mode == "--request") {
    return SendProbeRequest();
  }

  std::cerr << "Unknown mode: " << mode << '\n';
  return 2;
}
