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
  return "/tmp/titiq_zenz_scorer_test_" + std::to_string(::geteuid()) + "_" +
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
          EXPECT_FALSE(request.stable_prefix);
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

TEST(PosixZenzScorerServerTest, RerankPreparationIsSeparateFromConversion) {
  const ScopedTestDirectory directory;
  const std::string path = directory.path() + "/scorer.sock";
  int calls = 0;
  PosixZenzScorerServer server(path, [&](const PosixZenzRequest& request) {
    ++calls;
    EXPECT_TRUE(request.prepare_rerank);
    EXPECT_FALSE(request.verify);
    EXPECT_FALSE(request.rerank);
    EXPECT_TRUE(request.prompt.empty());
    EXPECT_TRUE(request.verify_target.empty());
    return PosixZenzResponse{};
  });
  std::string error;
  ASSERT_TRUE(server.Start(&error));
  for (int length : {1, 0}) {
    const int fd = Connect(path);
    ASSERT_GE(fd, 0);
    ZenzWireRequestHeader header = {};
    header.magic = kZenzWireMagic;
    header.version = kZenzWireVersion;
    header.kind = zenz::kZenzWireKindPrepareRerank;
    header.prompt_size = length;
    ASSERT_TRUE(WriteChunks(fd, &header, sizeof(header)));
    ASSERT_TRUE(server.ServeOne(2000, &error));
    ZenzWireResponseHeader ack = {};
    ASSERT_TRUE(ReadAll(fd, &ack, sizeof(ack)));
    EXPECT_EQ(ack.status == kZenzWireStatusOk, length == 0);
    EXPECT_EQ(calls, length == 0 ? 1 : 0);
    ::close(fd);
  }
}

TEST(PosixZenzScorerServerTest, RerankBudgetIsIndependentOfTransportTimeout) {
  const ScopedTestDirectory directory;
  const std::string path = directory.path() + "/scorer.sock";
  PosixZenzRequest received;
  PosixZenzScorerServer server(path, [&](const PosixZenzRequest& request) {
    received = request;
    PosixZenzResponse response;
    response.status = kZenzWireStatusOk;
    return response;
  });
  std::string error;
  ASSERT_TRUE(server.Start(&error));
  const auto check = [&](bool rerank, uint32_t budget, uint32_t transport) {
    SCOPED_TRACE(budget);
    const int fd = Connect(path);
    ASSERT_GE(fd, 0);
    ZenzWireRequestHeader header = {};
    header.magic = kZenzWireMagic;
    header.kind = kZenzWireKindRequest;
    header.version =
        rerank ? zenz::kZenzWireVersionRerank : zenz::kZenzWireVersionVerify;
    header.timeout_msec = budget;
    header.prompt_size = 1;
    const std::string target = rerank ? std::string("Ba\0b", 4) : "a";
    zenz::ZenzWireVerifyHeader size = {static_cast<uint32_t>(target.size())};
    ASSERT_TRUE(WriteChunks(fd, &header, sizeof(header)));
    ASSERT_TRUE(WriteChunks(fd, &size, sizeof(size)));
    ASSERT_TRUE(WriteChunks(fd, "p", 1));
    ASSERT_TRUE(WriteChunks(fd, target.data(), target.size()));
    ASSERT_TRUE(server.ServeOne(2000, &error));
    ZenzWireResponseHeader response = {};
    ASSERT_TRUE(ReadAll(fd, &response, sizeof(response)));
    ::close(fd);
    EXPECT_EQ(response.status, kZenzWireStatusOk);
    EXPECT_EQ(received.rerank, rerank);
    EXPECT_EQ(received.timeout_msec, transport);
    EXPECT_EQ(received.rerank_budget_msec, rerank ? budget : 0);
  };
  check(true, 0, 30000);
  check(true, 1, 50);
  check(true, 40, 50);
  check(true, 41, 50);
  check(true, 51, 51);
  check(true, 30001, 30000);
  check(false, 40, 50);
}

