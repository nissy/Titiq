#include "session/zenz_client_factory.h"
#include "session/zenz_unix_socket_client.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <memory>
#include <poll.h>
#include <sys/socket.h>
#include <string>
#include <thread>
#include <utility>

#include <unistd.h>

#include "testing/gunit.h"
#include "zenz/zenz_unix_socket_path.h"
#include "zenz/zenz_wire_protocol.h"
#include "zenz_scorer/posix_server.h"

namespace mozc {
namespace session {
namespace {

// Uses a private synthetic endpoint, not the installed Mozcot scorer socket.
// The socket path has to fit in sockaddr_un::sun_path (104 bytes on macOS),
// and Bazel's TEST_TMPDIR is longer than that, so the endpoint directory is
// created directly under /tmp and removed by the destructor.
class ScopedTestEndpoint final {
 public:
  ScopedTestEndpoint() {
    char path[] = "/tmp/mozcot_zenz_bridge_test_XXXXXX";
    char* directory = ::mkdtemp(path);
    if (directory != nullptr) {
      directory_ = directory;
      socket_path_ = directory_ + "/scorer.sock";
    }
  }

  ~ScopedTestEndpoint() {
    if (!socket_path_.empty()) {
      ::unlink(socket_path_.c_str());
    }
    if (!directory_.empty()) {
      ::unlink((directory_ + "/scorer.lock").c_str());
      ::rmdir(directory_.c_str());
    }
  }

  const std::string& directory() const { return directory_; }
  const std::string& socket_path() const { return socket_path_; }

