#ifndef MOZC_SESSION_ZENZ_LIVE_CORRECTOR_H_
#define MOZC_SESSION_ZENZ_LIVE_CORRECTOR_H_

#include <atomic>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "absl/time/time.h"
#include "zenz/zenz_token_info.h"

namespace mozc {
namespace session {

// Assigned by one scorer process for a single pending check. Never carry
// the number over to another process, including one with a recycled PID.
struct ZenzBranch {
  uint32_t id = 0;
  int32_t pid = 0;
  int32_t pid_version = 0;
  bool batch_verify = false;
};

struct ZenzLiveRequest {
  uint32_t generation = 0;

  // Original Mozc reading, usually hiragana.
  std::string key;

  // zenz prompt (see ZenzPromptBuilder), or the text to continue.
  std::string prompt;

  // Runtime options.
  std::string pipe_name;
  uint32_t timeout_msec = 180;
  uint32_t max_output_chars = 128;

  // Checks |verify_target| against Zenz instead of asking Zenz to write:
  // ZenzLiveResponse::tokens then has an entry for every token of the
  // sentence (its own token and Zenz's candidates there) and one for what
  // follows it. Only a scorer with the model in its own process
  // (kZenzWireVersionVerify) answers; ZenzLiveResponse::value stays empty.
  bool verify = false;
  std::string verify_target;
  // Optional comparison of already checked, same-reading alternatives.
  bool rerank = false;
  // Isolate the first check of a short candidate without context.
  bool stable_prefix = false;
  // Fire-and-forget. Never publish a response for a preparation request.
  bool prepare_rerank = false;
  // Let the text-free preparation also discover initial batch support.
  bool probe_homophones = false;
  enum class Preload { kNone, kSpace, kLive };
  Preload preload = Preload::kNone;
  ZenzBranch branch;
  // Optional second sentence for the next check, with the same privacy
  // requirements as verify_target. Only the main check gets a response.
  std::string verify_alternative;
  // Optional initial comparison. Index zero must be verify_target.
  std::vector<std::string> homophones;
};

struct ZenzLiveResponse {
  uint32_t generation = 0;
  std::string key;
  std::string value;
  std::string debug;

  bool ok = false;
  bool timeout = false;
  uint8_t homophone_index = 0;
  uint8_t homophone_lower_mask = 0;

  absl::Duration latency = absl::ZeroDuration();

  // For a verify request, the checked tokens (see ZenzLiveRequest::verify).
  std::vector<zenz::ZenzTokenInfo> tokens;
  ZenzBranch branch;
};

class ZenzClient {
 public:
  virtual ~ZenzClient() = default;

  virtual bool IsAvailable() const = 0;
  virtual bool SupportsRerankPreparation() const { return false; }

  virtual ZenzLiveResponse Convert(const ZenzLiveRequest& request) = 0;

  // True while the scorer that refused checks (an older scorer) still
  // serves: checks are not asked of it.  False once it is seen to be
  // replaced, and for a transport that never refuses them.  Cheap, and safe
  // to call while Convert() runs on another thread.
  virtual bool RefusesVerify() { return false; }

  // Sticky until Stop() has joined the worker.  A transport registers only a
  // wakeup callback; ownership of pipe/socket handles remains on the worker.
  void RequestStop() {
    std::lock_guard<std::mutex> lock(stop_mutex_);
    stop_requested_.store(true);
    if (interrupt_) {
      interrupt_();
    }
  }

  void ResetStop() { stop_requested_.store(false); }
  bool IsStopRequested() const { return stop_requested_.load(); }

  // Per-conversion interrupt, separate from the sticky lifecycle stop.
  // RequestCancel() may race with transport registration: the cancellation
  // remains latched until the *worker* reserves the next request. In-flight
  // transports must register a ScopedInterrupt to receive the wakeup.
  void RequestCancel() {
    std::lock_guard<std::mutex> lock(stop_mutex_);
    cancel_requested_.store(true);
    if (interrupt_) {
      interrupt_();
    }
  }

  // Called under ZenzLiveCorrector::mu_ immediately before starting a new
  // Convert(). Never reset on the calling/IME thread: that could erase a
  // cancellation belonging to an earlier in-flight request.
  void ResetCancel() { cancel_requested_.store(false); }
  bool IsCancelRequested() const { return cancel_requested_.load(); }

  class ScopedInterrupt {
   public:
    ScopedInterrupt(ZenzClient& client, std::function<void()> interrupt)
        : client_(client) {
      std::lock_guard<std::mutex> lock(client_.stop_mutex_);
      client_.interrupt_ = std::move(interrupt);
      if (client_.IsStopRequested() || client_.IsCancelRequested()) {
        client_.interrupt_();
      }
    }

    ~ScopedInterrupt() {
      std::lock_guard<std::mutex> lock(client_.stop_mutex_);
      client_.interrupt_ = nullptr;
    }

    ScopedInterrupt(const ScopedInterrupt&) = delete;
    ScopedInterrupt& operator=(const ScopedInterrupt&) = delete;

   private:
    ZenzClient& client_;
  };

 private:
  std::atomic<bool> stop_requested_{false};
  std::atomic<bool> cancel_requested_{false};
  std::mutex stop_mutex_;
  std::function<void()> interrupt_;
};

class ZenzLiveCorrector {
 public:
  explicit ZenzLiveCorrector(std::unique_ptr<ZenzClient> client);
  ~ZenzLiveCorrector();

  ZenzLiveCorrector(const ZenzLiveCorrector&) = delete;
  ZenzLiveCorrector& operator=(const ZenzLiveCorrector&) = delete;

  void Start();
  void Stop();

  // Latest-only submission. A queued old request is overwritten and the
  // currently running conversion is asked to abandon its transport wait.
  void Submit(ZenzLiveRequest request);

  // Clears queued request/result. Requests interruption of in-flight
  // transport I/O without setting sticky RequestStop(). Result publication
  // is additionally guarded by the submission epoch. Cancellation of the
  // model's own compute is not guaranteed.
  void CancelPending();

  // Returns the latest result only if its generation matches.
  std::optional<ZenzLiveResponse> TakeResult(uint32_t generation);

  // Waits until a result is there to take, or until `deadline`, or until the
  // request is cancelled or superseded. True when there is a result for
  // `generation` (TakeResult() then returns it).
  bool WaitForResult(uint32_t generation, absl::Time deadline);

  // See ZenzClient::RefusesVerify().
  bool RefusesVerify() { return client_ != nullptr && client_->RefusesVerify(); }

 private:
  void WorkerLoop();

  std::unique_ptr<ZenzClient> client_;

  std::mutex mu_;
  std::condition_variable cv_;
  // Signalled when a result is published or the request is dropped.
  std::condition_variable result_cv_;

  bool started_ = false;
  bool stop_ = false;

  std::optional<ZenzLiveRequest> latest_request_;
  std::optional<ZenzLiveResponse> latest_result_;
  // Incremented on every Submit()/CancelPending(). Protects against stale
  // in-flight completion even when generation values happen to be reused.
  uint64_t request_epoch_ = 0;

  std::thread worker_;
};

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_LIVE_CORRECTOR_H_
