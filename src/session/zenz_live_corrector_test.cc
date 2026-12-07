#include "session/zenz_live_corrector.h"

#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "session/zenz_prompt_builder.h"
#include "testing/gunit.h"

namespace mozc {
namespace session {
namespace {

class BlockingZenzClient final : public ZenzClient {
 public:
  bool IsAvailable() const override { return true; }

  ZenzLiveResponse Convert(const ZenzLiveRequest& request) override {
    ScopedInterrupt interrupt(*this, [this] { cv_.notify_all(); });
    {
      std::unique_lock<std::mutex> lock(mu_);
      entered_.push_back(request.generation);
      const bool first_call = entered_.size() == 1;
      cv_.notify_all();
      cv_.wait(lock, [&] {
        return IsStopRequested() ||
               (first_call ? release_first_ : release_second_);
      });
    }
    ZenzLiveResponse response;
    response.generation = request.generation;
    response.key = request.key;
    response.ok = !IsStopRequested();
    response.value = "synthetic-result";
    return response;
  }

  bool WaitForEntries(std::size_t count) {
    std::unique_lock<std::mutex> lock(mu_);
    return cv_.wait_for(lock, std::chrono::seconds(5), [&] {
      return entered_.size() >= count;
    });
  }
  void ReleaseFirst() {
    std::lock_guard<std::mutex> lock(mu_);
    release_first_ = true;
    cv_.notify_all();
  }
  void ReleaseSecond() {
    std::lock_guard<std::mutex> lock(mu_);
    release_second_ = true;
    cv_.notify_all();
  }

