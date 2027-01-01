#include "session/zenz_unix_socket_client.h"

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string>
#include <thread>
#include <utility>

#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "testing/gunit.h"
#include "zenz/zenz_token_info.h"
#include "zenz/zenz_wire_protocol.h"

#include <fcntl.h>
#include <poll.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <libproc.h>
#endif  // __APPLE__

namespace mozc {
namespace session {
namespace {

using ::mozc::zenz::kZenzWireKindRequest;
using ::mozc::zenz::kZenzWireKindResponse;
using ::mozc::zenz::kZenzWireMagic;
using ::mozc::zenz::kZenzWireStatusOk;
using ::mozc::zenz::kZenzWireVersion;
using ::mozc::zenz::ZenzWireRequestHeader;
using ::mozc::zenz::ZenzWireResponseHeader;

// The socket path has to fit in sockaddr_un::sun_path (104 bytes on macOS),
// and Bazel's TEST_TMPDIR is longer than that, so the endpoint directory is
// created directly under /tmp and removed by the destructor.
class ScopedSocketDirectory {
 public:
  ScopedSocketDirectory() {
    char directory_template[] = "/tmp/mozc_zenz_socket_test.XXXXXX";
    char* directory = ::mkdtemp(directory_template);
    if (directory != nullptr) {
      directory_ = directory;
      socket_path_ = directory_ + "/scorer.sock";
    }
  }

  // Everything in the directory goes with it: a fake scorer may leave its
  // socket or lock behind after the test has stopped waiting for it.
  ~ScopedSocketDirectory() {
    if (!directory_.empty()) {
      std::error_code error;
      std::filesystem::remove_all(directory_, error);
    }
  }

  const std::string& directory() const { return directory_; }
  const std::string& socket_path() const { return socket_path_; }

 private:
  std::string directory_;
  std::string socket_path_;
};

bool ReadAll(int fd, void* data, size_t size) {
  uint8_t* current = static_cast<uint8_t*>(data);
  size_t remaining = size;
  while (remaining > 0) {
    const ssize_t read_size = ::recv(fd, current, remaining, 0);
    if (read_size <= 0) {
      return false;
    }
    current += read_size;
    remaining -= static_cast<size_t>(read_size);
  }
  return true;
}

bool WriteAll(int fd, const void* data, size_t size) {
  // A client that stops reading early (an older scorer's answer to a check)
  // must fail this write, not end the test with SIGPIPE.
#if defined(SO_NOSIGPIPE)
  const int enabled = 1;
  ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
  constexpr int kSendFlags = 0;
#else
  constexpr int kSendFlags = MSG_NOSIGNAL;
#endif
  const uint8_t* current = static_cast<const uint8_t*>(data);
  size_t remaining = size;
  while (remaining > 0) {
    const ssize_t written = ::send(fd, current, remaining, kSendFlags);
    if (written <= 0) {
      return false;
    }
    current += written;
    remaining -= static_cast<size_t>(written);
  }
  return true;
}

int CreateListeningSocket(const std::string& socket_path) {
  const int server_fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
  if (server_fd < 0) {
    return -1;
  }

  sockaddr_un address = {};
  address.sun_family = AF_UNIX;
  std::memcpy(address.sun_path, socket_path.c_str(), socket_path.size() + 1);
  const socklen_t address_length = static_cast<socklen_t>(
      offsetof(sockaddr_un, sun_path) + socket_path.size() + 1);
#if defined(__APPLE__)
  address.sun_len = static_cast<uint8_t>(address_length);
#endif

  if (::bind(server_fd, reinterpret_cast<const sockaddr*>(&address),
             address_length) != 0 ||
      ::chmod(socket_path.c_str(), 0600) != 0 ||
      ::listen(server_fd, 1) != 0) {
    ::close(server_fd);
    return -1;
  }
  return server_fd;
}

// Serves one request. In version 2 the response carries |token_info|; an
// |answer_version| of 1 to a version 2 request plays an older scorer.
bool ServeOneRequest(int server_fd, const ZenzLiveRequest& expected_request,
                     const std::string& response_value,
                     const std::string& response_debug,
                     uint16_t expected_version = kZenzWireVersion,
                     uint16_t answer_version = kZenzWireVersion,
                     const std::string& token_info = "") {
  pollfd descriptor = {};
  descriptor.fd = server_fd;
  descriptor.events = POLLIN;
  if (::poll(&descriptor, 1, 2000) <= 0) {
    return false;
  }

  const int client_fd = ::accept(server_fd, nullptr, nullptr);
  if (client_fd < 0) {
    return false;
  }

  ZenzWireRequestHeader request_header = {};
  std::string received_prompt;
  bool ok = ReadAll(client_fd, &request_header, sizeof(request_header));
  // A sentence check (version 3) sends the sentence's size first and the
  // sentence after the prompt.
  ::mozc::zenz::ZenzWireVerifyHeader verify_header = {};
  const bool verify =
      ok && (request_header.version == zenz::kZenzWireVersionVerify ||
             request_header.version == zenz::kZenzWireVersionRerank ||
             request_header.version == zenz::kZenzWireVersionHomophones ||
             request_header.version == zenz::kZenzWireVersionBatchVerify);
  if (verify) {
    ok = ReadAll(client_fd, &verify_header, sizeof(verify_header)) &&
         verify_header.target_size <= 4096;
  }
  if (ok && request_header.prompt_size <= 4096) {
    received_prompt.assign(request_header.prompt_size, '\0');
    if (request_header.prompt_size > 0) {
      ok = ReadAll(client_fd, received_prompt.data(),
                   request_header.prompt_size);
    }
  } else {
    ok = false;
  }
  std::string received_target(verify ? verify_header.target_size : 0, '\0');
  if (ok && !received_target.empty()) {
    ok = ReadAll(client_fd, received_target.data(), received_target.size());
  }
  ok = ok && received_target == (verify ? expected_request.verify_target : "");

  ok = ok && request_header.magic == kZenzWireMagic &&
       request_header.version == expected_version &&
       request_header.kind == kZenzWireKindRequest &&
       request_header.generation == expected_request.generation &&
       request_header.timeout_msec == expected_request.timeout_msec &&
       request_header.max_output_chars == expected_request.max_output_chars &&
       received_prompt == expected_request.prompt;

  ZenzWireResponseHeader response_header = {};
  response_header.magic = kZenzWireMagic;
  response_header.version = answer_version;
  response_header.kind = kZenzWireKindResponse;
  response_header.generation = expected_request.generation;
  response_header.status = answer_version == expected_version
                               ? kZenzWireStatusOk
                               : ::mozc::zenz::kZenzWireStatusError;
  response_header.latency_msec = 7;
  response_header.value_size = static_cast<uint32_t>(response_value.size());
  response_header.debug_size = static_cast<uint32_t>(response_debug.size());

  ok = ok && WriteAll(client_fd, &response_header, sizeof(response_header));
  // The client stops reading at an answer in another version, and may close
  // before the rest is written.
  const bool rest_may_go_unread = answer_version != expected_version;
  const auto write_rest = [&](const void* data, size_t size) {
    return WriteAll(client_fd, data, size) || rest_may_go_unread;
  };
  const bool with_token_info =
      answer_version >= ::mozc::zenz::kZenzWireVersionTokenInfo;
  ::mozc::zenz::ZenzWireTokenInfoHeader token_info_header = {
      static_cast<uint32_t>(token_info.size())};
  if (with_token_info) {
    ok = ok && write_rest(&token_info_header, sizeof(token_info_header));
  }
  ok = ok && write_rest(response_value.data(), response_value.size());
  ok = ok && write_rest(response_debug.data(), response_debug.size());
  if (with_token_info) {
    ok = ok && write_rest(token_info.data(), token_info.size());
  }
  ::close(client_fd);
  return ok;
}

ZenzLiveRequest MakeRequest(uint32_t generation, const std::string& prompt,
                            uint32_t timeout_msec) {
  ZenzLiveRequest request;
  request.generation = generation;
  request.key = "reading";
  request.prompt = prompt;
  request.timeout_msec = timeout_msec;
  request.max_output_chars = 128;
  return request;
}

TEST(ZenzUnixSocketClientTest, ExchangesSharedWireProtocolWithoutLaunching) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());
  ASSERT_LT(socket_directory.socket_path().size(),
            sizeof(sockaddr_un::sun_path));

