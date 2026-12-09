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
#include "session/zenz_prompt_builder.h"
#include "zenz/zenz_token_info.h"

namespace mozc {
namespace session {

struct ZenzLiveRequest {
  uint32_t generation = 0;

  // Original Mozc reading, usually hiragana.
  std::string key;

  // zenz prompt:
  //   U+EE02 + left_context + U+EE00 + reading_katakana + U+EE01
  std::string prompt;

  std::string reading_katakana;
  std::string left_context;

  // Current visible Mozc live conversion result.
  std::string mozc_value;

  // Runtime options.
  std::string pipe_name;
  uint32_t timeout_msec = 180;
  uint32_t max_output_chars = 128;

  absl::Time issued_at;

  // A long reading cut into chunks (see PlanZenzReadingChunks). When this is
  // not empty the worker ignores |prompt| and |reading_katakana|: it converts
  // the chunks in order and joins the answers. Each chunk is asked with the
  // last |chunk_left_context_chars| characters of |prompt_options|'s left
  // context plus the answers so far; only the last chunk gets the right
  // context. One failed chunk fails the whole request.
  std::vector<std::string> chunk_readings;
  ZenzPromptOptions prompt_options;
  size_t chunk_left_context_chars = 24;

  // Also ask for the generated tokens' candidates and probabilities, for the
  // confidence check (session/zenz_confidence_gate.h). A client that cannot
  // report them leaves ZenzLiveResponse::tokens empty.
  bool want_token_info = false;
  // Checks |verify_target| against Zenz instead of asking Zenz to write:
  // ZenzLiveResponse::tokens then has an entry for every token of the
  // sentence (its own token and Zenz's candidates there) and one for what
  // follows it. Only a scorer with the model in its own process
  // (kZenzWireVersionVerify) answers; ZenzLiveResponse::value stays empty.
  bool verify = false;
  std::string verify_target;
};

struct ZenzLiveResponse {
  uint32_t generation = 0;
  std::string key;
  std::string value;
  std::string debug;

  bool ok = false;
  bool timeout = false;

  absl::Duration latency = absl::ZeroDuration();

  // The generated tokens, when they were asked for and reported.
  std::vector<zenz::ZenzTokenInfo> tokens;
};

class ZenzClient {
 public:
  virtual ~ZenzClient() = default;

  virtual bool IsAvailable() const = 0;

  virtual ZenzLiveResponse Convert(const ZenzLiveRequest& request) = 0;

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
  // llama-server's own compute is not guaranteed.
  void CancelPending();

  // Returns the latest result only if its generation matches.
  std::optional<ZenzLiveResponse> TakeResult(uint32_t generation);

 private:
  void WorkerLoop();
  ZenzLiveResponse ConvertInChunks(const ZenzLiveRequest& request);

  std::unique_ptr<ZenzClient> client_;

  std::mutex mu_;
  std::condition_variable cv_;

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
