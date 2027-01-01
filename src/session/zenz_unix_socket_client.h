#ifndef MOZC_SESSION_ZENZ_UNIX_SOCKET_CLIENT_H_
#define MOZC_SESSION_ZENZ_UNIX_SOCKET_CLIENT_H_

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>

#include "absl/time/time.h"
#include "session/zenz_live_corrector.h"

namespace mozc {
namespace session {

// Zenz transport over a local Unix-domain stream socket.
//
// The endpoint path is injected so the transport can be tested independently
// from scorer discovery and process launch. Production selection remains in
// zenz_client_factory.cc. When a scorer launcher is supplied, the client calls
// it only after an absent or stale socket indicates a cold start.
class ZenzUnixSocketClient final : public ZenzClient {
 public:
  // Returns true when the caller should wait for the scorer socket. This covers
  // both a newly spawned process and a launch already in progress. Returns
  // false only when launch definitively failed.
  using ScorerLauncher = std::function<bool()>;
  using CancelCheck = std::function<bool()>;
  // A launcher may wait for another thread that owns the scorer process.
  // Allow the waiting worker to abandon a superseded launch request without
  // interrupting the shared manager's process ownership or reaping.
  using CancellableScorerLauncher =
      std::function<bool(const CancelCheck&)>;

  explicit ZenzUnixSocketClient(std::string socket_path);
  ZenzUnixSocketClient(std::string socket_path,
                       ScorerLauncher scorer_launcher);
  ZenzUnixSocketClient(std::string socket_path,
                       ScorerLauncher scorer_launcher,
                       absl::Duration startup_timeout);
  // On macOS, a non-empty |expected_peer_executable| must match the
  // kernel-reported image of the process serving the socket.
  ZenzUnixSocketClient(std::string socket_path,
                       ScorerLauncher scorer_launcher,
                       absl::Duration startup_timeout,
                       std::string expected_peer_executable);
  ZenzUnixSocketClient(std::string socket_path,
                       CancellableScorerLauncher scorer_launcher,
                       absl::Duration startup_timeout);
  ~ZenzUnixSocketClient() override = default;

  void SetProbeTimeoutForTesting(absl::Duration timeout) {
    probe_timeout_ = timeout;
  }
  bool IsAvailable() const override;
  bool SupportsRerankPreparation() const override { return true; }
  ZenzLiveResponse Convert(const ZenzLiveRequest& request) override;
  // A refusal holds while the socket file is the one the refusing scorer
  // served: every scorer binds a new one (posix_server.cc), so a new file,
  // or none, means the scorer was replaced.
  bool RefusesVerify() override;

  // The socket file's identity; `exists` is false when there is none.
  struct SocketIdentity {
    bool exists = false;
    uint64_t device = 0;
    uint64_t inode = 0;
    int64_t change_time_nsec = 0;
    bool operator==(const SocketIdentity&) const = default;
  };

 private:
  const std::string socket_path_;
  const ScorerLauncher scorer_launcher_;
  const CancellableScorerLauncher cancellable_scorer_launcher_;
  const absl::Duration startup_timeout_;
  const std::string expected_peer_executable_;
  // Set once the scorer has refused kZenzWireVersionVerify in an older
  // version: it does not know the request.  Cleared when the scorer is
  // replaced (RefusesVerify()).
  std::atomic<bool> verify_unsupported_{false};
  std::mutex verify_unsupported_mutex_;
  // The socket file of the scorer that refused.
  SocketIdentity refusing_socket_;
  // Worker only. A replacement process needs its own preparation.
  SocketIdentity prepared_socket_;
  // Worker only. A probe never authorizes a different process.
  absl::Duration probe_timeout_ = absl::Milliseconds(5);
  ZenzBranch probed_peer_;
  bool supports_homophones_ = false;
};

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_UNIX_SOCKET_CLIENT_H_