  const int server_fd =
      CreateListeningSocket(socket_directory.socket_path());
  ASSERT_GE(server_fd, 0);

  const ZenzLiveRequest request =
      MakeRequest(37, "zenz prompt payload", 1000);
  const std::string expected_value = "zenz result";
  const std::string expected_debug = "fake_server_ok";
  std::atomic<bool> server_ok = false;
  std::atomic<int> launch_count = 0;

  std::thread server([&] {
    server_ok.store(ServeOneRequest(server_fd, request, expected_value,
                                    expected_debug));
  });

  ZenzUnixSocketClient client(
      socket_directory.socket_path(),
      [&] {
        ++launch_count;
        return true;
      });
  EXPECT_TRUE(client.IsAvailable());

  const ZenzLiveResponse response = client.Convert(request);
  server.join();
  ::close(server_fd);

  EXPECT_TRUE(server_ok.load());
  EXPECT_EQ(launch_count.load(), 0);
  EXPECT_TRUE(response.ok);
  EXPECT_FALSE(response.timeout);
  EXPECT_EQ(response.generation, request.generation);
  EXPECT_EQ(response.key, request.key);
  EXPECT_EQ(response.value, expected_value);
  EXPECT_EQ(response.debug, expected_debug);
}

TEST(ZenzUnixSocketClientTest, ChecksSentenceInVersion3) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());
  const int server_fd =
      CreateListeningSocket(socket_directory.socket_path());
  ASSERT_GE(server_fd, 0);

  ::mozc::zenz::ZenzTokenInfo own;
  own.bytes = "飴";
  own.logprob = -2.5f;
  own.top = {{"雨", -0.1f}, {"飴", -2.5f}};
  ::mozc::zenz::ZenzTokenInfo end;
  end.logprob = -0.01f;
  end.top = {{"", -0.01f}};
  const std::string token_info =
      ::mozc::zenz::EncodeZenzTokenInfo({own, end});

  ZenzLiveRequest request = MakeRequest(41, "prompt", 1000);
  request.verify = true;
  request.verify_target = "飴";
  std::atomic<bool> server_ok = false;
  std::thread server([&] {
    server_ok.store(ServeOneRequest(
        server_fd, request, "", "verify", ::mozc::zenz::kZenzWireVersionVerify,
        ::mozc::zenz::kZenzWireVersionVerify, token_info));
  });
  ZenzUnixSocketClient client(socket_directory.socket_path());
  const ZenzLiveResponse response = client.Convert(request);
  server.join();
  ::close(server_fd);

  EXPECT_TRUE(server_ok.load());
  EXPECT_TRUE(response.ok);
  EXPECT_TRUE(response.value.empty());
  ASSERT_EQ(response.tokens.size(), 2);
  EXPECT_EQ(response.tokens[0].bytes, "飴");
  EXPECT_EQ(response.tokens[0].top[0].bytes, "雨");
  EXPECT_TRUE(response.tokens[1].bytes.empty());
}