 private:
  std::mutex mu_;
  std::condition_variable cv_;
  bool release_first_ = false;
  bool release_second_ = false;
  std::vector<uint32_t> entered_;
};

ZenzLiveRequest SyntheticRequest(uint32_t generation) {
  ZenzLiveRequest request;
  request.generation = generation;
  request.key = "test-only";
  return request;
}

std::optional<ZenzLiveResponse> WaitForResult(ZenzLiveCorrector* corrector,
                                               uint32_t generation) {
  const auto deadline = std::chrono::steady_clock::now() +
                        std::chrono::seconds(5);
  while (std::chrono::steady_clock::now() < deadline) {
    auto response = corrector->TakeResult(generation);
    if (response) {
      return response;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
  }
  return std::nullopt;
}

TEST(ZenzLiveCorrectorTest, CancelledInFlightResultIsNotRepublished) {
  auto client = std::make_unique<BlockingZenzClient>();
  BlockingZenzClient* fake = client.get();
  ZenzLiveCorrector corrector(std::move(client));
  corrector.Submit(SyntheticRequest(1));
  ASSERT_TRUE(fake->WaitForEntries(1));

  corrector.CancelPending();
  corrector.Submit(SyntheticRequest(2));
  fake->ReleaseFirst();

  // Entry into the second Convert() proves the first Convert() has returned
  // and its worker publication step has completed.
  ASSERT_TRUE(fake->WaitForEntries(2));
  EXPECT_FALSE(corrector.TakeResult(1).has_value());

  fake->ReleaseSecond();
  auto result = WaitForResult(&corrector, 2);
  ASSERT_TRUE(result.has_value());
  EXPECT_TRUE(result->ok);
  EXPECT_EQ(result->generation, 2);
}

TEST(ZenzLiveCorrectorTest, SupersededSameGenerationIsNotRepublished) {
  auto client = std::make_unique<BlockingZenzClient>();
  BlockingZenzClient* fake = client.get();
  ZenzLiveCorrector corrector(std::move(client));
  corrector.Submit(SyntheticRequest(1));
  ASSERT_TRUE(fake->WaitForEntries(1));

  // Generation 1 is deliberately reused. Session normally increments its
  // generation, but the worker should invalidate by submission identity.
  corrector.Submit(SyntheticRequest(1));
  fake->ReleaseFirst();
  ASSERT_TRUE(fake->WaitForEntries(2));
  EXPECT_FALSE(corrector.TakeResult(1).has_value());

  fake->ReleaseSecond();
  auto result = WaitForResult(&corrector, 1);
  ASSERT_TRUE(result.has_value());
  EXPECT_TRUE(result->ok);
}

// Models a transport whose blocking receive is interrupted through the
// client's ScopedInterrupt, as in ZenzUnixSocketClient::Convert(). No model,
// process or system socket is used.
class CancelAwareZenzClient final : public ZenzClient {
 public:
  bool IsAvailable() const override { return true; }

  ZenzLiveResponse Convert(const ZenzLiveRequest& request) override {
    ScopedInterrupt interrupt(*this, [this] { cv_.notify_all(); });
    std::unique_lock<std::mutex> lock(mu_);
    entered_.push_back(request.generation);
    cv_.notify_all();
    if (entered_.size() == 1) {
      // Bounded wait also prevents test teardown from hanging after a failure.
      cv_.wait_for(lock, std::chrono::seconds(4), [this] {
        return IsStopRequested() || IsCancelRequested();
      });
      first_interrupted_ = IsCancelRequested();
    }
    ZenzLiveResponse response;
    response.generation = request.generation;
    response.key = request.key;
    response.ok = !IsStopRequested() && !IsCancelRequested();
    response.value = "synthetic-result";
    return response;
  }

  bool WaitForEntries(size_t count) {
    std::unique_lock<std::mutex> lock(mu_);
    return cv_.wait_for(lock, std::chrono::seconds(3), [&] {
      return entered_.size() >= count;
    });
  }
  bool FirstWasInterrupted() {
    std::lock_guard<std::mutex> lock(mu_);
    return first_interrupted_;
  }

 private:
  std::mutex mu_;
  std::condition_variable cv_;
  std::vector<uint32_t> entered_;
  bool first_interrupted_ = false;
};

TEST(ZenzLiveCorrectorTest, CancelPendingInterruptsActiveConversion) {
  auto client = std::make_unique<CancelAwareZenzClient>();
  CancelAwareZenzClient* fake = client.get();
  ZenzLiveCorrector corrector(std::move(client));
  corrector.Submit(SyntheticRequest(101));
  ASSERT_TRUE(fake->WaitForEntries(1));

  corrector.CancelPending();
  // The next request can complete without explicitly releasing the first.
  corrector.Submit(SyntheticRequest(102));
  ASSERT_TRUE(fake->WaitForEntries(2));
  EXPECT_TRUE(fake->FirstWasInterrupted());
  auto result = WaitForResult(&corrector, 102);
  ASSERT_TRUE(result.has_value());
  EXPECT_TRUE(result->ok);  // Non-sticky cancel must not affect request B.
  EXPECT_EQ(result->generation, 102);
}

TEST(ZenzLiveCorrectorTest, NewSubmitInterruptsSupersededConversion) {
  auto client = std::make_unique<CancelAwareZenzClient>();
  CancelAwareZenzClient* fake = client.get();
  ZenzLiveCorrector corrector(std::move(client));
  corrector.Submit(SyntheticRequest(201));
  ASSERT_TRUE(fake->WaitForEntries(1));

  // No explicit CancelPending(): Submit itself invalidates the active A.
  corrector.Submit(SyntheticRequest(202));
  ASSERT_TRUE(fake->WaitForEntries(2));
  EXPECT_TRUE(fake->FirstWasInterrupted());
  auto result = WaitForResult(&corrector, 202);
  ASSERT_TRUE(result.has_value());
  EXPECT_TRUE(result->ok);
}

// Test the race where a client is cancelled after the worker dequeues a
// request, but just before the transport registers its wakeup callback.
class LateRegisterZenzClient final : public ZenzClient {
 public:
  bool IsAvailable() const override { return true; }
  ZenzLiveResponse Convert(const ZenzLiveRequest& request) override {
    {
      std::unique_lock<std::mutex> lock(mu_);
      before_registration_ = true;
      cv_.notify_all();
      cv_.wait_for(lock, std::chrono::seconds(4), [this] {
        return allow_registration_ || IsStopRequested();
      });
    }
    ScopedInterrupt interrupt(*this, [this] {
      std::lock_guard<std::mutex> lock(mu_);
      notified_ = true;
      cv_.notify_all();
    });
    {
      std::unique_lock<std::mutex> lock(mu_);
      cv_.wait_for(lock, std::chrono::seconds(3), [this] {
        return notified_ || IsStopRequested();
      });
    }
    ZenzLiveResponse response;
    response.generation = request.generation;
    response.ok = !IsStopRequested() && !IsCancelRequested();
    return response;
  }
  void WaitForRegistrationPoint() {
    std::unique_lock<std::mutex> lock(mu_);
    EXPECT_TRUE(cv_.wait_for(lock, std::chrono::seconds(3), [this] {
      return before_registration_;
    }));
  }
  void AllowRegistration() {
    std::lock_guard<std::mutex> lock(mu_);
    allow_registration_ = true;
    cv_.notify_all();
  }
  bool WasNotified() {
    std::lock_guard<std::mutex> lock(mu_);
    return notified_;
  }
 private:
  std::mutex mu_;
  std::condition_variable cv_;
  bool before_registration_ = false;
  bool allow_registration_ = false;
  bool notified_ = false;
};

TEST(ZenzLiveCorrectorTest, CancelBeforeTransportRegistrationIsNotLost) {
  auto client = std::make_unique<LateRegisterZenzClient>();
  LateRegisterZenzClient* fake = client.get();
  ZenzLiveCorrector corrector(std::move(client));
  corrector.Submit(SyntheticRequest(301));
  fake->WaitForRegistrationPoint();
  corrector.CancelPending();
  fake->AllowRegistration();
  // Wait until the original conversion has returned. Cancellation must be
  // delivered even when the callback was registered after CancelPending().
  corrector.Submit(SyntheticRequest(302));
  auto second = WaitForResult(&corrector, 302);
  ASSERT_TRUE(second.has_value());
  EXPECT_TRUE(fake->WasNotified());
}

// Answers every chunk with its own reading in brackets and records what it
// was asked. No model, process or system socket is used.
class RecordingZenzClient final : public ZenzClient {
 public:
  bool IsAvailable() const override { return true; }

  ZenzLiveResponse Convert(const ZenzLiveRequest& request) override {
    std::lock_guard<std::mutex> lock(mu_);
    requests_.push_back(request);
    ZenzLiveResponse response;
    response.generation = request.generation;
    response.key = request.key;
    if (requests_.size() == fail_at_) {
      response.debug = "synthetic_failure";
      return response;
    }
    if (requests_.size() == cancel_at_) {
      RequestCancel();
    }
    response.ok = true;
    if (requests_.size() != empty_at_) {
      response.value = "[" + request.key + "]";
    }
    response.latency = absl::Milliseconds(10);
    return response;
  }

  std::vector<ZenzLiveRequest> requests() {
    std::lock_guard<std::mutex> lock(mu_);
    return requests_;
  }

  // 1-based index of the Convert() call that fails, answers nothing, or
  // cancels the request while it runs. 0 means never.
  std::size_t fail_at_ = 0;
  std::size_t empty_at_ = 0;
  std::size_t cancel_at_ = 0;

 private:
  std::mutex mu_;
  std::vector<ZenzLiveRequest> requests_;
};

ZenzLiveRequest ChunkedRequest() {
  ZenzLiveRequest request;
  request.generation = 7;
  request.key = "あいうえおかきくけ";
  request.prompt = "whole-prompt-must-not-be-sent";
  request.chunk_readings = {"あいう", "えおか", "きくけ"};
  request.prompt_options.left_context = "前の文";
  request.prompt_options.right_context = "後の文";
  request.chunk_left_context_chars = 6;
  request.timeout_msec = 123;
  return request;
}

TEST(ZenzLiveCorrectorTest, ChunksAreConvertedInOrderAndJoined) {
  auto client = std::make_unique<RecordingZenzClient>();
  RecordingZenzClient* fake = client.get();
  ZenzLiveCorrector corrector(std::move(client));
  corrector.Submit(ChunkedRequest());

  auto result = WaitForResult(&corrector, 7);
  ASSERT_TRUE(result.has_value());
  EXPECT_TRUE(result->ok);
  EXPECT_EQ(result->key, "あいうえおかきくけ");
  EXPECT_EQ(result->value, "[あいう][えおか][きくけ]");
  EXPECT_EQ(result->latency, absl::Milliseconds(30));

  const std::vector<ZenzLiveRequest> requests = fake->requests();
  ASSERT_EQ(requests.size(), 3);
  EXPECT_EQ(requests[0].key, "あいう");
  EXPECT_EQ(requests[1].key, "えおか");
  EXPECT_EQ(requests[2].key, "きくけ");
  // Each chunk reads the text before it: the context, then the answers so
  // far, cut to the last six characters.
  EXPECT_EQ(requests[0].left_context, "前の文");
  EXPECT_EQ(requests[1].left_context, "文[あいう]");
  EXPECT_EQ(requests[2].left_context, "][えおか]");

  const ZenzPromptBuilder builder;
  ZenzPromptOptions options;
  options.left_context = "前の文";
  EXPECT_EQ(requests[0].prompt, builder.Build("あいう", options));
  options.left_context = "][えおか]";
  options.right_context = "後の文";
  // Only the last chunk is followed by the text after the cursor.
  EXPECT_EQ(requests[2].prompt, builder.Build("きくけ", options));
  for (const ZenzLiveRequest& request : requests) {
    EXPECT_EQ(request.timeout_msec, 123);
    EXPECT_TRUE(request.chunk_readings.empty());
  }
}

TEST(ZenzLiveCorrectorTest, FailedChunkFailsTheWholeRequest) {
  auto client = std::make_unique<RecordingZenzClient>();
  RecordingZenzClient* fake = client.get();
  fake->fail_at_ = 2;
  ZenzLiveCorrector corrector(std::move(client));
  corrector.Submit(ChunkedRequest());

  auto result = WaitForResult(&corrector, 7);
  ASSERT_TRUE(result.has_value());
  EXPECT_FALSE(result->ok);
  EXPECT_TRUE(result->value.empty());
  EXPECT_EQ(result->debug, "synthetic_failure");
  EXPECT_EQ(fake->requests().size(), 2);
}

TEST(ZenzLiveCorrectorTest, EmptyChunkAnswerFailsTheWholeRequest) {
  auto client = std::make_unique<RecordingZenzClient>();
  RecordingZenzClient* fake = client.get();
  fake->empty_at_ = 3;
  ZenzLiveCorrector corrector(std::move(client));
  corrector.Submit(ChunkedRequest());

  auto result = WaitForResult(&corrector, 7);
  ASSERT_TRUE(result.has_value());
  EXPECT_FALSE(result->ok);
  EXPECT_TRUE(result->value.empty());
  EXPECT_EQ(result->debug, "zenz_chunk_empty");
}

TEST(ZenzLiveCorrectorTest, CancelStopsTheRemainingChunks) {
  auto client = std::make_unique<RecordingZenzClient>();
  RecordingZenzClient* fake = client.get();
  fake->cancel_at_ = 1;
  ZenzLiveCorrector corrector(std::move(client));
  corrector.Submit(ChunkedRequest());

  auto result = WaitForResult(&corrector, 7);
  ASSERT_TRUE(result.has_value());
  EXPECT_FALSE(result->ok);
  EXPECT_EQ(result->debug, "zenz_chunk_cancelled");
  EXPECT_EQ(fake->requests().size(), 1);
}

}  // namespace
}  // namespace session
}  // namespace mozc
