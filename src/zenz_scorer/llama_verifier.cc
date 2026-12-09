#include "zenz_scorer/llama_verifier.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdint>
#include <memory>
#include <mutex>
#include <numeric>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "ggml-backend.h"
#include "llama.h"
#include "zenz/zenz_token_info.h"
#include "zenz/zenz_wire_protocol.h"
#include "zenz_scorer/posix_server.h"

namespace mozc {
namespace zenz_scorer {
namespace {

void QuietLog(ggml_log_level level, const char* text, void*) {
  // llama.cpp reports every load and context step; the scorer's stderr keeps
  // only its errors.
  if (level == GGML_LOG_LEVEL_ERROR) {
    fputs(text, stderr);
  }
}

void InitBackendOnce() {
  static std::once_flag once;
  std::call_once(once, [] {
    llama_log_set(QuietLog, nullptr);
    llama_backend_init();
  });
}

// log-softmax of |logits| into |row|.
void LogSoftmax(const float* logits, int n, std::vector<float>* row) {
  row->resize(n);
  const float max = *std::max_element(logits, logits + n);
  double sum = 0.0;
  for (int i = 0; i < n; ++i) {
    sum += std::exp(static_cast<double>(logits[i] - max));
  }
  const float log_sum = max + static_cast<float>(std::log(sum));
  for (int i = 0; i < n; ++i) {
    (*row)[i] = std::min(0.0f, logits[i] - log_sum);
  }
}

}  // namespace

LlamaVerifier::LlamaVerifier(LlamaVerifierOptions options)
    : options_(std::move(options)) {}

LlamaVerifier::~LlamaVerifier() { Unload(); }

void LlamaVerifier::Unload() {
  if (context_ != nullptr) {
    llama_free(context_);
    context_ = nullptr;
  }
  if (model_ != nullptr) {
    llama_model_free(model_);
    model_ = nullptr;
  }
  on_gpu_ = false;
  end_tokens_.clear();
  evaluated_.clear();
  rows_.clear();
}

bool LlamaVerifier::Load(std::string* error) {
  if (model_ != nullptr) {
    return true;
  }
  InitBackendOnce();
  // Metal registers a GPU device where the system has one it can use.
  const bool has_gpu =
      ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_GPU) != nullptr;
  if (options_.use_gpu && has_gpu) {
    if (LoadOn(/*gpu=*/true, error)) {
      return true;
    }
    fprintf(stderr, "mozc_zenz_scorer: verifier uses the CPU (%s)\n",
            error->c_str());
    Unload();
  }
  return LoadOn(/*gpu=*/false, error);
}

bool LlamaVerifier::LoadOn(bool gpu, std::string* error) {
  llama_model_params model_params = llama_model_default_params();
  // No device to offload to: the CPU alone.
  static ggml_backend_dev_t no_devices[] = {nullptr};
  if (gpu) {
    // As llama-server by default: every layer on the GPU.
    if (options_.fail_gpu_for_test) {
      *error = "verifier_gpu_failed_for_test";
      return false;
    }
  } else {
    model_params.n_gpu_layers = 0;
    model_params.devices = no_devices;
  }
  model_ = llama_model_load_from_file(options_.model_path.c_str(),
                                      model_params);
  if (model_ == nullptr) {
    *error = "verifier_model_load_failed";
    return false;
  }
  llama_context_params params = llama_context_default_params();
  params.n_ctx = options_.context_size;
  params.n_batch = options_.context_size;
  params.n_ubatch = options_.context_size;
  params.n_seq_max = 1;
  params.n_threads = options_.threads;
  params.n_threads_batch = options_.threads;
  params.no_perf = true;
  params.op_offload = gpu;
  context_ = llama_init_from_model(model_, params);
  if (context_ == nullptr) {
    Unload();
    *error = "verifier_context_failed";
    return false;
  }
  on_gpu_ = gpu;
  const llama_vocab* vocab = llama_model_get_vocab(model_);
  n_vocab_ = llama_vocab_n_tokens(vocab);
  // The text can end with any end-of-generation token (this model's EOS is
  // not among them); llama-server stops at the most likely one.
  for (int32_t token = 0; token < n_vocab_; ++token) {
    if (llama_vocab_is_eog(vocab, token)) {
      end_tokens_.push_back(token);
    }
  }
  if (end_tokens_.empty()) {
    end_tokens_.push_back(llama_vocab_eos(vocab));
  }
  if (!Warmup()) {
    Unload();
    *error = "verifier_warmup_failed";
    return false;
  }
  return true;
}

bool LlamaVerifier::Warmup() {
  // The first decodes build the GPU pipelines (and, on a fresh system,
  // compile the embedded Metal kernels: seconds). Do it before the first
  // request, with a short and a longer batch as the checks use, as
  // llama-server warms up at load.
  for (const int32_t n : {1, 16}) {
    llama_batch batch = llama_batch_init(n, 0, 1);
    for (int32_t i = 0; i < n; ++i) {
      batch.token[i] = end_tokens_.front();
      batch.pos[i] = i;
      batch.n_seq_id[i] = 1;
      batch.seq_id[i][0] = 0;
      batch.logits[i] = 1;
    }
    batch.n_tokens = n;
    const int32_t status = llama_decode(context_, batch);
    llama_batch_free(batch);
    llama_memory_clear(llama_get_memory(context_), true);
    if (status != 0) {
      return false;
    }
  }
  return true;
}

bool LlamaVerifier::Tokenize(std::string_view text, bool is_prompt,
                             std::vector<int32_t>* tokens) const {
  // As llama-server reads a prompt: special tokens added and parsed. The
  // sentence is plain text.
  const llama_vocab* vocab = llama_model_get_vocab(model_);
  tokens->resize(text.size() + 2);
  int32_t n = llama_tokenize(vocab, text.data(),
                             static_cast<int32_t>(text.size()),
                             tokens->data(),
                             static_cast<int32_t>(tokens->size()), is_prompt,
                             is_prompt);
  if (n < 0) {
    tokens->resize(-n);
    n = llama_tokenize(vocab, text.data(), static_cast<int32_t>(text.size()),
                       tokens->data(), static_cast<int32_t>(tokens->size()),
                       is_prompt, is_prompt);
  }
  if (n < 0) {
    tokens->clear();
    return false;
  }
  tokens->resize(n);
  return true;
}

std::string LlamaVerifier::Piece(int32_t token) const {
  const llama_vocab* vocab = llama_model_get_vocab(model_);
  if (llama_vocab_is_eog(vocab, token)) {
    return "";
  }
  char buffer[64];
  int32_t n = llama_token_to_piece(vocab, token, buffer, sizeof(buffer), 0,
                                   /*special=*/true);
  if (n < 0) {
    std::string piece(-n, '\0');
    n = llama_token_to_piece(vocab, token, piece.data(),
                             static_cast<int32_t>(piece.size()), 0, true);
    piece.resize(std::max(n, 0));
    return piece;
  }
  return std::string(buffer, n);
}

void LlamaVerifier::Describe(const float* row, int32_t own,
                             ::mozc::zenz::ZenzTokenInfo* info) const {
  info->bytes = Piece(own);
  info->logprob = row[own];
  const int k = std::min(options_.top_k, n_vocab_);
  std::vector<int32_t> ids(n_vocab_);
  std::iota(ids.begin(), ids.end(), 0);
  std::partial_sort(ids.begin(), ids.begin() + k, ids.end(),
                    [row](int32_t a, int32_t b) {
                      return row[a] > row[b] || (row[a] == row[b] && a < b);
                    });
  info->top.clear();
  for (int i = 0; i < k; ++i) {
    info->top.push_back({Piece(ids[i]), row[ids[i]]});
  }
}

bool LlamaVerifier::Verify(std::string_view prompt, std::string_view target,
                           std::vector<::mozc::zenz::ZenzTokenInfo>* tokens,
                           LlamaVerifierStats* stats, std::string* error) {
  tokens->clear();
  if (context_ == nullptr) {
    *error = "verifier_not_loaded";
    return false;
  }
  std::vector<int32_t> prompt_tokens, target_tokens;
  if (!Tokenize(prompt, true, &prompt_tokens) ||
      !Tokenize(target, false, &target_tokens) || prompt_tokens.empty()) {
    *error = "verifier_tokenize_failed";
    return false;
  }
  std::vector<int32_t> all = prompt_tokens;
  all.insert(all.end(), target_tokens.begin(), target_tokens.end());
  if (all.size() > static_cast<size_t>(options_.context_size) ||
      target_tokens.size() + 1 > ::mozc::zenz::kMaxZenzTokenInfoTokens) {
    *error = "verifier_too_long";
    return false;
  }
  // Rows needed: the logits after the last prompt token and after every
  // sentence token.
  const size_t first_row = prompt_tokens.size() - 1;

  size_t start = 0;
  if (options_.reuse_prefix) {
    const size_t limit = std::min(evaluated_.size(), all.size());
    while (start < limit && evaluated_[start] == all[start]) {
      ++start;
    }
    for (size_t pos = first_row; pos < start; ++pos) {
      if (rows_[pos].empty()) {
        start = pos;
        break;
      }
    }
  }
  llama_memory_t memory = llama_get_memory(context_);
  if (!llama_memory_seq_rm(memory, 0, static_cast<llama_pos>(start), -1)) {
    llama_memory_clear(memory, true);
    start = 0;
  }
  evaluated_.resize(start);
  rows_.resize(start);

  const auto began = std::chrono::steady_clock::now();
  if (start < all.size()) {
    const int32_t n = static_cast<int32_t>(all.size() - start);
    llama_batch batch = llama_batch_init(n, 0, 1);
    for (int32_t i = 0; i < n; ++i) {
      const size_t pos = start + i;
      batch.token[i] = all[pos];
      batch.pos[i] = static_cast<llama_pos>(pos);
      batch.n_seq_id[i] = 1;
      batch.seq_id[i][0] = 0;
      batch.logits[i] = pos >= first_row ? 1 : 0;
    }
    batch.n_tokens = n;
    const int32_t status = on_gpu_ && options_.fail_gpu_decode_for_test
                               ? -3
                               : llama_decode(context_, batch);
    if (status != 0) {
      llama_batch_free(batch);
      llama_memory_clear(memory, true);
      evaluated_.clear();
      rows_.clear();
      *error = "verifier_decode_failed_" + std::to_string(status);
      if (on_gpu_) {
        // The GPU failed (out of memory, a lost device): go on with the
        // CPU and check this sentence again there.
        fprintf(stderr, "mozc_zenz_scorer: verifier uses the CPU (%s)\n",
                error->c_str());
        Unload();
        if (!LoadOn(/*gpu=*/false, error)) {
          return false;
        }
        return Verify(prompt, target, tokens, stats, error);
      }
      return false;
    }
    rows_.resize(all.size());
    for (int32_t i = 0; i < n; ++i) {
      const size_t pos = start + i;
      if (pos >= first_row) {
        LogSoftmax(llama_get_logits_ith(context_, i), n_vocab_, &rows_[pos]);
      }
    }
    llama_batch_free(batch);
    evaluated_ = all;
  }
  const auto decoded = std::chrono::steady_clock::now();

  tokens->resize(target_tokens.size() + 1);
  for (size_t i = 0; i < target_tokens.size(); ++i) {
    Describe(rows_[first_row + i].data(), target_tokens[i], &(*tokens)[i]);
  }
  const float* last = rows_[all.size() - 1].data();
  const int32_t end = *std::max_element(
      end_tokens_.begin(), end_tokens_.end(),
      [last](int32_t a, int32_t b) { return last[a] < last[b]; });
  Describe(last, end, &tokens->back());
  tokens->back().bytes.clear();

  if (stats != nullptr) {
    stats->prompt_tokens = static_cast<int>(prompt_tokens.size());
    stats->target_tokens = static_cast<int>(target_tokens.size());
    stats->reused_tokens = static_cast<int>(start);
    stats->gpu = on_gpu_;
    stats->decode_usec =
        std::chrono::duration_cast<std::chrono::microseconds>(decoded - began)
            .count();
  }
  return true;
}

PosixZenzBackend CreateLlamaVerifyBackend(LlamaVerifierOptions options) {
  auto verifier = std::make_shared<LlamaVerifier>(std::move(options));
  // Load now, not at the first request; a failure is retried then.
  std::string load_error;
  verifier->Load(&load_error);
  return [verifier](const PosixZenzRequest& request) -> PosixZenzResponse {
    PosixZenzResponse response;
    response.status = ::mozc::zenz::kZenzWireStatusError;
    std::string error;
    if (!verifier->Load(&error)) {
      response.debug = error;
      return response;
    }
    std::vector<::mozc::zenz::ZenzTokenInfo> tokens;
    LlamaVerifierStats stats;
    if (!verifier->Verify(request.prompt, request.verify_target, &tokens,
                          &stats, &error)) {
      response.debug = error;
      return response;
    }
    response.token_info = ::mozc::zenz::EncodeZenzTokenInfo(tokens);
    if (response.token_info.empty()) {
      response.debug = "verifier_encode_failed";
      return response;
    }
    response.status = ::mozc::zenz::kZenzWireStatusOk;
    response.debug = "verify prompt_tokens=" +
                     std::to_string(stats.prompt_tokens) +
                     " target_tokens=" + std::to_string(stats.target_tokens) +
                     " reused=" + std::to_string(stats.reused_tokens) +
                     " decode_us=" + std::to_string(stats.decode_usec) +
                     (stats.gpu ? " device=gpu" : " device=cpu");
    return response;
  };
}

}  // namespace zenz_scorer
}  // namespace mozc