TEST(ZenzUnixSocketClientTest, RerankPreparationSendsOnlyHeaderOncePerSocket) {
  ScopedSocketDirectory directory;
  const int fd = CreateListeningSocket(directory.socket_path());
  ASSERT_GE(fd, 0);
  ZenzLiveRequest hint = MakeRequest(42, "ignored", 1000);
  hint.prepare_rerank = true;
  hint.verify_target = "ignored";
  std::thread server([&] {
    pollfd ready{fd, POLLIN, 0};
    ASSERT_GT(::poll(&ready, 1, 2000), 0);
    const int peer = ::accept(fd, nullptr, nullptr);
    ASSERT_GE(peer, 0);
    ZenzWireRequestHeader header = {};
    EXPECT_TRUE(ReadAll(peer, &header, sizeof(header)));
    EXPECT_EQ(header.magic, kZenzWireMagic);
    EXPECT_EQ(header.version, kZenzWireVersion);
    EXPECT_EQ(header.kind, zenz::kZenzWireKindPrepareRerank);
    EXPECT_EQ(header.prompt_size, 0);
    EXPECT_EQ(header.generation, 0);
    EXPECT_EQ(header.timeout_msec, 0);
    EXPECT_EQ(header.max_output_chars, 0);
    ZenzWireResponseHeader ack = {};
    ack.magic = kZenzWireMagic;
    ack.version = kZenzWireVersion;
    ack.kind = kZenzWireKindResponse;
    ack.status = kZenzWireStatusOk;
    EXPECT_TRUE(WriteAll(peer, &ack, sizeof(ack)));
    char extra;
    EXPECT_EQ(::recv(peer, &extra, 1, 0), 0);
    ::close(peer);
  });
  ZenzUnixSocketClient client(directory.socket_path());
  client.Convert(hint);
  server.join();
  client.Convert(hint);
  pollfd ready{fd, POLLIN, 0};
  EXPECT_EQ(::poll(&ready, 1, 0), 0);
  ::close(fd);
}

void CheckPreload(ZenzLiveRequest::Preload preload, bool stable,
                  uint32_t wire) {
  ScopedSocketDirectory directory;
  const int fd = CreateListeningSocket(directory.socket_path());
  ASSERT_GE(fd, 0);
  ZenzLiveRequest request = MakeRequest(42, "prompt", 1000);
  request.verify = true;
  request.stable_prefix = stable;
  request.preload = preload;
  request.verify_target = "飴";
  ZenzLiveRequest expected = request;
  expected.max_output_chars = wire;
  zenz::ZenzTokenInfo end;
  end.logprob = -0.01f;
  std::thread server([&] {
    EXPECT_TRUE(ServeOneRequest(
        fd, expected, "", "verify", zenz::kZenzWireVersionVerify,
        zenz::kZenzWireVersionVerify, zenz::EncodeZenzTokenInfo({end})));
  });
  ZenzUnixSocketClient client(directory.socket_path());
  EXPECT_TRUE(client.Convert(request).ok);
  server.join();
  ::close(fd);
}

TEST(ZenzUnixSocketClientTest, RerankFirstCheckKeepsVersion3) {
  using Preload = ZenzLiveRequest::Preload;
  CheckPreload(Preload::kSpace, true, zenz::kZenzVerifyStablePrefix);
  CheckPreload(Preload::kSpace, false, zenz::kZenzVerifyPreload);
  CheckPreload(Preload::kLive, false, zenz::kZenzVerifyLivePreload);
}

#if defined(__APPLE__)
TEST(ZenzUnixSocketClientTest, HomophonePreparationAlsoAuthorizesFirstBatch) {
  ScopedSocketDirectory directory;
  const int fd = CreateListeningSocket(directory.socket_path());
  ASSERT_GE(fd, 0);
  ZenzUnixSocketClient client(directory.socket_path());
  client.SetProbeTimeoutForTesting(absl::Seconds(1));
  ZenzLiveRequest hint = MakeRequest(1, "not sent", 1000);
  hint.prepare_rerank = true;
  hint.probe_homophones = true;
  ZenzLiveRequest request = MakeRequest(2, "prompt", 1000);
  request.verify = true;
  request.verify_target = "漢字";
  request.preload = ZenzLiveRequest::Preload::kSpace;
  request.homophones = {"漢字", "幹事"};
  std::thread server([&] {
    pollfd ready{fd, POLLIN, 0};
    ASSERT_GT(::poll(&ready, 1, 2000), 0);
    const int peer = ::accept(fd, nullptr, nullptr);
    ASSERT_GE(peer, 0);
    ZenzWireRequestHeader header = {};
    EXPECT_TRUE(ReadAll(peer, &header, sizeof(header)));
    EXPECT_EQ(header.kind, zenz::kZenzWireKindProbeHomophones);
    EXPECT_EQ(header.prompt_size, 0);
    EXPECT_EQ(header.generation, 0);
    ZenzWireResponseHeader ack = {};
    ack.magic = kZenzWireMagic;
    ack.version = kZenzWireVersion;
    ack.kind = kZenzWireKindResponse;
    ack.status = kZenzWireStatusOk;
    ack.value_size = 1;
    const uint8_t version = zenz::kZenzWireVersionHomophones;
    EXPECT_TRUE(WriteAll(peer, &ack, sizeof(ack)));
    EXPECT_TRUE(WriteAll(peer, &version, 1));
    ::close(peer);
    ZenzLiveRequest expected = request;
    expected.max_output_chars = zenz::kZenzVerifyPreload;
    expected.verify_target += std::string(1, '\0') + "幹事";
    zenz::ZenzTokenInfo end;
    end.logprob = -0.01f;
    for (const auto& payload :
         {std::string{1, 1}, std::string{1, 2}, std::string{1, 4},
          std::string{0, 1}, std::string{1, 0}, std::string{1, 1, 1}}) {
      EXPECT_TRUE(ServeOneRequest(fd, expected, payload, "verify rinna=1",
                                  version, version,
                                  zenz::EncodeZenzTokenInfo({end})));
    }
  });
  client.Convert(hint);
  for (int i = 0; i < 6; ++i) {
    const auto response = client.Convert(request);
    EXPECT_TRUE(response.ok);
    EXPECT_EQ(response.tokens.size(), 1);
    EXPECT_EQ(response.homophone_index, i == 0 ? 1 : 0);
    EXPECT_EQ(response.homophone_lower_mask, i == 0 ? 1 : 0);
  }
  server.join();
  ::close(fd);
}

