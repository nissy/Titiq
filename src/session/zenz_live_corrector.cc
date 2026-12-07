#include "session/zenz_live_corrector.h"

#include <cstddef>
#include <string>
#include <utility>

#include "absl/log/log.h"
#include "session/zenz_chunk_planner.h"
#include "session/zenz_prompt_builder.h"

namespace mozc {
namespace session {

ZenzLiveCorrector::ZenzLiveCorrector(std::unique_ptr<ZenzClient> client)
    : client_(std::move(client)) {}

ZenzLiveCorrector::~ZenzLiveCorrector() {
  Stop();
}

void ZenzLiveCorrector::Start() {
  std::lock_guard<std::mutex> lock(mu_);
  if (started_) {
    return;
  }
  stop_ = false;
  if (client_) {
    client_->ResetStop();
  }
  started_ = true;
  worker_ = std::thread(&ZenzLiveCorrector::WorkerLoop, this);
}

void ZenzLiveCorrector::Stop() {
  {
    std::lock_guard<std::mutex> lock(mu_);
    if (!started_) {
      return;
    }
    stop_ = true;
    if (client_) {
      client_->RequestStop();
    }
    latest_request_.reset();
    latest_result_.reset();
  }
  cv_.notify_all();

  if (worker_.joinable()) {
    worker_.join();
  }

  std::lock_guard<std::mutex> lock(mu_);
  started_ = false;
}

void ZenzLiveCorrector::Submit(ZenzLiveRequest request) {
  Start();

  {
    std::lock_guard<std::mutex> lock(mu_);
    ++request_epoch_;
    // Wake a superseded in-flight Convert(). There is only one worker;
    // ResetCancel() is performed when that worker dequeues the next request.
    if (client_) {
      client_->RequestCancel();
    }
    latest_request_ = std::move(request);
    latest_result_.reset();
  }
  cv_.notify_one();
}

void ZenzLiveCorrector::CancelPending() {
  std::lock_guard<std::mutex> lock(mu_);
  ++request_epoch_;
  if (client_) {
    client_->RequestCancel();
  }
  latest_request_.reset();
  latest_result_.reset();
}

std::optional<ZenzLiveResponse> ZenzLiveCorrector::TakeResult(
    uint32_t generation) {
  std::lock_guard<std::mutex> lock(mu_);
  if (!latest_result_.has_value()) {
    return std::nullopt;
  }
  if (latest_result_->generation != generation) {
    latest_result_.reset();
    return std::nullopt;
  }

  std::optional<ZenzLiveResponse> result = std::move(latest_result_);
  latest_result_.reset();
  return result;
}

ZenzLiveResponse ZenzLiveCorrector::ConvertInChunks(
    const ZenzLiveRequest& request) {
  ZenzLiveResponse response;
  response.generation = request.generation;
  response.key = request.key;

  const ZenzPromptBuilder prompt_builder;
  const size_t chunk_count = request.chunk_readings.size();
  std::string converted;
  for (size_t i = 0; i < chunk_count; ++i) {
    // A cancelled or superseded request must not keep the model busy with
    // the chunks that are left.
    if (client_->IsStopRequested() || client_->IsCancelRequested()) {
      response.debug = "zenz_chunk_cancelled";
      return response;
    }

    const std::string& reading = request.chunk_readings[i];
    ZenzPromptOptions options = request.prompt_options;
    options.left_context = BuildZenzChunkLeftContext(
        request.prompt_options.left_context, converted,
        request.chunk_left_context_chars);
    if (i + 1 < chunk_count) {
      // The text after the cursor follows the last chunk only.
      options.right_context.clear();
    }

    ZenzLiveRequest chunk;
    chunk.generation = request.generation;
    chunk.key = reading;
    chunk.prompt = prompt_builder.Build(reading, options);
    chunk.reading_katakana = prompt_builder.HiraganaToKatakana(reading);
    chunk.left_context = options.left_context;
    chunk.pipe_name = request.pipe_name;
    chunk.timeout_msec = request.timeout_msec;
    chunk.max_output_chars = request.max_output_chars;
    chunk.issued_at = request.issued_at;

    ZenzLiveResponse chunk_response = client_->Convert(chunk);
    response.latency += chunk_response.latency;
    if (!chunk_response.ok || chunk_response.timeout) {
      response.timeout = chunk_response.timeout;
      response.debug = chunk_response.debug.empty()
                           ? "zenz_chunk_failed"
                           : std::move(chunk_response.debug);
      return response;
    }
    if (chunk_response.value.empty()) {
      response.debug = "zenz_chunk_empty";
      return response;
    }
    converted.append(chunk_response.value);
  }

  response.ok = true;
  response.value = std::move(converted);
  response.debug = "zenz_chunked";
  return response;
}

void ZenzLiveCorrector::WorkerLoop() {
  while (true) {
    std::optional<ZenzLiveRequest> request;
    uint64_t request_epoch = 0;

    {
      std::unique_lock<std::mutex> lock(mu_);
      cv_.wait(lock, [this] {
        return stop_ || latest_request_.has_value();
      });

      if (stop_) {
        return;
      }

      request_epoch = request_epoch_;
      // Serialize ResetCancel() with Submit()/CancelPending() under mu_;
      // otherwise a new request could clear an in-flight cancellation.
      if (client_) {
        client_->ResetCancel();
      }
      request = std::move(latest_request_);
      latest_request_.reset();
    }

    if (!request.has_value()) {
      continue;
    }

    ZenzLiveResponse response;
    response.generation = request->generation;
    response.key = request->key;

    if (!client_ || !client_->IsAvailable()) {
      response.ok = false;
      response.debug = "zenz_client_unavailable";
    } else {
      response = request->chunk_readings.empty()
                     ? client_->Convert(*request)
                     : ConvertInChunks(*request);
    }

    {
      std::lock_guard<std::mutex> lock(mu_);

      // A cancellation or superseding submission must invalidate the result
      // even when an in-flight Convert() eventually returns. Generation alone
      // is insufficient here because a client may reuse it in a later submit.
      if (!stop_ && request_epoch == request_epoch_) {
        latest_result_ = std::move(response);
      }
    }
  }
}

}  // namespace session
}  // namespace mozc
