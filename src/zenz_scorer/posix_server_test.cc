#include "zenz_scorer/posix_server.h"

#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>

#include <fcntl.h>
#include <poll.h>
#include <sys/file.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include "testing/gunit.h"
#include "zenz/zenz_wire_protocol.h"

namespace mozc {
namespace zenz_scorer {
namespace {

using ::mozc::zenz::kZenzWireKindRequest;
using ::mozc::zenz::kZenzWireKindResponse;
using ::mozc::zenz::kZenzWireMagic;
using ::mozc::zenz::kZenzWireStatusOk;
using ::mozc::zenz::kZenzWireVersion;
using ::mozc::zenz::ZenzWireRequestHeader;
using ::mozc::zenz::ZenzWireResponseHeader;

std::atomic<uint32_t> g_test_sequence{0};

std::string MakeTestDirectory() {
  return "/tmp/mozc_zenz_scorer_test_" + std::to_string(::geteuid()) + "_" +
         std::to_string(::getpid()) + "_" +
         std::to_string(g_test_sequence.fetch_add(1));
}

void Cleanup(const std::string& directory) {
  ::unlink((directory + "/scorer.sock").c_str());
  ::unlink((directory + "/scorer.lock").c_str());
  ::rmdir(directory.c_str());
}

// The socket path has to fit in sockaddr_un::sun_path (104 bytes on macOS),
// and Bazel's TEST_TMPDIR is longer than that, so the endpoint directory is
// created directly under /tmp. It is removed when the test ends, also when an
// assertion ends the test early.
class ScopedTestDirectory final {
 public:
  ScopedTestDirectory() : path_(MakeTestDirectory()) { Cleanup(path_); }
  ~ScopedTestDirectory() { Cleanup(path_); }
  ScopedTestDirectory(const ScopedTestDirectory&) = delete;
  ScopedTestDirectory& operator=(const ScopedTestDirectory&) = delete;

  const std::string& path() const { return path_; }