TEST(ZenzUnixSocketClientTest, ProbeBeforeHomophonesAndRetryAfterDisconnect) {
  for (const bool supported : {false, true}) {
    ScopedSocketDirectory directory;
    const int fd = CreateListeningSocket(directory.socket_path());
    ASSERT_GE(fd, 0);
    ZenzUnixSocketClient client(directory.socket_path());
    // The response policy is under test, not thread scheduling latency.
    client.SetProbeTimeoutForTesting(absl::Seconds(1));
    ZenzLiveRequest request = MakeRequest(42, "prompt", 1000);
    request.verify = true;
    request.verify_target = "漢字";
    request.preload = ZenzLiveRequest::Preload::kLive;
    request.homophones = {"漢字", "幹事"};
    zenz::ZenzTokenInfo end;
    end.logprob = -0.01f;
    std::thread server([&] {
      for (int i = 0; i < 3; ++i) {
        if (i < 2) {
          pollfd ready{fd, POLLIN, 0};
          ASSERT_GT(::poll(&ready, 1, 2000), 0);
          const int peer = ::accept(fd, nullptr, nullptr);
          ASSERT_GE(peer, 0);
          ZenzWireRequestHeader header = {};
          EXPECT_TRUE(ReadAll(peer, &header, sizeof(header)));
          EXPECT_EQ(header.kind, zenz::kZenzWireKindProbeHomophones);
          EXPECT_EQ(header.prompt_size, 0);
          EXPECT_EQ(header.generation, 0);
          EXPECT_EQ(header.timeout_msec, 0);
          EXPECT_EQ(header.max_output_chars, 0);
          if (i == 1) {
            ZenzWireResponseHeader ack = {};
            ack.magic = kZenzWireMagic;
            ack.version = kZenzWireVersion;
            ack.kind = kZenzWireKindResponse;
            const std::string data =
                supported ? std::string(1, zenz::kZenzWireVersionHomophones)
                          : "bad_request_header";
            ack.status =
                supported ? kZenzWireStatusOk : zenz::kZenzWireStatusError;
            if (supported)
              ack.value_size = data.size();
            else
              ack.debug_size = data.size();
            EXPECT_TRUE(WriteAll(peer, &ack, sizeof(ack)));
            EXPECT_TRUE(WriteAll(peer, data.data(), data.size()));
          }
          ::close(peer);
        }
        const bool batch = supported && i > 0;
        const auto version = batch ? zenz::kZenzWireVersionHomophones
                                   : zenz::kZenzWireVersionVerify;
        ZenzLiveRequest expected = request;
        expected.max_output_chars = zenz::kZenzVerifyLivePreload;
        if (batch) expected.verify_target += std::string(1, '\0') + "幹事";
        EXPECT_TRUE(ServeOneRequest(
            fd, expected, batch ? std::string(1, i) : "", "verify rinna=1",
            version, version, zenz::EncodeZenzTokenInfo({end})));
      }
    });
    for (int i = 0; i < 3; ++i) {
      const auto response = client.Convert(request);
      EXPECT_TRUE(response.ok);
      EXPECT_EQ(response.tokens.size(), 1);
      EXPECT_TRUE(response.value.empty());
      // The third response's index is out of range.
      EXPECT_EQ(response.homophone_index, supported && i == 1 ? 1 : 0);
    }
    server.join();
    ::close(fd);
  }
}