TEST(PosixZenzScorerServerTest, HomophonesRequireInitialCheckAndBoundedList) {
  const ScopedTestDirectory directory;
  const std::string path = directory.path() + "/scorer.sock";
  int calls = 0;
  PosixZenzScorerServer server(path, [&](const PosixZenzRequest& request) {
    ++calls;
    EXPECT_TRUE(request.verify && request.prepare_rerank);
    EXPECT_FALSE(request.rerank || request.stable_prefix);
    EXPECT_EQ(request.verify_target, "a");
    EXPECT_EQ(request.homophones.front(), "a");
    EXPECT_EQ(request.homophones.size(), request.initial_space_batch ? 2 : 8);
    PosixZenzResponse response;
    response.status = kZenzWireStatusOk;
    response.token_info = "info";
    response.value = std::string(1, 1);
    return response;
  });
  std::string error;
  ASSERT_TRUE(server.Start(&error));
  const int peer = Connect(path);
  ASSERT_GE(peer, 0);
  ZenzWireRequestHeader probe = {};
  probe.magic = kZenzWireMagic;
  probe.version = kZenzWireVersion;
  probe.kind = zenz::kZenzWireKindProbeHomophones;
  ASSERT_TRUE(WriteChunks(peer, &probe, sizeof(probe)));
  ASSERT_TRUE(server.ServeOne(2000, &error));
  ZenzWireResponseHeader ack = {};
  ASSERT_TRUE(ReadAll(peer, &ack, sizeof(ack)));
  ASSERT_EQ(ack.value_size, 1);
  uint8_t version = 0;
  ASSERT_TRUE(ReadAll(peer, &version, sizeof(version)));
  ::close(peer);
  EXPECT_EQ(version, zenz::kZenzWireVersionHomophones);
  const auto check = [&](uint32_t preload, const std::string& text,
                         bool valid) {
    const int fd = Connect(path);
    ASSERT_GE(fd, 0);
    ZenzWireRequestHeader header = {};
    header.magic = kZenzWireMagic;
    header.kind = kZenzWireKindRequest;
    header.version = version;
    header.max_output_chars = preload;
    header.prompt_size = 1;
    zenz::ZenzWireVerifyHeader size = {static_cast<uint32_t>(text.size())};
    ASSERT_TRUE(WriteChunks(fd, &header, sizeof(header)));
    ASSERT_TRUE(WriteChunks(fd, &size, sizeof(size)));
    ASSERT_TRUE(WriteChunks(fd, "p", 1));
    ASSERT_TRUE(WriteChunks(fd, text.data(), text.size()));
    ASSERT_TRUE(server.ServeOne(2000, &error));
    ZenzWireResponseHeader response = {};
    ASSERT_TRUE(ReadAll(fd, &response, sizeof(response)));
    EXPECT_EQ(response.status == kZenzWireStatusOk, valid);
    EXPECT_EQ(response.version, version);
    zenz::ZenzWireTokenInfoHeader info = {};
    ASSERT_TRUE(ReadAll(fd, &info, sizeof(info)));
    EXPECT_EQ(info.token_info_size, valid ? 4 : 0);
    ::close(fd);
  };
  const auto live = zenz::kZenzVerifyLivePreload;
  const std::string two("a\0b", 3);
  const std::string eight("a\0b\0c\0d\0e\0f\0g\0h", 15);
  check(0, two, false);
  check(live, "a", false);
  check(live, two + '\0', false);
  check(live, eight + '\0' + "i", false);
  EXPECT_EQ(calls, 0);
  check(zenz::kZenzVerifyPreload, two, true);
  check(live, eight, true);
  EXPECT_EQ(calls, 2);
}