 private:
  const std::string path_;
};

bool WriteChunks(int fd, const void* data, size_t size) {
  const uint8_t* current = static_cast<const uint8_t*>(data);
  for (size_t i = 0; i < size; ++i) {
    ssize_t result = -1;
    do {
      result = ::send(fd, current + i, 1, 0);
    } while (result < 0 && errno == EINTR);
    if (result != 1) {
      return false;
    }
  }
  return true;
}

bool ReadAll(int fd, void* data, size_t size) {
  uint8_t* current = static_cast<uint8_t*>(data);
  size_t remaining = size;
  while (remaining > 0) {
    const ssize_t result = ::recv(fd, current, remaining, 0);
    if (result > 0) {
      current += result;
      remaining -= static_cast<size_t>(result);
      continue;
    }
    if (result < 0 && errno == EINTR) {
      continue;
    }
    return false;
  }
  return true;
}

int Connect(const std::string& socket_path) {
  const int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) {
    return -1;
  }
  sockaddr_un address = {};
  address.sun_family = AF_UNIX;
  std::memcpy(address.sun_path, socket_path.c_str(), socket_path.size() + 1);
  const socklen_t length = static_cast<socklen_t>(
      offsetof(sockaddr_un, sun_path) + socket_path.size() + 1);
#if defined(__APPLE__)
  address.sun_len = static_cast<uint8_t>(length);
#endif
  if (::connect(fd, reinterpret_cast<const sockaddr*>(&address), length) != 0) {
    ::close(fd);
    return -1;
  }
  return fd;
}

TEST(PosixZenzScorerServerTest, CreatesPrivateSocketAndLock) {
  const ScopedTestDirectory test_directory;
  const std::string& directory = test_directory.path();
  const std::string socket_path = directory + "/scorer.sock";

  {
    PosixZenzScorerServer server(socket_path, {});
    std::string error;
    ASSERT_TRUE(server.Start(&error)) << error;

    struct stat directory_status = {};
    ASSERT_EQ(::lstat(directory.c_str(), &directory_status), 0);
    EXPECT_TRUE(S_ISDIR(directory_status.st_mode));
    EXPECT_EQ(directory_status.st_uid, ::geteuid());
    EXPECT_EQ(directory_status.st_mode & 0777, 0700);

    struct stat socket_status = {};
    ASSERT_EQ(::lstat(socket_path.c_str(), &socket_status), 0);
    EXPECT_TRUE(S_ISSOCK(socket_status.st_mode));
    EXPECT_EQ(socket_status.st_uid, ::geteuid());
    EXPECT_EQ(socket_status.st_mode & 0777, 0600);

    struct stat lock_status = {};
    ASSERT_EQ(::lstat((directory + "/scorer.lock").c_str(), &lock_status), 0);
    EXPECT_TRUE(S_ISREG(lock_status.st_mode));
    EXPECT_EQ(lock_status.st_mode & 0777, 0600);
  }

  struct stat removed_socket_status = {};
  EXPECT_NE(::lstat(socket_path.c_str(), &removed_socket_status), 0);
}

TEST(PosixZenzScorerServerTest, ServesWireRequestWithPartialWrites) {
  const ScopedTestDirectory test_directory;
  const std::string& directory = test_directory.path();
  const std::string socket_path = directory + "/scorer.sock";

  {
    PosixZenzScorerServer server(
        socket_path, [](const PosixZenzRequest& request) {
          EXPECT_EQ(request.generation, 73);
          EXPECT_EQ(request.timeout_msec, 1200);
          EXPECT_EQ(request.max_output_chars, 48);
          EXPECT_EQ(request.prompt, "prompt-data");
          PosixZenzResponse response;
          response.status = kZenzWireStatusOk;
          response.value = "converted";
          response.debug = "test_backend";
          // Not asked for in version 1, so not sent.
          EXPECT_FALSE(request.want_token_info);
          response.token_info = "unasked";
          return response;
        });
    std::string error;
    ASSERT_TRUE(server.Start(&error)) << error;

    bool client_ok = false;
    std::thread client([&]() {
      const int fd = Connect(socket_path);
      if (fd < 0) {
        return;
      }

      const std::string prompt = "prompt-data";
      ZenzWireRequestHeader request = {};
      request.magic = kZenzWireMagic;
      request.version = kZenzWireVersion;
      request.kind = kZenzWireKindRequest;
      request.generation = 73;
      request.timeout_msec = 1200;
      request.max_output_chars = 48;
      request.prompt_size = static_cast<uint32_t>(prompt.size());

      if (!WriteChunks(fd, &request, sizeof(request)) ||
          !WriteChunks(fd, prompt.data(), prompt.size())) {
        ::close(fd);
        return;
      }

      ZenzWireResponseHeader response = {};
      if (!ReadAll(fd, &response, sizeof(response))) {
        ::close(fd);
        return;
      }
      std::string value(response.value_size, '\0');
      std::string debug(response.debug_size, '\0');
      if ((!value.empty() && !ReadAll(fd, value.data(), value.size())) ||
          (!debug.empty() && !ReadAll(fd, debug.data(), debug.size()))) {
        ::close(fd);
        return;
      }

      client_ok = response.magic == kZenzWireMagic &&
                  response.version == kZenzWireVersion &&
                  response.kind == kZenzWireKindResponse &&
                  response.generation == 73 &&
                  response.status == kZenzWireStatusOk &&
                  value == "converted" && debug == "test_backend";
      ::close(fd);
    });

    EXPECT_TRUE(server.ServeOne(2000, &error)) << error;
    client.join();
    EXPECT_TRUE(client_ok);
  }
}

TEST(PosixZenzScorerServerTest, ServesTokenInfoInVersion2) {
  const ScopedTestDirectory test_directory;
  const std::string socket_path = test_directory.path() + "/scorer.sock";

  PosixZenzScorerServer server(
      socket_path, [](const PosixZenzRequest& request) {
        EXPECT_TRUE(request.want_token_info);
        PosixZenzResponse response;
        response.status = kZenzWireStatusOk;
        response.value = "converted";
        response.debug = "ok";
        response.token_info = "token-info";
        return response;
      });
  std::string error;
  ASSERT_TRUE(server.Start(&error)) << error;

  bool client_ok = false;
  std::thread client([&]() {
    const int fd = Connect(socket_path);
    if (fd < 0) {
      return;
    }
    const std::string prompt = "prompt-data";
    ZenzWireRequestHeader request = {};
    request.magic = kZenzWireMagic;
    request.version = ::mozc::zenz::kZenzWireVersionTokenInfo;
    request.kind = kZenzWireKindRequest;
    request.generation = 74;
    request.timeout_msec = 1200;
    request.max_output_chars = 48;
    request.prompt_size = static_cast<uint32_t>(prompt.size());
    ZenzWireResponseHeader response = {};
    ::mozc::zenz::ZenzWireTokenInfoHeader token_info_header = {};
    if (!WriteChunks(fd, &request, sizeof(request)) ||
        !WriteChunks(fd, prompt.data(), prompt.size()) ||
        !ReadAll(fd, &response, sizeof(response)) ||
        !ReadAll(fd, &token_info_header, sizeof(token_info_header))) {
      ::close(fd);
      return;
    }
    std::string value(response.value_size, '\0');
    std::string debug(response.debug_size, '\0');
    std::string token_info(token_info_header.token_info_size, '\0');
    if (ReadAll(fd, value.data(), value.size()) &&
        ReadAll(fd, debug.data(), debug.size()) &&
        ReadAll(fd, token_info.data(), token_info.size())) {
      client_ok =
          response.version == ::mozc::zenz::kZenzWireVersionTokenInfo &&
          response.generation == 74 && value == "converted" &&
          debug == "ok" && token_info == "token-info";
    }
    ::close(fd);
  });

  EXPECT_TRUE(server.ServeOne(2000, &error)) << error;
  client.join();
  EXPECT_TRUE(client_ok);
}

TEST(PosixZenzScorerServerTest, ServesSentenceCheckInVersion3) {
  const ScopedTestDirectory test_directory;
  const std::string socket_path = test_directory.path() + "/scorer.sock";

  PosixZenzScorerServer server(
      socket_path, [](const PosixZenzRequest& request) {
        EXPECT_TRUE(request.verify);
        EXPECT_TRUE(request.want_token_info);
        EXPECT_EQ(request.prompt, "prompt-data");
        EXPECT_EQ(request.verify_target, "sentence");
        PosixZenzResponse response;
        response.status = kZenzWireStatusOk;
        response.debug = "ok";
        response.token_info = "token-info";
        return response;
      });
  std::string error;
  ASSERT_TRUE(server.Start(&error)) << error;

  bool client_ok = false;
  std::thread client([&]() {
    const int fd = Connect(socket_path);
    if (fd < 0) {
      return;
    }
    const std::string prompt = "prompt-data";
    const std::string target = "sentence";
    ZenzWireRequestHeader request = {};
    request.magic = kZenzWireMagic;
    request.version = ::mozc::zenz::kZenzWireVersionVerify;
    request.kind = kZenzWireKindRequest;
    request.generation = 75;
    request.timeout_msec = 1200;
    request.prompt_size = static_cast<uint32_t>(prompt.size());
    ::mozc::zenz::ZenzWireVerifyHeader verify = {};
    verify.target_size = static_cast<uint32_t>(target.size());
    ZenzWireResponseHeader response = {};
    ::mozc::zenz::ZenzWireTokenInfoHeader token_info_header = {};
    if (!WriteChunks(fd, &request, sizeof(request)) ||
        !WriteChunks(fd, &verify, sizeof(verify)) ||
        !WriteChunks(fd, prompt.data(), prompt.size()) ||
        !WriteChunks(fd, target.data(), target.size()) ||
        !ReadAll(fd, &response, sizeof(response)) ||
        !ReadAll(fd, &token_info_header, sizeof(token_info_header))) {
      ::close(fd);
      return;
    }
    std::string debug(response.debug_size, '\0');
    std::string token_info(token_info_header.token_info_size, '\0');
    if (response.value_size == 0 &&
        ReadAll(fd, debug.data(), debug.size()) &&
        ReadAll(fd, token_info.data(), token_info.size())) {
      client_ok = response.version == ::mozc::zenz::kZenzWireVersionVerify &&
                  response.generation == 75 && debug == "ok" &&
                  token_info == "token-info";
    }
    ::close(fd);
  });

  EXPECT_TRUE(server.ServeOne(2000, &error)) << error;
  client.join();
  EXPECT_TRUE(client_ok);
}

TEST(PosixZenzScorerServerTest, RejectsSecondServerForSameUserEndpoint) {
  const ScopedTestDirectory test_directory;
  const std::string& directory = test_directory.path();
  const std::string socket_path = directory + "/scorer.sock";

  {
    PosixZenzScorerServer first(socket_path, {});
    std::string error;
    ASSERT_TRUE(first.Start(&error)) << error;

    PosixZenzScorerServer second(socket_path, {});
    EXPECT_FALSE(second.Start(&error));
    EXPECT_EQ(error, "lock_busy");
  }
}

TEST(PosixZenzScorerServerTest, LockComesBeforeStartAndKeepsOthersOut) {
  const ScopedTestDirectory test_directory;
  const std::string socket_path = test_directory.path() + "/scorer.sock";

  PosixZenzScorerServer first(socket_path, {});
  std::string error;
  ASSERT_TRUE(first.Lock(&error)) << error;
  // Held: a second scorer stops before it would load anything.
  PosixZenzScorerServer second(socket_path, {});
  EXPECT_FALSE(second.Lock(&error));
  EXPECT_EQ(error, "lock_busy");
  // The holder starts with the lock it took.
  EXPECT_TRUE(first.Lock(&error)) << error;
  EXPECT_TRUE(first.Start(&error)) << error;
  EXPECT_FALSE(first.Start(&error));
  EXPECT_EQ(error, "already_started");
}

// A client checks with a shared lock, held for a moment, whether a scorer
// runs. A scorer starting at that moment must not give up.
TEST(PosixZenzScorerServerTest, LockWaitsOutClientsBriefCheck) {
  const ScopedTestDirectory test_directory;
  const std::string& directory = test_directory.path();
  ASSERT_EQ(::mkdir(directory.c_str(), 0700), 0);
  const int check_fd =
      ::open((directory + "/scorer.lock").c_str(), O_CREAT | O_RDWR, 0600);
  ASSERT_GE(check_fd, 0);
  ASSERT_EQ(::flock(check_fd, LOCK_SH | LOCK_NB), 0);
  std::thread release([check_fd] {
    std::this_thread::sleep_for(std::chrono::milliseconds(3));
    ::flock(check_fd, LOCK_UN);
  });

  PosixZenzScorerServer server(directory + "/scorer.sock", {});
  std::string error;
  EXPECT_TRUE(server.Lock(&error)) << error;
  release.join();
  ::close(check_fd);
}

TEST(PosixZenzScorerServerTest, LockStaysBusyWhileAnotherHoldsIt) {
  const ScopedTestDirectory test_directory;
  const std::string& directory = test_directory.path();
  ASSERT_EQ(::mkdir(directory.c_str(), 0700), 0);
  const int holder_fd =
      ::open((directory + "/scorer.lock").c_str(), O_CREAT | O_RDWR, 0600);
  ASSERT_GE(holder_fd, 0);
  ASSERT_EQ(::flock(holder_fd, LOCK_SH | LOCK_NB), 0);

  PosixZenzScorerServer server(directory + "/scorer.sock", {});
  std::string error;
  EXPECT_FALSE(server.Lock(&error));
  EXPECT_EQ(error, "lock_busy");
  ::close(holder_fd);
}

int ConnectAndSendRequest(const std::string& socket_path,
                          uint32_t generation, const std::string& prompt) {
  const int fd = Connect(socket_path);
  if (fd < 0) {
    return -1;
  }
  ZenzWireRequestHeader header = {};
  header.magic = kZenzWireMagic;
  header.version = kZenzWireVersion;
  header.kind = kZenzWireKindRequest;
  header.generation = generation;
  header.timeout_msec = 1000;
  header.max_output_chars = 16;
  header.prompt_size = static_cast<uint32_t>(prompt.size());
  if (!WriteChunks(fd, &header, sizeof(header)) ||
      !WriteChunks(fd, prompt.data(), prompt.size())) {
    ::close(fd);
    return -1;
  }
  return fd;
}

// Running out of descriptors fails accept() with EMFILE. The listener is
// fine: the scorer goes on and serves the next client instead of stopping,
// which would reload the model. (macOS drops the connection accept() failed
// on; Linux keeps it waiting.)
TEST(PosixZenzScorerServerTest, ContinuesWhenAcceptRunsOutOfDescriptors) {
  const ScopedTestDirectory test_directory;
  const std::string socket_path = test_directory.path() + "/scorer.sock";
  PosixZenzScorerServer server(
      socket_path, [](const PosixZenzRequest& request) {
        PosixZenzResponse response;
        response.status = kZenzWireStatusOk;
        response.value = "after " + request.prompt;
        return response;
      });
  std::string error;
  ASSERT_TRUE(server.Start(&error)) << error;

  const int first_fd = ConnectAndSendRequest(socket_path, 31, "first");
  ASSERT_GE(first_fd, 0);

  // The lowest free descriptor becomes the limit: accept() has none left.
  const int probe_fd = ::open("/dev/null", O_RDONLY);
  ASSERT_GE(probe_fd, 0);
  ::close(probe_fd);
  rlimit original = {};
  ASSERT_EQ(::getrlimit(RLIMIT_NOFILE, &original), 0);
  rlimit lowered = original;
  lowered.rlim_cur = static_cast<rlim_t>(probe_fd);
  ASSERT_EQ(::setrlimit(RLIMIT_NOFILE, &lowered), 0);
  const bool continued = server.ServeOne(2000, &error);
  const std::string transient_error = error;
  ASSERT_EQ(::setrlimit(RLIMIT_NOFILE, &original), 0);
  ::close(first_fd);

  EXPECT_TRUE(continued) << transient_error;
  EXPECT_EQ(transient_error,
            "listener_transient_accept_errno_" + std::to_string(EMFILE));
  EXPECT_TRUE(PosixZenzScorerServer::IsTransientListenerError(transient_error));

  const int second_fd = ConnectAndSendRequest(socket_path, 32, "second");
  ASSERT_GE(second_fd, 0);
  // The first connection, where it is still waiting, is served first.
  for (int i = 0; i < 2; ++i) {
    pollfd descriptor = {};
    descriptor.fd = second_fd;
    descriptor.events = POLLIN;
    if (::poll(&descriptor, 1, 0) > 0) {
      break;
    }
    EXPECT_TRUE(server.ServeOne(2000, &error)) << error;
    EXPECT_FALSE(PosixZenzScorerServer::IsTransientListenerError(error))
        << error;
  }
  ZenzWireResponseHeader response = {};
  ASSERT_TRUE(ReadAll(second_fd, &response, sizeof(response)));
  EXPECT_EQ(response.kind, kZenzWireKindResponse);
  EXPECT_EQ(response.generation, 32u);
  EXPECT_EQ(response.status, kZenzWireStatusOk);
  std::string value(response.value_size, '\0');
  ASSERT_TRUE(ReadAll(second_fd, value.data(), value.size()));
  EXPECT_EQ(value, "after second");
  ::close(second_fd);
}

#if defined(__linux__)

TEST(PosixZenzScorerServerTest, RejectsSymlinkDirectory) {
  const std::string directory = MakeTestDirectory();
  const std::string target_directory = directory + "_target";
  const std::string socket_path = directory + "/scorer.sock";
  Cleanup(directory);
  ASSERT_EQ(::mkdir(target_directory.c_str(), 0700), 0);
  ASSERT_EQ(::symlink(target_directory.c_str(), directory.c_str()), 0);

  {
    PosixZenzScorerServer server(socket_path, {});
    std::string error;
    EXPECT_FALSE(server.Start(&error));
    EXPECT_EQ(error, "directory_not_directory");
  }
  struct stat status = {};
  EXPECT_NE(::lstat((target_directory + "/scorer.lock").c_str(), &status),
            0);
  EXPECT_NE(::lstat((target_directory + "/scorer.sock").c_str(), &status),
            0);
  EXPECT_EQ(::unlink(directory.c_str()), 0);
  EXPECT_EQ(::rmdir(target_directory.c_str()), 0);
}

TEST(PosixZenzScorerServerTest, DoesNotReplaceRegularFileAtSocketPath) {
  const ScopedTestDirectory test_directory;
  const std::string& directory = test_directory.path();
  ASSERT_EQ(::mkdir(directory.c_str(), 0700), 0);
  const std::string socket_path = directory + "/scorer.sock";
  const int fd = ::open(socket_path.c_str(), O_CREAT | O_EXCL | O_WRONLY, 0600);
  ASSERT_GE(fd, 0);
  ASSERT_EQ(::close(fd), 0);

  {
    PosixZenzScorerServer server(socket_path, {});
    std::string error;
    EXPECT_FALSE(server.Start(&error));
    EXPECT_EQ(error, "socket_path_not_socket");
  }
  struct stat status = {};
  ASSERT_EQ(::lstat(socket_path.c_str(), &status), 0);
  EXPECT_TRUE(S_ISREG(status.st_mode));
}

TEST(PosixZenzScorerServerTest, DoesNotFollowSymlinkLockFile) {
  const ScopedTestDirectory test_directory;
  const std::string& directory = test_directory.path();
  ASSERT_EQ(::mkdir(directory.c_str(), 0700), 0);
  const std::string sentinel_path = directory + "/sentinel";
  const std::string lock_path = directory + "/scorer.lock";
  const int fd = ::open(sentinel_path.c_str(), O_CREAT | O_EXCL | O_WRONLY,
                        0600);
  ASSERT_GE(fd, 0);
  ASSERT_EQ(::close(fd), 0);
  ASSERT_EQ(::symlink(sentinel_path.c_str(), lock_path.c_str()), 0);

  {
    PosixZenzScorerServer server(directory + "/scorer.sock", {});
    std::string error;
    EXPECT_FALSE(server.Start(&error));
    EXPECT_FALSE(error.empty());
  }
  struct stat status = {};
  ASSERT_EQ(::lstat(lock_path.c_str(), &status), 0);
  EXPECT_TRUE(S_ISLNK(status.st_mode));
  ASSERT_EQ(::lstat(sentinel_path.c_str(), &status), 0);
  EXPECT_TRUE(S_ISREG(status.st_mode));
  EXPECT_EQ(::unlink(sentinel_path.c_str()), 0);
}

TEST(PosixZenzScorerServerTest, ClientDisconnectDoesNotSendSigpipe) {
  const ScopedTestDirectory test_directory;
  const std::string& directory = test_directory.path();
  const std::string socket_path = directory + "/scorer.sock";
  std::atomic<bool> client_closed{false};
  std::atomic<bool> backend_called{false};

  {
    PosixZenzScorerServer server(
        socket_path, [&](const PosixZenzRequest& request) {
          backend_called.store(true);
          EXPECT_EQ(request.prompt, "synthetic");
          while (!client_closed.load()) {
            std::this_thread::yield();
          }
          PosixZenzResponse response;
          response.status = kZenzWireStatusOk;
          response.value = "reply";
          return response;
        });
    std::string error;
    ASSERT_TRUE(server.Start(&error)) << error;

    bool client_ok = false;
    std::thread client([&]() {
      const int fd = Connect(socket_path);
      if (fd >= 0) {
        constexpr char kPrompt[] = "synthetic";
        ZenzWireRequestHeader header = {};
        header.magic = kZenzWireMagic;
        header.version = kZenzWireVersion;
        header.kind = kZenzWireKindRequest;
        header.generation = 21;
        header.timeout_msec = 1000;
        header.max_output_chars = 16;
        header.prompt_size = sizeof(kPrompt) - 1;
        client_ok = WriteChunks(fd, &header, sizeof(header)) &&
                    WriteChunks(fd, kPrompt, sizeof(kPrompt) - 1);
        ::close(fd);
      }
      client_closed.store(true);
    });

    EXPECT_TRUE(server.ServeOne(2000, &error));
    client.join();
    EXPECT_TRUE(client_ok);
    EXPECT_TRUE(backend_called.load());
    EXPECT_EQ(error, "response_write_failed");
  }
}

TEST(PosixZenzScorerServerTest, UnreadClientCannotBlockWritePastDeadline) {
  const ScopedTestDirectory test_directory;
  const std::string& directory = test_directory.path();
  const std::string socket_path = directory + "/scorer.sock";

  {
    PosixZenzScorerServer server(
        socket_path, [](const PosixZenzRequest&) {
          PosixZenzResponse response;
          response.status = kZenzWireStatusOk;
          // Within the protocol maximum, but much larger than the socket
          // send buffer. A peer that does not read must not hang the scorer.
          response.value.assign(1024 * 1024, 'x');
          return response;
        });
    std::string error;
    ASSERT_TRUE(server.Start(&error)) << error;

    std::mutex mu;
    std::condition_variable cv;
    bool served = false;
    bool client_ok = false;
    std::thread client([&] {
      const int fd = Connect(socket_path);
      if (fd < 0) {
        return;
      }
      const int small_buffer = 4096;
      ::setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &small_buffer,
                   sizeof(small_buffer));
      constexpr char kPrompt[] = "p";
      ZenzWireRequestHeader header = {};
      header.magic = kZenzWireMagic;
      header.version = kZenzWireVersion;
      header.kind = kZenzWireKindRequest;
      header.generation = 19;
      header.timeout_msec = 1500;
      header.max_output_chars = 256;
      header.prompt_size = sizeof(kPrompt) - 1;
      client_ok = WriteChunks(fd, &header, sizeof(header)) &&
                  WriteChunks(fd, kPrompt, sizeof(kPrompt) - 1);
      // The old blocking send() only returns when this client finally closes.
      // A short bounded watchdog avoids an indefinitely hung regression test.
      {
        std::unique_lock<std::mutex> lock(mu);
        cv.wait_for(lock, std::chrono::seconds(4), [&] { return served; });
      }
      ::close(fd);
    });

    const auto start = std::chrono::steady_clock::now();
    const bool serve_ok = server.ServeOne(2000, &error);
    const auto elapsed = std::chrono::steady_clock::now() - start;
    {
      std::lock_guard<std::mutex> lock(mu);
      served = true;
    }
    cv.notify_all();
    client.join();

    EXPECT_TRUE(client_ok);
    EXPECT_TRUE(serve_ok) << error;
    EXPECT_EQ(error, "response_write_failed");
    EXPECT_LT(elapsed, std::chrono::milliseconds(2500));
  }
}

TEST(PosixZenzScorerServerTest, DoesNotUnlinkReplacementSocketOnShutdown) {
  const ScopedTestDirectory test_directory;
  const std::string& directory = test_directory.path();
  const std::string socket_path = directory + "/scorer.sock";
  const std::string renamed_socket_path = directory + "/original.sock";
  int replacement_fd = -1;
  struct stat replacement_identity = {};

  {
    PosixZenzScorerServer server(socket_path, {});
    std::string error;
    ASSERT_TRUE(server.Start(&error)) << error;

    // Keep the original filesystem inode alive so the replacement cannot
    // reuse it.  Only this test's own temporary Unix socket is moved.
    ASSERT_EQ(::rename(socket_path.c_str(), renamed_socket_path.c_str()), 0);
    replacement_fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    ASSERT_GE(replacement_fd, 0);
    sockaddr_un address = {};
    address.sun_family = AF_UNIX;
    std::memcpy(address.sun_path, socket_path.c_str(),
                socket_path.size() + 1);
    const socklen_t length = static_cast<socklen_t>(
        offsetof(sockaddr_un, sun_path) + socket_path.size() + 1);
    ASSERT_EQ(::bind(replacement_fd,
                     reinterpret_cast<const sockaddr*>(&address), length), 0);
    ASSERT_EQ(::lstat(socket_path.c_str(), &replacement_identity), 0);
    EXPECT_TRUE(S_ISSOCK(replacement_identity.st_mode));
  }

  struct stat after_shutdown = {};
  ASSERT_EQ(::lstat(socket_path.c_str(), &after_shutdown), 0)
      << "Shutdown must not unlink a different socket";
  EXPECT_EQ(after_shutdown.st_dev, replacement_identity.st_dev);
  EXPECT_EQ(after_shutdown.st_ino, replacement_identity.st_ino);
  if (replacement_fd >= 0) {
    ::close(replacement_fd);
  }
  ::unlink(renamed_socket_path.c_str());
}

#endif  // __linux__

}  // namespace
}  // namespace zenz_scorer
}  // namespace mozc