TEST(ZenzUnixSocketClientTest, BranchIdBelongsToOneScorerProcess) {
  ScopedSocketDirectory directory;
  const int fd = CreateListeningSocket(directory.socket_path());
  ASSERT_GE(fd, 0);
  ZenzUnixSocketClient client(directory.socket_path());
  ZenzLiveRequest request = MakeRequest(42, "prompt", 1000);
  request.verify = true;
  request.verify_target = "飴";
  request.preload = ZenzLiveRequest::Preload::kSpace;
  const auto exchange = [&](uint32_t hint, const std::string& debug,
                            bool batch = false, bool reject = false) {
    ZenzLiveRequest expected = request;
    expected.max_output_chars = hint;
    if (batch) {
      expected.verify_target.push_back('\0');
      expected.verify_target += request.verify_alternative;
    }
    zenz::ZenzTokenInfo end;
    end.logprob = -0.01f;
    const auto version = batch            ? zenz::kZenzWireVersionBatchVerify
                         : request.rerank ? zenz::kZenzWireVersionRerank
                                          : zenz::kZenzWireVersionVerify;
    std::thread server([&] {
      EXPECT_TRUE(ServeOneRequest(
          fd, expected, request.rerank ? std::string(1, 0) : "", debug, version,
          reject ? zenz::kZenzWireVersion : version,
          request.rerank || reject ? "" : zenz::EncodeZenzTokenInfo({end})));
    });
    auto response = client.Convert(request);
    server.join();
    EXPECT_EQ(response.ok, !reject);
    return response;
  };
  for (const std::string debug :
       {"verify", "verify branch_id=1", "verify branch_id=4294967295",
        "verify branch_id=2147483648x",
        "verify branch_id=2147483648 branch_id=2147483649"}) {
    EXPECT_EQ(exchange(zenz::kZenzVerifyPreload, debug).branch.id, 0);
  }
  request.branch =
      exchange(zenz::kZenzVerifyPreload, "verify branch_id=2147483648 rinna=1")
          .branch;
  EXPECT_EQ(request.branch.id, zenz::kFirstZenzBranchId);
  EXPECT_EQ(request.branch.pid, ::getpid());
  EXPECT_FALSE(request.branch.batch_verify);
  request.verify_alternative = "雨";
  request.preload = ZenzLiveRequest::Preload::kNone;
  EXPECT_EQ(
      exchange(request.branch.id, "verify branch_id=2147483649").branch.id, 0);
  constexpr auto supported =
      "verify branch_id=2147483648 batch_verify=1 rinna=1";
  request.preload = ZenzLiveRequest::Preload::kLive;
  EXPECT_FALSE(
      exchange(zenz::kZenzVerifyLivePreload, supported).branch.batch_verify);
  request.preload = ZenzLiveRequest::Preload::kSpace;
  EXPECT_FALSE(exchange(zenz::kZenzVerifyPreload,
                        "verify branch_id=2147483648 batch_verify=10")
                   .branch.batch_verify);
  request.branch = exchange(zenz::kZenzVerifyPreload, supported).branch;
  EXPECT_TRUE(request.branch.batch_verify);
  request.preload = ZenzLiveRequest::Preload::kNone;
  exchange(request.branch.id, "verify", true);
  exchange(request.branch.id, "", true, true);
  EXPECT_FALSE(client.RefusesVerify());
  request.verify_alternative.assign(
      zenz::kZenzWireMaxVerifyTargetBytes - request.verify_target.size(), 'a');
  exchange(request.branch.id, "");
  request.verify_alternative.pop_back();
  exchange(request.branch.id, "", true);
  request.verify_alternative = std::string("a\0b", 3);
  exchange(request.branch.id, "");
  request.verify_alternative = "雨";
  request.rerank = true;
  exchange(request.branch.id, "");
  // Same PID but a different process incarnation.
  request.branch.pid_version ^= 1;
  exchange(request.max_output_chars, "");
  request.rerank = false;
  request.max_output_chars = zenz::kFirstZenzBranchId;
  exchange(0, "");
  ::close(fd);
}
#endif  // __APPLE__

TEST(ZenzUnixSocketClientTest, OptionalReviewDoesNotDisableRegularChecks) {
  ScopedSocketDirectory directory;
  const int fd = CreateListeningSocket(directory.socket_path());
  ASSERT_GE(fd, 0);
  ZenzUnixSocketClient client(directory.socket_path());
  ZenzLiveRequest request = MakeRequest(42, "prompt", 1000);
  request.verify = true;
  request.rerank = true;
  request.stable_prefix = true;  // Never put the v3 hint on a v4 request.
  request.verify_target = std::string("C雨") + '\0' + "飴";
  for (const auto version :
       {zenz::kZenzWireVersionVerify, zenz::kZenzWireVersionRerank}) {
    std::thread server([&] {
      EXPECT_TRUE(ServeOneRequest(fd, request, std::string(1, 1), "",
                                  zenz::kZenzWireVersionRerank, version));
    });
    auto response = client.Convert(request);
    server.join();
    EXPECT_EQ(response.ok, version == zenz::kZenzWireVersionRerank);
    EXPECT_FALSE(client.RefusesVerify());
  }
  ::close(fd);
}

TEST(ZenzUnixSocketClientTest, StopsAskingForChecksAnOlderScorerRefuses) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());
  const int server_fd =
      CreateListeningSocket(socket_directory.socket_path());
  ASSERT_GE(server_fd, 0);
  ZenzUnixSocketClient client(socket_directory.socket_path());

  ZenzLiveRequest request = MakeRequest(42, "prompt", 1000);
  request.verify = true;
  request.verify_target = "飴";
  std::atomic<bool> server_ok = false;
  // A scorer that knows only versions 1 and 2 refuses with a version 2 error.
  std::thread refusing([&] {
    server_ok.store(ServeOneRequest(
        server_fd, request, "", "bad_request_header",
        ::mozc::zenz::kZenzWireVersionVerify,
        ::mozc::zenz::kZenzWireVersionTokenInfo));
  });
  ZenzLiveResponse response = client.Convert(request);
  refusing.join();
  ::close(server_fd);
  EXPECT_TRUE(server_ok.load());
  EXPECT_FALSE(response.ok);
  EXPECT_EQ(response.debug, "socket_verify_unsupported");

  // Not asked again: nothing listens any more, and the answer is the same.
  request.generation = 43;
  response = client.Convert(request);
  EXPECT_FALSE(response.ok);
  EXPECT_EQ(response.debug, "socket_verify_unsupported");
}