TEST(PosixZenzScorerServerTest, BatchVerifyRequiresBranchAndTwoSentences) {
  const ScopedTestDirectory directory;
  const std::string path = directory.path() + "/scorer.sock";
  int calls = 0;
  PosixZenzScorerServer server(path, [&](const PosixZenzRequest& request) {
    ++calls;
    EXPECT_TRUE(request.verify);
    EXPECT_TRUE(request.want_token_info);
    EXPECT_FALSE(request.prepare_rerank);
    EXPECT_FALSE(request.rerank);
    EXPECT_EQ(request.branch_id, zenz::kFirstZenzBranchId);
    EXPECT_EQ(request.verify_target, "a");
    EXPECT_EQ(request.verify_alternative, "b");
    PosixZenzResponse response;
    response.status = kZenzWireStatusOk;
    response.token_info = "info";
    return response;
  });
  std::string error;
  ASSERT_TRUE(server.Start(&error)) << error;
  const auto check = [&](uint32_t branch, const std::string& target,
                         bool valid) {
    const int fd = Connect(path);
    ASSERT_GE(fd, 0);
    ZenzWireRequestHeader request = {};
    request.magic = kZenzWireMagic;
    request.version = zenz::kZenzWireVersionBatchVerify;
    request.kind = kZenzWireKindRequest;
    request.max_output_chars = branch;
    request.prompt_size = 1;
    zenz::ZenzWireVerifyHeader header = {static_cast<uint32_t>(target.size())};
    ASSERT_TRUE(WriteChunks(fd, &request, sizeof(request)));
    ASSERT_TRUE(WriteChunks(fd, &header, sizeof(header)));
    ASSERT_TRUE(WriteChunks(fd, "p", 1));
    ASSERT_TRUE(WriteChunks(fd, target.data(), target.size()));
    ASSERT_TRUE(server.ServeOne(2000, &error)) << error;
    ZenzWireResponseHeader response = {};
    ASSERT_TRUE(ReadAll(fd, &response, sizeof(response)));
    EXPECT_EQ(response.version, request.version);
    EXPECT_EQ(response.status,
              valid ? kZenzWireStatusOk : zenz::kZenzWireStatusError);
    zenz::ZenzWireTokenInfoHeader info = {};
    ASSERT_TRUE(ReadAll(fd, &info, sizeof(info)));
    EXPECT_EQ(info.token_info_size, valid ? 4 : 0);
    ::close(fd);
  };
  const auto branch = zenz::kFirstZenzBranchId;
  const std::string pair("a\0b", 3);
  check(0, pair, false);
  check(zenz::kZenzVerifyPreload, pair, false);
  check(branch, "a", false);
  check(branch, std::string("a\0", 2), false);
  check(branch, std::string("\0b", 2), false);
  check(branch, std::string("a\0b\0c", 5), false);
  EXPECT_EQ(calls, 0);
  check(branch, pair, true);
  EXPECT_EQ(calls, 1);
}

void CheckSentencePreload(uint32_t hint, bool isolated, bool wide,
                          bool continuation = false) {
  const ScopedTestDirectory test_directory;
  const std::string socket_path = test_directory.path() + "/scorer.sock";

  PosixZenzScorerServer server(socket_path,
                               [=](const PosixZenzRequest& request) {
                                 EXPECT_TRUE(request.verify);
                                 EXPECT_EQ(request.initial_space_batch, wide);
                                 EXPECT_EQ(request.stable_prefix, isolated);
                                 EXPECT_EQ(request.prepare_rerank,
                                           !continuation);
                                 EXPECT_EQ(request.branch_id,
                                           continuation ? hint : 0);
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
    request.max_output_chars = hint;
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

TEST(PosixZenzScorerServerTest, ServesSentenceCheckInVersion3) {
  CheckSentencePreload(zenz::kZenzVerifyStablePrefix, true, false);
  CheckSentencePreload(zenz::kZenzVerifyPreload, false, true);
  CheckSentencePreload(zenz::kZenzVerifyLivePreload, false, false);
  CheckSentencePreload(zenz::kFirstZenzBranchId, false, false, true);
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

TEST(PosixZenzScorerServerTest, FailedStartReleasesOnlyItsOwnLock) {
  const ScopedTestDirectory test_directory;
  ASSERT_EQ(::mkdir(test_directory.path().c_str(), 0700), 0);
  const std::string socket_path = test_directory.path() + "/scorer.sock";
  const int fd = ::open(socket_path.c_str(), O_CREAT | O_EXCL | O_WRONLY, 0600);
  ASSERT_GE(fd, 0);
  ASSERT_EQ(::close(fd), 0);

  for (const bool lock_first : {true, false}) {
    PosixZenzScorerServer second(socket_path, {});
    std::string error;
    {
      PosixZenzScorerServer first(socket_path, {});
      if (lock_first) {
        ASSERT_TRUE(first.Lock(&error)) << error;
      }
      ASSERT_FALSE(first.Start(&error));
      ASSERT_EQ(error, "socket_path_not_socket");
      if (lock_first) {
        EXPECT_FALSE(second.Lock(&error));
        EXPECT_EQ(error, "lock_busy");
      } else {
        EXPECT_TRUE(second.Lock(&error)) << error;
      }
    }
    EXPECT_TRUE(second.Lock(&error)) << error;
  }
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

}  // namespace
}  // namespace zenz_scorer
}  // namespace mozc
