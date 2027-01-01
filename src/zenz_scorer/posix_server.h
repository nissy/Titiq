#ifndef MOZC_ZENZ_SCORER_POSIX_SERVER_H_
#define MOZC_ZENZ_SCORER_POSIX_SERVER_H_

#include <sys/types.h>

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace mozc {
namespace zenz_scorer {

struct PosixZenzRequest {
  uint32_t generation = 0;
  uint32_t timeout_msec = 0;
  uint32_t max_output_chars = 0;
  std::string prompt;
  // Server-owned connected peer; valid only during synchronous backend call.
  // Not part of the ZNZ1 wire protocol.  -1 disables cancellation.
  int peer_fd = -1;
  // Asked in kZenzWireVersionTokenInfo: also report the generated tokens.
  bool want_token_info = false;
  // Asked in kZenzWireVersionVerify: check |verify_target| instead of
  // generating. want_token_info is also set.
  bool verify = false;
  std::string verify_target;
  // Optional comparison of already checked, same-reading alternatives.
  bool rerank = false;
  // Original client budget for choosing rerank parallelism only. Zero means
  // unspecified. The server always uses timeout_msec for transport deadlines.
  uint32_t rerank_budget_msec = 0;
  // First ordinary sentence check with optional reranking enabled.
  bool stable_prefix = false;
  bool prepare_rerank = false;
  bool initial_space_batch = false;
  uint32_t branch_id = 0;
  std::string verify_alternative;
  // Optional initial comparison. Index zero must be verify_target.
  std::vector<std::string> homophones;
};

struct PosixZenzResponse {
  uint32_t status = 1;
  uint32_t latency_msec = 0;
  std::string value;
  std::string debug;
  // EncodeZenzTokenInfo()'s output, or empty. Sent only to a request that
  // asked for it.
  std::string token_info;
};

using PosixZenzBackend =
    std::function<PosixZenzResponse(const PosixZenzRequest&)>;

class PosixZenzScorerServer final {
 public:
  PosixZenzScorerServer(std::string socket_path, PosixZenzBackend backend);
  ~PosixZenzScorerServer();

  PosixZenzScorerServer(const PosixZenzScorerServer&) = delete;
  PosixZenzScorerServer& operator=(const PosixZenzScorerServer&) = delete;

  // Takes the lock only one scorer holds ("lock_busy" when another has it).
  // Start() takes it when it is not held yet; take it first to do nothing
  // costly, such as loading the model, in a scorer that would not serve.
  bool Lock(std::string* error);

  // On failure, releases only a lock acquired by this call. A prior Lock()
  // keeps other scorers out until this server is destroyed.
  bool Start(std::string* error);

  // Waits for at most |timeout_msec| and serves one client when available.
  // A timeout is a successful no-op.  False indicates a fatal listener error:
  // the listening socket itself is broken.  A failure that passes, such as a
  // connection that went away or running out of descriptors, returns true
  // with |error| set; IsTransientListenerError() tells it from a problem of
  // one client's request.
  bool ServeOne(int timeout_msec, std::string* error);

  // True for an |error| from ServeOne() that the listener got over, worth
  // logging; false for a problem of one client's request or no error.
  static bool IsTransientListenerError(const std::string& error);

 private:
  bool HandleClient(int client_fd, std::string* error);
  bool StartListener(std::string* error);
  void ResetListener();
  void ReleaseLock();

  std::string socket_path_;
  std::string directory_path_;
  std::string lock_path_;
  PosixZenzBackend backend_;
  int lock_fd_ = -1;
  int listen_fd_ = -1;
  // Captured after bind; do not unlink a socket that replaced ours.
  dev_t socket_device_ = 0;
  ino_t socket_inode_ = 0;
  bool owns_socket_path_ = false;
};

}  // namespace zenz_scorer
}  // namespace mozc

#endif  // MOZC_ZENZ_SCORER_POSIX_SERVER_H_