TEST(ZenzUnixSocketClientTest, AsksForChecksAgainWhenTheScorerIsReplaced) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());
  int server_fd = CreateListeningSocket(socket_directory.socket_path());
  ASSERT_GE(server_fd, 0);
  ZenzUnixSocketClient client(socket_directory.socket_path());
  EXPECT_FALSE(client.RefusesVerify());

  ZenzLiveRequest request = MakeRequest(44, "prompt", 1000);
  request.verify = true;
  request.verify_target = "飴";
  std::atomic<bool> server_ok = false;
  std::thread refusing([&] {
    server_ok.store(ServeOneRequest(
        server_fd, request, "", "bad_request_header",
        ::mozc::zenz::kZenzWireVersionVerify,
        ::mozc::zenz::kZenzWireVersionTokenInfo));
  });
  ZenzLiveResponse response = client.Convert(request);
  refusing.join();
  EXPECT_TRUE(server_ok.load());
  EXPECT_EQ(response.debug, "socket_verify_unsupported");
  // The same scorer, still serving: refused without asking.
  EXPECT_TRUE(client.RefusesVerify());
  EXPECT_TRUE(client.RefusesVerify());

  // Another scorer binds a new socket in its place: asked again.
  ::close(server_fd);
  ASSERT_EQ(::unlink(socket_directory.socket_path().c_str()), 0);
  server_fd = CreateListeningSocket(socket_directory.socket_path());
  ASSERT_GE(server_fd, 0);
  EXPECT_FALSE(client.RefusesVerify());
  ::mozc::zenz::ZenzTokenInfo own;
  own.bytes = "飴";
  own.logprob = -0.1f;
  own.top = {{"飴", -0.1f}};
  ::mozc::zenz::ZenzTokenInfo end;
  end.logprob = -0.01f;
  end.top = {{"", -0.01f}};
  const std::string token_info =
      ::mozc::zenz::EncodeZenzTokenInfo({own, end});
  request.generation = 45;
  server_ok.store(false);
  std::thread answering([&] {
    server_ok.store(ServeOneRequest(
        server_fd, request, "", "verify", ::mozc::zenz::kZenzWireVersionVerify,
        ::mozc::zenz::kZenzWireVersionVerify, token_info));
  });
  response = client.Convert(request);
  answering.join();
  ::close(server_fd);
  EXPECT_TRUE(server_ok.load());
  EXPECT_TRUE(response.ok);
  EXPECT_FALSE(client.RefusesVerify());
}

TEST(ZenzUnixSocketClientTest, LaunchesScorerAndUsesFreshRequestDeadline) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());

  // The fake scorer deliberately takes longer to create its socket than the
  // inference timeout. Cold-start readiness must therefore use its own budget.
  const ZenzLiveRequest request =
      MakeRequest(41, "cold start prompt", 200);
  const std::string expected_value = "cold start result";
  const std::string expected_debug = "cold_start_ok";
  std::atomic<bool> server_ok = false;
  std::atomic<int> launch_count = 0;
  std::thread server;

  ZenzUnixSocketClient client(
      socket_directory.socket_path(),
      [&] {
        if (launch_count.fetch_add(1) != 0) {
          return true;
        }

        server = std::thread([&] {
          absl::SleepFor(absl::Milliseconds(300));
          const int server_fd =
              CreateListeningSocket(socket_directory.socket_path());
          if (server_fd < 0) {
            return;
          }
          server_ok.store(ServeOneRequest(server_fd, request, expected_value,
                                          expected_debug));
          ::close(server_fd);
        });
        return true;
      },
      absl::Seconds(1));

  const ZenzLiveResponse response = client.Convert(request);
  if (server.joinable()) {
    server.join();
  }

  EXPECT_EQ(launch_count.load(), 1);
  EXPECT_TRUE(server_ok.load());
  EXPECT_TRUE(response.ok);
  EXPECT_FALSE(response.timeout);
  EXPECT_EQ(response.value, expected_value);
  EXPECT_EQ(response.debug, expected_debug);
}

// A launch callback may block waiting for a persistent process-owner
// thread. Superseding the IME request must abort that wait independently of
// the sticky Stop() lifecycle signal. No child/model is started by this test.
TEST(ZenzUnixSocketClientTest, CancelInterruptsLauncherWait) {
  ScopedSocketDirectory directory;
  ASSERT_FALSE(directory.directory().empty());
  std::atomic<bool> launch_entered{false};
  std::atomic<bool> launch_finished{false};
  auto launcher = ZenzUnixSocketClient::CancellableScorerLauncher(
      [&](const ZenzUnixSocketClient::CancelCheck& is_cancelled) {
        launch_entered.store(true);
        // A simulated owner-thread launch wait; bounded so a failed test
        // cannot permanently strand the worker on destruction.
        for (int i = 0; i < 1500 && !is_cancelled(); ++i) {
          absl::SleepFor(absl::Milliseconds(1));
        }
        launch_finished.store(true);
        return false;
      });
  ZenzLiveCorrector corrector(std::make_unique<ZenzUnixSocketClient>(
      directory.socket_path(), std::move(launcher), absl::Seconds(15)));
  corrector.Submit(MakeRequest(151, "synthetic launch wait", 5000));
  for (int i = 0; i < 1000 && !launch_entered.load(); ++i) {
    absl::SleepFor(absl::Milliseconds(1));
  }
  ASSERT_TRUE(launch_entered.load());
  const auto cancelled_at = absl::Now();
  corrector.CancelPending();
  for (int i = 0; i < 300 && !launch_finished.load(); ++i) {
    absl::SleepFor(absl::Milliseconds(1));
  }
  const bool cancelled_promptly = launch_finished.load();
  const auto elapsed = absl::Now() - cancelled_at;
  corrector.Stop();
  EXPECT_TRUE(cancelled_promptly);
  EXPECT_LT(elapsed, absl::Seconds(1));
  EXPECT_FALSE(corrector.TakeResult(151).has_value());
}

TEST(ZenzUnixSocketClientTest, StopInterruptsColdStartWait) {
  ScopedSocketDirectory directory;
  ASSERT_FALSE(directory.directory().empty());
  std::atomic<bool> launched{false};
  auto client =
      std::make_unique<ZenzUnixSocketClient>(directory.socket_path(), [&] {
        launched = true;
        return true;
      });
  ZenzLiveCorrector corrector(std::move(client));
  corrector.Submit(MakeRequest(101, "prompt", 5000));
  for (int i = 0; i < 2000 && !launched.load(); ++i) {
    absl::SleepFor(absl::Milliseconds(1));
  }
  const auto started = absl::Now();
  corrector.Stop();
  EXPECT_TRUE(launched.load());
  EXPECT_LT(absl::Now() - started, absl::Seconds(2));

  EXPECT_FALSE(corrector.TakeResult(101).has_value());
}