 private:
  std::string directory_;
  std::string socket_path_;
};

// The process environment is changed only within this test binary.  No real
// login session or installed IME is modified.  Tests using this fixture run
// serially, as regular GoogleTest cases do by default.

ZenzLiveRequest SyntheticRequest(uint32_t generation,
                                 const std::string& prompt) {
  ZenzLiveRequest request;
  request.generation = generation;
  request.key = "synthetic-reading";
  request.prompt = prompt;
  request.timeout_msec = 1000;
  request.max_output_chars = 64;
  return request;
}

TEST(ZenzPosixServerClientIntegrationTest, ExchangesTwoIndependentRequests) {
  ScopedTestEndpoint endpoint;
  ASSERT_FALSE(endpoint.directory().empty());

  std::atomic<int> backend_calls{0};
  zenz_scorer::PosixZenzScorerServer server(
      endpoint.socket_path(),
      [&](const zenz_scorer::PosixZenzRequest& request) {
        ++backend_calls;
        zenz_scorer::PosixZenzResponse response;
        response.status = zenz::kZenzWireStatusOk;
        response.value = "mock:" + request.prompt;
        response.debug = "synthetic_backend";
        return response;
      });
  std::string error;
  ASSERT_TRUE(server.Start(&error)) << error;

  bool serve_ok = true;
  std::string serve_error;
  std::thread server_thread([&] {
    for (int i = 0; i < 2; ++i) {
      if (!server.ServeOne(2000, &serve_error)) {
        serve_ok = false;
        break;
      }
    }
  });

  ZenzUnixSocketClient client(endpoint.socket_path());
  const ZenzLiveResponse first =
      client.Convert(SyntheticRequest(41, "first synthetic prompt"));
  const ZenzLiveResponse second =
      client.Convert(SyntheticRequest(42, "second synthetic prompt"));
  server_thread.join();

  EXPECT_TRUE(serve_ok) << serve_error;
  EXPECT_EQ(backend_calls.load(), 2);
  EXPECT_TRUE(first.ok) << first.debug;
  EXPECT_FALSE(first.timeout);
  EXPECT_EQ(first.generation, 41);
  EXPECT_EQ(first.key, "synthetic-reading");
  EXPECT_EQ(first.value, "mock:first synthetic prompt");
  EXPECT_EQ(first.debug, "synthetic_backend");
  EXPECT_TRUE(second.ok) << second.debug;
  EXPECT_FALSE(second.timeout);
  EXPECT_EQ(second.generation, 42);
  EXPECT_EQ(second.key, "synthetic-reading");
  EXPECT_EQ(second.value, "mock:second synthetic prompt");
  EXPECT_EQ(second.debug, "synthetic_backend");
}

// Cancelling the active IME request must close its Unix connection, allowing
// the serial POSIX scorer to handle the latest input. Uses a synthetic backend
// that waits for peer closure, NOT the llama model or an installed service.
TEST(ZenzPosixServerClientIntegrationTest,
     SupersedingRequestUnblocksSerialScorerWithoutRealModel) {
  ScopedTestEndpoint endpoint;
  ASSERT_FALSE(endpoint.directory().empty());

  std::mutex mu;
  std::condition_variable cv;
  bool first_entered = false;
  bool first_peer_closed = false;
  std::atomic<int> backend_calls{0};
  zenz_scorer::PosixZenzScorerServer server(
      endpoint.socket_path(), [&](const zenz_scorer::PosixZenzRequest& request) {
        ++backend_calls;
        zenz_scorer::PosixZenzResponse response;
        if (request.generation == 401) {
          {
            std::lock_guard<std::mutex> lock(mu);
            first_entered = true;
          }
          cv.notify_all();
          pollfd descriptor = {};
          descriptor.fd = request.peer_fd;
          descriptor.events = POLLIN | POLLHUP;
          const int poll_result = ::poll(&descriptor, 1, 20000);
          bool closed = poll_result > 0 &&
                        (descriptor.revents & (POLLERR | POLLHUP)) != 0;
          if (!closed && poll_result > 0 &&
              (descriptor.revents & POLLIN) != 0) {
            char byte = 0;
            closed = ::recv(request.peer_fd, &byte, 1,
                            MSG_PEEK) == 0;
          }
          {
            std::lock_guard<std::mutex> lock(mu);
            first_peer_closed = closed;
          }
          response.status = zenz::kZenzWireStatusError;
          response.debug = "test_cancelled_or_timed_out";
          return response;
        }
        response.status = zenz::kZenzWireStatusOk;
        response.value = "newer-request";
        return response;
      });
  std::string error;
  ASSERT_TRUE(server.Start(&error)) << error;

  bool serve_ok = true;
  std::thread server_thread([&] {
    for (int i = 0; i < 2; ++i) {
      std::string local_error;
      if (!server.ServeOne(5000, &local_error)) {
        serve_ok = false;
        break;
      }
    }
  });

  auto client = std::make_unique<ZenzUnixSocketClient>(endpoint.socket_path());
  ZenzLiveCorrector corrector(std::move(client));
  ZenzLiveRequest first_request =
      SyntheticRequest(401, "first synthetic prompt");
  first_request.timeout_msec = 20000;
  corrector.Submit(std::move(first_request));
  bool backend_started = false;
  {
    std::unique_lock<std::mutex> lock(mu);
    backend_started = cv.wait_for(lock, std::chrono::seconds(5), [&] {
      return first_entered;
    });
  }
  if (backend_started) {
    corrector.Submit(SyntheticRequest(402, "second synthetic prompt"));
  }
  std::optional<ZenzLiveResponse> second;
  const auto deadline = std::chrono::steady_clock::now() +
                        std::chrono::seconds(5);
  while (backend_started && std::chrono::steady_clock::now() < deadline) {
    second = corrector.TakeResult(402);
    if (second.has_value()) {
      break;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
  }
  corrector.Stop();
  server_thread.join();

  EXPECT_TRUE(backend_started);
  EXPECT_TRUE(serve_ok);
  EXPECT_EQ(backend_calls.load(), 2);
  {
    std::lock_guard<std::mutex> lock(mu);
    EXPECT_TRUE(first_peer_closed);
  }
  ASSERT_TRUE(second.has_value());
  EXPECT_TRUE(second->ok) << second->debug;
  EXPECT_EQ(second->generation, 402);
  EXPECT_EQ(second->value, "newer-request");
}

TEST(ZenzPosixServerClientIntegrationTest, NoBackendReturnsProtocolError) {
  ScopedTestEndpoint endpoint;
  ASSERT_FALSE(endpoint.directory().empty());
  zenz_scorer::PosixZenzScorerServer server(endpoint.socket_path(), {});
  std::string error;
  ASSERT_TRUE(server.Start(&error)) << error;

  bool serve_ok = false;
  std::string serve_error;
  std::thread server_thread([&] {
    serve_ok = server.ServeOne(2000, &serve_error);
  });
  ZenzUnixSocketClient client(endpoint.socket_path());
  const ZenzLiveResponse response =
      client.Convert(SyntheticRequest(91, "backend absent"));
  server_thread.join();

  EXPECT_TRUE(serve_ok) << serve_error;
  EXPECT_FALSE(response.ok);
  EXPECT_FALSE(response.timeout);
  EXPECT_EQ(response.generation, 91);
  EXPECT_EQ(response.key, "synthetic-reading");
  EXPECT_EQ(response.debug, "backend_unavailable");
}

}  // namespace
}  // namespace session
}  // namespace mozc