TEST(ZenzUnixSocketClientTest, StopInterruptsMissingResponse) {
  ScopedSocketDirectory directory;
  ASSERT_FALSE(directory.directory().empty());
  const int server = CreateListeningSocket(directory.socket_path());
  ASSERT_GE(server, 0);
  std::atomic<bool> connected{false};
  std::atomic<bool> done{false};
  std::thread peer([&] {
    pollfd descriptor = {};
    descriptor.fd = server;
    descriptor.events = POLLIN;
    if (::poll(&descriptor, 1, 2000) > 0) {
      const int fd = ::accept(server, nullptr, nullptr);
      if (fd >= 0) {
        connected = true;
        for (int i = 0; i < 5000 && !done.load(); ++i) {
          absl::SleepFor(absl::Milliseconds(1));
        }
        ::close(fd);
      }
    }
  });
  ZenzLiveCorrector corrector(
      std::make_unique<ZenzUnixSocketClient>(directory.socket_path()));
  corrector.Submit(MakeRequest(102, "prompt", 5000));
  for (int i = 0; i < 2000 && !connected.load(); ++i) {
    absl::SleepFor(absl::Milliseconds(1));
  }
  const auto started = absl::Now();
  corrector.Stop();
  const auto elapsed = absl::Now() - started;
  done = true;
  peer.join();
  ::close(server);
  EXPECT_TRUE(connected.load());
  EXPECT_LT(elapsed, absl::Seconds(2));
}

TEST(ZenzUnixSocketClientTest, ReportsDefinitiveScorerLaunchFailure) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());

  std::atomic<int> launch_count = 0;
  ZenzUnixSocketClient client(
      socket_directory.socket_path(),
      [&] {
        ++launch_count;
        return false;
      },
      absl::Seconds(1));

  const ZenzLiveResponse response =
      client.Convert(MakeRequest(42, "launch failure prompt", 1000));

  EXPECT_EQ(launch_count.load(), 1);
  EXPECT_FALSE(response.ok);
  EXPECT_FALSE(response.timeout);
  EXPECT_EQ(response.debug, "scorer_launch_failed");
}

TEST(ZenzUnixSocketClientTest, TimesOutWhenScorerNeverCreatesSocket) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());

  std::atomic<int> launch_count = 0;
  ZenzUnixSocketClient client(
      socket_directory.socket_path(),
      [&] {
        ++launch_count;
        return true;
      },
      absl::Milliseconds(80));

  const ZenzLiveResponse response =
      client.Convert(MakeRequest(43, "timeout prompt", 1000));

  EXPECT_EQ(launch_count.load(), 1);
  EXPECT_FALSE(response.ok);
  EXPECT_TRUE(response.timeout);
  EXPECT_EQ(response.debug, "socket_startup_timeout");
}

// A socket file nobody listens on: connecting to it is refused, as when a
// scorer crashed or, with the lock held, when its queue is full.
bool CreateRefusingSocket(const std::string& socket_path) {
  const int server_fd = CreateListeningSocket(socket_path);
  if (server_fd < 0) {
    return false;
  }
  ::close(server_fd);
  return true;
}

// The scorer's lock next to the socket, held (LOCK_EX) or only present.
class ScopedScorerLock {
 public:
  ScopedScorerLock(const std::string& directory, bool hold)
      : path_(directory + "/scorer.lock"),
        fd_(::open(path_.c_str(), O_CREAT | O_RDWR, 0600)) {
    ok_ = fd_ >= 0 && (!hold || ::flock(fd_, LOCK_EX | LOCK_NB) == 0);
  }
  ~ScopedScorerLock() {
    if (fd_ >= 0) {
      ::close(fd_);
    }
    ::unlink(path_.c_str());
  }
  ScopedScorerLock(const ScopedScorerLock&) = delete;
  ScopedScorerLock& operator=(const ScopedScorerLock&) = delete;

  bool ok() const { return ok_; }

 private:
  const std::string path_;
  const int fd_;
  bool ok_ = false;
};

TEST(ZenzUnixSocketClientTest, RefusedByRunningScorerFailsWithoutLaunching) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());
  ASSERT_TRUE(CreateRefusingSocket(socket_directory.socket_path()));
  const ScopedScorerLock lock(socket_directory.directory(), /*hold=*/true);
  ASSERT_TRUE(lock.ok());

  std::atomic<int> launch_count = 0;
  ZenzUnixSocketClient client(
      socket_directory.socket_path(),
      [&] {
        ++launch_count;
        return true;
      },
      absl::Seconds(1));

  const absl::Time started = absl::Now();
  const ZenzLiveResponse response =
      client.Convert(MakeRequest(44, "busy prompt", 1000));

  // A held lock means a scorer is running with a full queue: no other
  // scorer is launched and no time is spent waiting for one.
  EXPECT_EQ(launch_count.load(), 0);
  EXPECT_LT(absl::Now() - started, absl::Milliseconds(500));
  EXPECT_FALSE(response.ok);
  EXPECT_FALSE(response.timeout);
  EXPECT_EQ(response.debug, "socket_scorer_busy");
}

TEST(ZenzUnixSocketClientTest, LaunchesScorerForSocketLeftByCrash) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());
  ASSERT_TRUE(CreateRefusingSocket(socket_directory.socket_path()));
  // The lock file stays after a crash, but nobody holds it.
  const ScopedScorerLock lock(socket_directory.directory(), /*hold=*/false);
  ASSERT_TRUE(lock.ok());

  std::atomic<int> launch_count = 0;
  ZenzUnixSocketClient client(
      socket_directory.socket_path(),
      [&] {
        ++launch_count;
        return false;
      },
      absl::Seconds(1));

  const ZenzLiveResponse response =
      client.Convert(MakeRequest(45, "stale socket prompt", 1000));

  EXPECT_EQ(launch_count.load(), 1);
  EXPECT_EQ(response.debug, "scorer_launch_failed");
}

TEST(ZenzUnixSocketClientTest, LaunchesScorerForSocketWithoutLockFile) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());
  ASSERT_TRUE(CreateRefusingSocket(socket_directory.socket_path()));

  std::atomic<int> launch_count = 0;
  ZenzUnixSocketClient client(
      socket_directory.socket_path(),
      [&] {
        ++launch_count;
        return false;
      },
      absl::Seconds(1));

  const ZenzLiveResponse response =
      client.Convert(MakeRequest(46, "no lock prompt", 1000));

  EXPECT_EQ(launch_count.load(), 1);
  EXPECT_EQ(response.debug, "scorer_launch_failed");
}

#if defined(__APPLE__)

bool AcceptAndReceiveNothing(int server_fd) {
  pollfd descriptor = {};
  descriptor.fd = server_fd;
  descriptor.events = POLLIN;
  if (::poll(&descriptor, 1, 2000) <= 0) {
    return false;
  }
  const int client_fd = ::accept(server_fd, nullptr, nullptr);
  if (client_fd < 0) {
    return false;
  }
  descriptor.fd = client_fd;
  bool received_nothing = false;
  if (::poll(&descriptor, 1, 2000) > 0) {
    char byte = 0;
    received_nothing = ::recv(client_fd, &byte, 1, 0) == 0;
  }
  ::close(client_fd);
  return received_nothing;
}

std::string GetOwnExecutablePath() {
  char path[PROC_PIDPATHINFO_MAXSIZE] = {};
  if (::proc_pidpath(::getpid(), path, sizeof(path)) <= 0) {
    return "";
  }
  return path;
}

TEST(ZenzUnixSocketClientTest, SendsNothingToUnexpectedPeerExecutable) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());
  const int server_fd = CreateListeningSocket(socket_directory.socket_path());
  ASSERT_GE(server_fd, 0);

  std::atomic<bool> received_nothing = false;
  std::thread server(
      [&] { received_nothing.store(AcceptAndReceiveNothing(server_fd)); });

  ZenzUnixSocketClient client(socket_directory.socket_path(),
                              ZenzUnixSocketClient::ScorerLauncher(),
                              absl::Seconds(1), "/usr/bin/true");
  const ZenzLiveResponse response =
      client.Convert(MakeRequest(61, "secret typed text", 1000));
  server.join();
  ::close(server_fd);

  EXPECT_TRUE(received_nothing.load());
  EXPECT_FALSE(response.ok);
  EXPECT_EQ(response.debug, "socket_peer_untrusted");
}

TEST(ZenzUnixSocketClientTest, ExchangesWithExpectedPeerExecutable) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());
  const std::string own_executable = GetOwnExecutablePath();
  ASSERT_FALSE(own_executable.empty());
  const int server_fd = CreateListeningSocket(socket_directory.socket_path());
  ASSERT_GE(server_fd, 0);

  const ZenzLiveRequest request = MakeRequest(62, "trusted prompt", 1000);
  std::atomic<bool> server_ok = false;
  std::thread server([&] {
    server_ok.store(
        ServeOneRequest(server_fd, request, "trusted result", "trusted_ok"));
  });

  ZenzUnixSocketClient client(socket_directory.socket_path(),
                              ZenzUnixSocketClient::ScorerLauncher(),
                              absl::Seconds(1), own_executable);
  const ZenzLiveResponse response = client.Convert(request);
  server.join();
  ::close(server_fd);

  EXPECT_TRUE(server_ok.load());
  EXPECT_TRUE(response.ok);
  EXPECT_EQ(response.value, "trusted result");
}

TEST(ZenzUnixSocketClientTest, SendsNothingThroughDirectoryOpenToOthers) {
  ScopedSocketDirectory socket_directory;
  ASSERT_FALSE(socket_directory.directory().empty());
  const int server_fd = CreateListeningSocket(socket_directory.socket_path());
  ASSERT_GE(server_fd, 0);
  ASSERT_EQ(::chmod(socket_directory.directory().c_str(), 0755), 0);

  std::atomic<bool> received_nothing = false;
  std::thread server(
      [&] { received_nothing.store(AcceptAndReceiveNothing(server_fd)); });

  ZenzUnixSocketClient client(socket_directory.socket_path());
  const ZenzLiveResponse response =
      client.Convert(MakeRequest(63, "secret typed text", 1000));
  server.join();
  ::close(server_fd);

  EXPECT_TRUE(received_nothing.load());
  EXPECT_FALSE(response.ok);
  EXPECT_EQ(response.debug, "socket_peer_untrusted");
}

#endif  // __APPLE__

TEST(ZenzUnixSocketClientTest, RejectsInvalidSocketPath) {
  ZenzUnixSocketClient client("");
  EXPECT_FALSE(client.IsAvailable());

  ZenzLiveRequest request;
  request.generation = 9;
  const ZenzLiveResponse response = client.Convert(request);
  EXPECT_FALSE(response.ok);
  EXPECT_FALSE(response.timeout);
  EXPECT_EQ(response.debug, "invalid_socket_path");
}

}  // namespace
}  // namespace session
}  // namespace mozc
