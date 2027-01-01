#include "zenz_scorer/llama_verifier.h"

#include <Accelerate/Accelerate.h>
#include <dispatch/dispatch.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/types.h>

#if defined(__APPLE__)
#include <CommonCrypto/CommonDigest.h>
#include <CommonCrypto/CommonHMAC.h>
#include <stdlib.h>
#include <string.h>
#endif

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <functional>
#include <future>
#include <iterator>
#include <memory>
#include <mutex>
#include <numeric>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "base/util.h"
#include "ggml-backend.h"
#include "llama.h"
#include "zenz/kana_stem.h"
#include "zenz/zenz_token_info.h"
#include "zenz/zenz_wire_protocol.h"
#include "zenz_scorer/metal_weights.h"
#include "zenz_scorer/posix_server.h"

namespace mozc {
namespace zenz_scorer {
namespace {

// Session generations are local to one input session. Assign a separate
// process-wide number and stop issuing numbers before the reserved hints.
// A restarted process is distinguished by the client via LOCAL_PEERTOKEN.
uint32_t NextBranchId() {
  static std::atomic<uint32_t> next{zenz::kFirstZenzBranchId};
  uint32_t id = next.load(std::memory_order_relaxed);
  while (zenz::IsZenzBranchId(id)) {
    if (next.compare_exchange_weak(id, id + 1, std::memory_order_relaxed))
      return id;
  }
  return 0;
}

int CountChars(std::string_view text) {
  int n = 0;
  for (const char c : text) {
    n += (static_cast<unsigned char>(c) & 0xC0) != 0x80;
  }
  return n;
}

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

}  // namespace

void internal::LogSoftmax(const float* logits, int n, std::vector<float>* row) {
  row->resize(n);
  if (n == 0) return;
  float max;
  vDSP_maxv(logits, 1, &max, n);
  // Bound scratch space independently of vocabulary size. Keep subtraction
  // in float and accumulate doubles in token order as in the scalar version.
  constexpr int kBlock = 256;
  double shifted[kBlock];
  double weights[kBlock];
  double sum = 0.0;
  for (int start = 0; start < n;) {
    const int count = std::min(kBlock, n - start);
    for (int i = 0; i < count; ++i) {
      shifted[i] = logits[start + i] - max;
    }
    vvexp(weights, shifted, &count);
    for (int i = 0; i < count; ++i) sum += weights[i];
    start += count;
  }
  const float log_sum = max + static_cast<float>(std::log(sum));
  for (int i = 0; i < n; ++i) {
    (*row)[i] = std::min(0.0f, logits[i] - log_sum);
  }
}

LlamaVerifier::LlamaVerifier(LlamaVerifierOptions options)
    : options_(std::move(options)) {}

LlamaVerifier::~LlamaVerifier() { Unload(); }

void LlamaVerifier::Unload() {
  branch_id_ = 0;
  prompt_size_ = 0;
  branch_ = {};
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
    fprintf(stderr, "titiq_zenz_scorer: verifier uses the CPU (%s)\n",
            error->c_str());
    Unload();
  }
  return LoadOn(/*gpu=*/false, error);
}

bool LlamaVerifier::LoadOn(bool gpu, std::string* error) {
  llama_model_params model_params = llama_model_default_params();
  // Allow CPU weight repacking only on the CPU path, including a reload
  // after Metal fails.
  model_params.use_extra_bufts = !gpu;
  // No device to offload to: the CPU alone.
  static ggml_backend_dev_t no_devices[] = {nullptr};
  if (gpu) {
    // As llama-server by default: every layer on the GPU.
    if (options_.fail_gpu_for_test) {
      *error = "verifier_gpu_failed_for_test";
      return false;
    }
    model_ = internal::LoadMetalWeights(options_.model_path, model_params);
  } else {
    model_params.n_gpu_layers = 0;
    model_params.devices = no_devices;
  }
#if defined(TITIQ_VERIFY_INSTANCE)
  const bool expanded = model_ != nullptr;
#endif
  if (!model_) {
    // Expansion validates the weights. The original loader must also reject
    // non-finite values, including when expansion failed on corrupt data.
    model_params.check_tensors = true;
    model_ =
        llama_model_load_from_file(options_.model_path.c_str(), model_params);
  }
  if (model_ == nullptr) {
    *error = "verifier_model_load_failed";
    return false;
  }
  llama_context_params params = llama_context_default_params();
  params.n_ctx = options_.context_size;
  params.n_batch = options_.context_size;
  params.n_ubatch = options_.context_size;
  // Keep the original context budget. Unified sequences share existing
  // KV cells; copying a suffix between them changes only sequence metadata.
  if (gpu && options_.reuse_prefix) {
    params.kv_unified = true;
    params.n_seq_max = 2;
  } else {
    params.n_seq_max = 1;
  }
  const ThreadSettings& settings = gpu ? options_.metal : options_.cpu;
  params.n_threads = settings.single;
  params.n_threads_batch = settings.batch;
  params.no_perf = true;
  params.op_offload = gpu;
  context_ = llama_init_from_model(model_, params);
  if (context_ == nullptr) {
    Unload();
    *error = "verifier_context_failed";
    return false;
  }
  // Consume before warmup: a failed GPU warmup or decode may load the
  // verifier again on the CPU. Neither should restart optional work.
  if (options_.on_first_context) {
    std::exchange(options_.on_first_context, {})();
  }
  on_gpu_ = gpu;
  llama_set_abort_callback(context_, &LlamaVerifier::Abort, this);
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
#if defined(TITIQ_VERIFY_INSTANCE)
  const char* weights = gpu ? "metal_original" : "cpu_original";
  fprintf(stderr, "zenz_weights=%s\n", expanded ? "metal_fp16" : weights);
#endif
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

std::vector<int32_t> internal::TopTokenIds(const std::vector<float>& row,
                                           int top_k) {
  if (top_k <= 0 || row.empty()) return {};
  const size_t k = std::min(static_cast<size_t>(top_k), row.size());
  const auto better = [&row](int32_t a, int32_t b) {
    return row[a] > row[b] || (row[a] == row[b] && a < b);
  };
  // Keep the weakest retained token at the root. Only replacements
  // require heap work, and only k IDs are ever materialized at once.
  std::vector<int32_t> ids(k);
  std::iota(ids.begin(), ids.end(), 0);
  std::make_heap(ids.begin(), ids.end(), better);
  const auto consider = [&](size_t i) {
    // IDs arrive in ascending order, so a tie cannot displace the root.
    if (!(row[i] > row[ids.front()])) return;
    const auto id = static_cast<int32_t>(i);
    std::pop_heap(ids.begin(), ids.end(), better);
    ids.back() = id;
    std::push_heap(ids.begin(), ids.end(), better);
  };
  size_t i = k;
#if defined(__aarch64__)
  // The cutoff only rises. Reject a whole block if no score beats it,
  // otherwise recheck each ID in order against the updated heap.
  constexpr size_t kBlock = 16;
  for (; row.size() - i >= kBlock; i += kBlock) {
    const float32x4_t cutoff = vdupq_n_f32(row[ids.front()]);
    const auto beats = [&](size_t offset) {
      return vcgtq_f32(vld1q_f32(row.data() + i + offset), cutoff);
    };
    const uint32x4_t mask = vorrq_u32(vorrq_u32(beats(0), beats(4)),
                                      vorrq_u32(beats(8), beats(12)));
    if (vmaxvq_u32(mask) == 0) continue;
    for (size_t j = 0; j < kBlock; ++j) consider(i + j);
  }
#endif
  for (; i < row.size(); ++i) consider(i);
  std::sort_heap(ids.begin(), ids.end(), better);
  return ids;
}

void LlamaVerifier::Describe(Row* row, int32_t own,
                             ::mozc::zenz::ZenzTokenInfo* info) const {
  info->bytes = Piece(own);
  info->logprob = row->logprobs[own];
  info->top.clear();
  info->top.reserve(row->top_ids.size());
  for (const int32_t id : row->top_ids) {
    info->top.push_back({Piece(id), row->logprobs[id]});
  }
}

bool LlamaVerifier::Abort(void* verifier) {
  const LlamaVerifier* self = static_cast<const LlamaVerifier*>(verifier);
  return self->stop_ && self->stop_();
}

void LlamaVerifier::DropBranch() {
  if (branch_.suffix.empty()) return;
  branch_ = {};
  auto memory = llama_get_memory(context_);
  if (!llama_memory_seq_rm(memory, 1, 0, -1)) {
    llama_memory_clear(memory, true);
    evaluated_.clear();
    rows_.clear();
  }
}

void LlamaVerifier::BeginConversion(uint32_t branch_id) {
  DropBranch();
  prompt_size_ = 0;
  branch_id_ = on_gpu_ && options_.reuse_prefix ? branch_id : 0;
}

// Use the same spare sequence as the displaced suffix. Only fork beyond
// the cached prefix, without cutting either prompt or growing the KV arena.
int LlamaVerifier::PrepareAlternative(const std::vector<int32_t>& all,
                                      size_t start,
                                      std::string_view alternative) {
  if (alternative.empty() || start >= all.size()) return 0;
  std::vector<int32_t> target;
  if (!Tokenize(alternative, false, &target) ||
      target.size() + 1 > zenz::kMaxZenzTokenInfoTokens)
    return 0;
  const auto [main, other] = std::mismatch(
      all.begin() + prompt_size_, all.end(), target.begin(), target.end());
  const size_t split = main - all.begin();
  const size_t extra = target.end() - other;
  if (split < start || main == all.end() || !extra ||
      all.size() + extra > static_cast<size_t>(options_.context_size) ||
      all.size() - start + extra >
          std::min(llama_n_batch(context_), llama_n_ubatch(context_)))
    return 0;
  branch_.begin = split;
  branch_.suffix.assign(other, target.end());
  auto memory = llama_get_memory(context_);
  llama_memory_seq_cp(memory, 0, 1, 0, start);
  if (llama_memory_seq_pos_min(memory, 1) != 0 ||
      llama_memory_seq_pos_max(memory, 1) !=
          static_cast<llama_pos>(start - 1)) {
    DropBranch();
    return 0;
  }
  return static_cast<int>(extra);
}

size_t LlamaVerifier::SelectPrefix(const std::vector<int32_t>& all,
                                   size_t start, LlamaVerifierStats& stats,
                                   std::string_view alternative) {
  if (start == all.size() && start == evaluated_.size()) return start;
  auto memory = llama_get_memory(context_);
  const size_t split = branch_.begin;
  // If the current path already matches beyond the split, the old path
  // cannot do better. Never splice unrelated suffixes onto a new prefix.
  if (!branch_.suffix.empty() && start == split) {
    size_t n = 0;
    while (n < branch_.suffix.size() && split + n < all.size() &&
           all[split + n] == branch_.suffix[n] &&
           !branch_.rows[n].logprobs.empty()) {
      ++n;
    }
    if (n && llama_memory_seq_rm(memory, 0, split, -1)) {
      llama_memory_seq_cp(memory, 1, 0, split, split + n);
      if (llama_memory_seq_pos_min(memory, 0) == 0 &&
          llama_memory_seq_pos_max(memory, 0) ==
              static_cast<llama_pos>(split + n - 1)) {
        evaluated_.resize(split);
        evaluated_.insert(evaluated_.end(), branch_.suffix.begin(),
                          branch_.suffix.begin() + n);
        rows_.resize(split + n);
        std::move(branch_.rows.begin(), branch_.rows.begin() + n,
                  rows_.begin() + split);
        DropBranch();
        if (evaluated_.empty()) return 0;
        stats.branch_saved = static_cast<int>(n);
        return split + n;
      }
      // An incomplete copy cannot supply even the old path's logits.
      llama_memory_clear(memory, true);
      branch_ = {};
      return 0;
    }
  }
  DropBranch();
  if (evaluated_.empty()) return 0;
  stats.batch_extra = PrepareAlternative(all, start, alternative);
  if (evaluated_.empty()) return 0;
  if (stats.batch_extra || start == evaluated_.size() ||
      evaluated_.size() - start + all.size() >
          static_cast<size_t>(options_.context_size))
    return start;
  llama_memory_seq_cp(memory, 0, 1, start, -1);
  if (llama_memory_seq_pos_min(memory, 1) != static_cast<llama_pos>(start) ||
      llama_memory_seq_pos_max(memory, 1) !=
          static_cast<llama_pos>(evaluated_.size() - 1)) {
    llama_memory_clear(memory, true);
    return 0;
  }
  branch_.begin = start;
  branch_.suffix.assign(evaluated_.begin() + start, evaluated_.end());
  branch_.rows.assign(std::make_move_iterator(rows_.begin() + start),
                      std::make_move_iterator(rows_.end()));
  return start;
}

bool LlamaVerifier::Extend(const std::vector<int32_t>& all, size_t first_row,
                           LlamaVerifierStats& stats, std::string* error,
                           std::string_view alternative) {
  if (stop_ && stop_()) {
    *error = "verifier_stopped";
    return false;
  }
  size_t start = 0;
  if (options_.reuse_prefix) {
    const size_t limit = std::min(evaluated_.size(), all.size());
    while (start < limit && evaluated_[start] == all[start]) {
      ++start;
    }
    for (size_t pos = first_row; pos < start; ++pos) {
      if (rows_[pos].logprobs.empty()) {
        start = pos;
        break;
      }
    }
  }
  if (prompt_size_) {
    // An exact prompt requires both its boundary and all its token IDs.
    // Never retain the text of the preceding context separately.
    if (prompt_size_ == first_row + 1 && start >= prompt_size_) {
      start = SelectPrefix(all, start, stats, alternative);
    } else {
      DropBranch();
      if (evaluated_.empty()) start = 0;
    }
  }
  llama_memory_t memory = llama_get_memory(context_);
  if (!llama_memory_seq_rm(memory, 0, static_cast<llama_pos>(start), -1)) {
    llama_memory_clear(memory, true);
    branch_ = {};
    stats.branch_saved = 0;
    stats.batch_extra = 0;
    start = 0;
  }
  evaluated_.resize(start);
  rows_.resize(start);
  stats.reused_tokens = static_cast<int>(start);
  stats.settings = Settings();
  stats.settings.single = llama_n_threads(context_);
  stats.settings.batch = llama_n_threads_batch(context_);
  if (start >= all.size()) {
    return true;
  }
  const int32_t n = static_cast<int32_t>(all.size() - start);
  // The arm64 repacked CPU kernels multiply four rows together and
  // evaluate each leftover row separately. Only a three-row tail pays
  // for rounding up. In this causal model a trailing EOS cannot affect
  // earlier rows. Never shorten the real prompt to make room for it.
  const size_t first = std::max(start, first_row);
  const int32_t extra = stats.batch_extra;
  const size_t count = all.size() - first + extra;
  // With the pinned Metal backend, the few-row MMA path ends at 16.
  // Fill just the first 32-row MM tile, without cutting context, changing
  // the output projection, or occupying cells reserved for another path.
  constexpr int32_t kTile = 32;
  const bool pad_metal =
      on_gpu_ && !stats.padding_retry && n > 16 && n < kTile && !extra &&
      branch_.suffix.empty() && alternative.empty() &&
      start + kTile <= static_cast<size_t>(options_.context_size) &&
      kTile <= std::min(llama_n_batch(context_), llama_n_ubatch(context_));
  int32_t padded = pad_metal ? kTile : n;
#if defined(__aarch64__)
  if (!on_gpu_ && n % 4 == 3 &&
      all.size() < static_cast<size_t>(options_.context_size)) {
    ++padded;
  }
#endif
  llama_batch batch = llama_batch_init(padded + extra, 0, extra ? 2 : 1);
  for (int32_t i = 0; i < padded; ++i) {
    const size_t pos = start + i;
    batch.token[i] = i < n ? all[pos] : end_tokens_.front();
    batch.pos[i] = static_cast<llama_pos>(pos);
    const bool shared = extra && pos < branch_.begin;
    batch.n_seq_id[i] = shared ? 2 : 1;
    batch.seq_id[i][0] = 0;
    if (shared) batch.seq_id[i][1] = 1;
    batch.logits[i] =
        pos >= first_row && (i < n || (!on_gpu_ && count % 4 == 3));
  }
  for (int32_t i = 0; i < extra; ++i) {
    batch.token[n + i] = branch_.suffix[i];
    batch.pos[n + i] = static_cast<llama_pos>(branch_.begin + i);
    batch.n_seq_id[n + i] = 1;
    batch.seq_id[n + i][0] = 1;
    batch.logits[n + i] = true;
  }
  batch.n_tokens = padded + extra;
  const bool fail_decode = (on_gpu_ && options_.fail_gpu_decode_for_test) ||
                           (pad_metal && options_.fail_metal_padding_for_test);
  const int32_t status = fail_decode ? -3 : llama_decode(context_, batch);
  // A failed padded decode or trim cannot supply a trustworthy prefix.
  // Restart once with just the real input. A cancellation is never retried.
  const auto retry_unpadded = [&] {
    llama_batch_free(batch);
    llama_memory_clear(memory, true);
    evaluated_.clear();
    rows_.clear();
    stats.branch_saved = 0;
    stats.padding_retry = true;
    return Extend(all, first_row, stats, error);
  };
  if (pad_metal && status != 0 && status != 2) return retry_unpadded();
  if (!branch_.suffix.empty() && (status == 1 || (extra && status < 0))) {
    // Retry the original request alone. Only a capacity failure guarantees
    // that no partial work was committed on a failed decode.
    llama_batch_free(batch);
    DropBranch();
    stats.batch_extra = 0;
    if (status != 1) {
      llama_memory_clear(memory, true);
      evaluated_.clear();
      rows_.clear();
    }
    return Extend(all, first_row, stats, error);
  }
  if (status == 2) {
    // Stopped (Abort()): what was held before stays, the rest goes.
    llama_batch_free(batch);
    if (!llama_memory_seq_rm(memory, 0, static_cast<llama_pos>(start), -1)) {
      llama_memory_clear(memory, true);
      evaluated_.clear();
      rows_.clear();
    }
    *error = "verifier_stopped";
    return false;
  }
  if (status != 0) {
    llama_batch_free(batch);
    llama_memory_clear(memory, true);
    evaluated_.clear();
    rows_.clear();
    *error = "verifier_decode_failed_" + std::to_string(status);
    if (on_gpu_) {
      // The GPU failed (out of memory, a lost device): go on with the CPU
      // and evaluate these tokens again there.
      fprintf(stderr, "titiq_zenz_scorer: verifier uses the CPU (%s)\n",
              error->c_str());
      Unload();
      if (!LoadOn(/*gpu=*/false, error)) {
        return false;
      }
      stats.branch_saved = 0;
      stats.fell_back = true;
      stats.failed_new_tokens = n;
      return Extend(all, first_row, stats, error);
    }
    return false;
  }
  // Remove every extra position before a comparison can save the KV state.
  if (padded != n && (!llama_memory_seq_rm(
                          memory, 0, static_cast<llama_pos>(all.size()), -1) ||
                      llama_memory_seq_pos_max(memory, 0) !=
                          static_cast<llama_pos>(all.size() - 1))) {
    if (pad_metal) return retry_unpadded();
    llama_batch_free(batch);
    llama_memory_clear(memory, true);
    evaluated_.clear();
    rows_.clear();
    *error = "verifier_trim_failed";
    return false;
  }
  if (pad_metal) stats.metal_padding = padded - n;
  // Output order is the main path followed by the independent suffix.
  rows_.resize(all.size() + extra);
  // Use at least four new rows per worker. Short suffixes stay serial.
  const size_t parts =
      std::min<size_t>(std::clamp(Settings().scoring, 1, 4), count / 4);
  stats.scoring_rows = static_cast<int>(count);
  stats.scoring_parts = static_cast<int>(std::max<size_t>(1, parts));
  const auto prepare = [vocab = n_vocab_, k = options_.top_k](
                           Row& row, const float* logits) {
    internal::LogSoftmax(logits, vocab, &row.logprobs);
    row.top_ids = internal::TopTokenIds(row.logprobs, k);
  };
  // The first access synchronizes device work. Keep it out of the
  // checker-only CPU scoring interval without changing production timing.
#if defined(TITIQ_VERIFY_INSTANCE)
  llama_synchronize(context_);
  const auto scoring_start = std::chrono::steady_clock::now();
#endif
  if (parts < 2) {
    for (size_t pos = first; pos < rows_.size(); ++pos) {
      prepare(rows_[pos], llama_get_logits_ith(
                              context_, static_cast<int32_t>(pos - start)));
    }
  } else {
    // llama_get_logits_ith synchronizes and can reorder context-owned output.
    // Resolve every pointer on the caller before reading this batch in parallel.
    std::vector<const float*> logits(count);
    for (size_t i = 0; i < count; ++i) {
      logits[i] = llama_get_logits_ith(
          context_, static_cast<int32_t>(first + i - start));
    }
    // Each worker owns a disjoint range. dispatch_apply_f joins them before
    // the batch is freed or the context can be used for another decode.
    auto process = [&](size_t part) {
      const size_t end = count * (part + 1) / parts;
      for (size_t i = count * part / parts; i < end; ++i) {
        prepare(rows_[first + i], logits[i]);
      }
    };
    dispatch_apply_f(parts, DISPATCH_APPLY_AUTO, &process,
                     [](void* context, size_t part) {
                       (*static_cast<decltype(process)*>(context))(part);
                     });
  }
#if defined(TITIQ_VERIFY_INSTANCE)
  stats.scoring_usec = std::chrono::duration_cast<std::chrono::microseconds>(
                           std::chrono::steady_clock::now() - scoring_start)
                           .count();
#endif
  llama_batch_free(batch);
  if (extra) {
    if (!llama_memory_seq_rm(memory, 1, 0, branch_.begin) ||
        llama_memory_seq_pos_min(memory, 1) !=
            static_cast<llama_pos>(branch_.begin) ||
        llama_memory_seq_pos_max(memory, 1) !=
            static_cast<llama_pos>(branch_.begin + extra - 1)) {
      DropBranch();
      stats.batch_extra = 0;
      if (evaluated_.empty()) return Extend(all, first_row, stats, error);
    } else {
      branch_.rows.assign(std::make_move_iterator(rows_.begin() + all.size()),
                          std::make_move_iterator(rows_.end()));
    }
    rows_.resize(all.size());
  }
  evaluated_ = all;
  return true;
}

namespace {

// Markers are U+EE00..U+EE0F: EE B8 80..8F in UTF-8.
bool IsMarkerAt(std::string_view text, size_t i) {
  return static_cast<unsigned char>(text[i]) == 0xEE && i + 2 < text.size() &&
         static_cast<unsigned char>(text[i + 1]) == 0xB8 &&
         (static_cast<unsigned char>(text[i + 2]) & 0xF0) == 0x80;
}

size_t NextMarker(std::string_view text, size_t from) {
  for (size_t i = from; i < text.size(); ++i) {
    if (IsMarkerAt(text, i)) {
      return i;
    }
  }
  return text.size();
}

// The conditions, in the order they give way. The check judges the words of
// a sentence for its reading: settings (notation) and style (how sentences
// end) say least about that, the topic most (it picks among words of the
// same reading), the profile in between.
constexpr unsigned char kConditionDropOrder[] = {
    0x86,  // U+EE06 settings
    0x85,  // U+EE05 style
    0x83,  // U+EE03 profile
    0x84,  // U+EE04 topic
};

// The characters of the context (after U+EE02 at the start, to the next
// marker), and the bytes where it starts and ends.
size_t ContextChars(std::string_view prompt, size_t* begin, size_t* end) {
  constexpr std::string_view kContextBegin = "\xEE\xB8\x82";  // U+EE02
  *begin = *end = 0;
  if (!prompt.starts_with(kContextBegin)) {
    return 0;
  }
  *begin = kContextBegin.size();
  *end = NextMarker(prompt, *begin);
  return CountChars(prompt.substr(*begin, *end - *begin));
}

size_t ContextLevels(std::string_view prompt) {
  size_t begin, end;
  const size_t chars = ContextChars(prompt, &begin, &end);
  return (chars + LlamaVerifier::kContextDropStepChars - 1) /
         LlamaVerifier::kContextDropStepChars;
}

}  // namespace

size_t LlamaVerifier::PromptLevels(std::string_view prompt) {
  size_t conditions = 0;
  for (size_t i = 0; i < prompt.size(); ++i) {
    if (!IsMarkerAt(prompt, i)) {
      continue;
    }
    const unsigned char mark = static_cast<unsigned char>(prompt[i + 2]);
    if (mark == 0x80) {
      break;
    }
    conditions += std::find(std::begin(kConditionDropOrder),
                            std::end(kConditionDropOrder),
                            mark) != std::end(kConditionDropOrder);
  }
  return ContextLevels(prompt) + conditions;
}

bool LlamaVerifier::ShortenPrompt(std::string_view prompt, size_t level,
                                  std::string* shortened) {
  *shortened = std::string(prompt);
  if (level == 0) {
    return true;
  }
  size_t context_begin, context_end;
  ContextChars(prompt, &context_begin, &context_end);
  // Levels 1..context_levels drop the context front a whole step at a time,
  // counted from where the context starts; the last one drops all of it.
  const size_t context_levels = ContextLevels(prompt);
  const size_t drop_chars =
      std::min(level, context_levels) * kContextDropStepChars;
  size_t cut = context_begin, dropped = 0;
  while (cut < context_end && dropped < drop_chars) {
    const unsigned char lead = static_cast<unsigned char>(prompt[cut]);
    cut += lead < 0x80 ? 1 : lead < 0xE0 ? 2 : lead < 0xF0 ? 3 : 4;
    ++dropped;
  }
  cut = std::min(cut, context_end);
  shortened->erase(context_begin, cut - context_begin);
  if (level <= context_levels) {
    return true;
  }
  // The levels after leave out the conditions, whole, one more each level,
  // in kConditionDropOrder (those the prompt has).
  size_t conditions = level - context_levels;
  for (const unsigned char kind : kConditionDropOrder) {
    if (conditions == 0) {
      break;
    }
    // Conditions come before the reading (U+EE00).
    for (size_t i = 0; i < shortened->size(); ++i) {
      if (!IsMarkerAt(*shortened, i)) {
        continue;
      }
      const unsigned char mark = static_cast<unsigned char>((*shortened)[i + 2]);
      if (mark == 0x80) {
        break;
      }
      if (mark == kind) {
        const size_t end = NextMarker(*shortened, i + 3);
        shortened->erase(i, end - i);
        --conditions;
        break;
      }
    }
  }
  return conditions == 0;
}

LlamaVerifier::PromptCut LlamaVerifier::CutAtLevel(std::string_view prompt,
                                                   const size_t level) {
  const size_t context_levels = ContextLevels(prompt);
  PromptCut cut;
  cut.context_steps = std::min(level, context_levels);
  cut.conditions = level > context_levels ? level - context_levels : 0;
  return cut;
}

bool LlamaVerifier::TokenizeToFit(std::string_view prompt,
                                  const size_t reserved,
                                  std::vector<int32_t>* tokens, PromptCut* cut,
                                  std::string* error) const {
  const size_t window = static_cast<size_t>(options_.context_size);
  return FitPrompt(
      prompt, reserved > window ? 0 : window - reserved,
      [this](std::string_view text, std::vector<int32_t>* out) {
        return Tokenize(text, true, out) && !out->empty();
      },
      tokens, error, cut);
}

bool LlamaVerifier::FitPrompt(
    std::string_view prompt, const size_t budget,
    const std::function<bool(std::string_view, std::vector<int32_t>*)>&
        tokenize,
    std::vector<int32_t>* tokens, std::string* error, PromptCut* cut) {
  if (cut != nullptr) {
    *cut = PromptCut();
  }
  std::string shortened;
  bool failed = false;
  // Whether the prompt at `level` fits; its tokens in `out`.
  const auto fits = [&](size_t level, std::vector<int32_t>* out) {
    ShortenPrompt(prompt, level, &shortened);
    if (!tokenize(shortened, out)) {
      failed = true;
      return false;
    }
    return out->size() <= budget;
  };
  // Most prompts fit as they are.
  if (fits(0, tokens)) {
    return true;
  }
  if (failed) {
    *error = "verifier_tokenize_failed";
    return false;
  }
  const size_t last = PromptLevels(prompt);
  std::vector<int32_t> candidate;
  if (last == 0 || !fits(last, &candidate)) {
    // The reading and the sentence alone are over.
    *error = "verifier_too_long";
    return false;
  }
  // The fewest levels that fit (shorter at each level), searched in halves.
  // The levels are fixed steps from the start of the context, so a prompt
  // that grows at the reading keeps the same front from key to key, and what
  // was evaluated is used again; a level more is needed only every step's
  // worth of tokens.
  *tokens = candidate;
  size_t low = 0, high = last;  // `low` is over, `high` fits.
  while (high - low > 1) {
    const size_t middle = low + (high - low) / 2;
    if (fits(middle, &candidate)) {
      high = middle;
      *tokens = candidate;
    } else {
      low = middle;
    }
  }
  if (failed) {
    *error = "verifier_tokenize_failed";
    return false;
  }
  if (cut != nullptr) {
    *cut = CutAtLevel(prompt, high);
  }
  return true;
}

// The CPU verifier normally keeps the most recent prefix across calls.
// An isolated CPU check must not seed unrelated later checks
// with the new batch's rounding. Keep the ordinary prefix in memory only
// for this synchronous comparison, including exits on cancellation.
class LlamaVerifier::ScopedComparison final {
 public:
  ScopedComparison(LlamaVerifier& verifier, bool isolate) : v_(verifier) {
    if (!isolate || v_.on_gpu_ || !v_.options_.reuse_prefix) return;
    ready_ = false;
    if (!v_.evaluated_.empty()) {
      const size_t size = llama_state_seq_get_size(v_.context_, 0);
      if (!size) return;
      state_.resize(size);
      if (llama_state_seq_get_data(v_.context_, state_.data(), size, 0) != size)
        return;
    }
    tokens_.swap(v_.evaluated_);
    rows_.swap(v_.rows_);
    active_ = true;
    ready_ = true;
  }

  bool ready() const { return ready_; }

  // An isolated comparison can follow a check of the same reading.
  // Require an exact match through the boundary before the first word.
  // Reuse only the prompt, never logits for the proposed words.
  bool ReusePrompt(std::string_view prompt) {
    if (!active_ || tokens_.empty()) return false;
    std::vector<int32_t> ids;
    if (!v_.Tokenize(prompt, true, &ids) || ids.size() < 2 ||
        ids.size() >= tokens_.size() ||
        !std::equal(ids.begin(), ids.end(), tokens_.begin()) ||
        !rows_[ids.size() - 2].logprobs.empty() ||
        rows_[ids.size() - 1].logprobs.empty())
      return false;
    ids.pop_back();
    v_.evaluated_ = std::move(ids);
    v_.rows_.resize(v_.evaluated_.size());
    return true;
  }

  // Decode a fresh marker when an exact prompt is unavailable.
  bool PrepareMarker(std::string_view prompt, std::string* error) {
    constexpr std::string_view marker = "\xEE\xB8\x82";
    if (!active_ || !prompt.starts_with(marker)) return true;
    std::vector<int32_t> ids;
    if (!v_.Tokenize(marker, true, &ids) || ids.empty()) return true;
    LlamaVerifierStats setup;
    return v_.Extend(ids, ids.size() - 1, setup, error);
  }

  ~ScopedComparison() {
    if (!active_) return;
    v_.evaluated_.clear();
    v_.rows_.clear();
    if (state_.empty() ||
        llama_state_seq_set_data(v_.context_, state_.data(), state_.size(),
                                 0) != state_.size()) {
      llama_memory_clear(llama_get_memory(v_.context_), true);
      return;
    }
    tokens_.swap(v_.evaluated_);
    rows_.swap(v_.rows_);
  }

  ScopedComparison(const ScopedComparison&) = delete;
  ScopedComparison& operator=(const ScopedComparison&) = delete;

 private:
  LlamaVerifier& v_;
  bool active_ = false;
  bool ready_ = true;
  std::vector<uint8_t> state_;
  std::vector<int32_t> tokens_;
  std::vector<Row> rows_;
};

bool LlamaVerifier::Verify(std::string_view prompt, std::string_view target,
                           std::vector<::mozc::zenz::ZenzTokenInfo>* tokens,
                           LlamaVerifierStats* stats, std::string* error,
                           Check check, uint32_t branch_id,
                           std::string_view alternative) {
  const bool stable_prefix = check == Check::kIsolated;
  tokens->clear();
  const auto fail = [&] {
    BeginConversion(0);
    return false;
  };
  if (branch_id_ && branch_id_ != branch_id) BeginConversion(0);
  if (context_ == nullptr) {
    *error = "verifier_not_loaded";
    return fail();
  }
  std::vector<int32_t> prompt_tokens, target_tokens;
  if (!Tokenize(target, false, &target_tokens)) {
    *error = "verifier_tokenize_failed";
    return fail();
  }
  // The answer carries one row per sentence token and one for the end.
  if (target_tokens.size() + 1 > ::mozc::zenz::kMaxZenzTokenInfoTokens) {
    *error = "verifier_too_long";
    return fail();
  }
  // The text before the reading gives way to the sentence: it is shortened
  // from its start until the prompt and the sentence fit in the window.
  PromptCut cut;
  if (!TokenizeToFit(prompt, target_tokens.size(), &prompt_tokens, &cut,
                     error)) {
    return fail();
  }
  std::vector<int32_t> all = prompt_tokens;
  all.insert(all.end(), target_tokens.begin(), target_tokens.end());
  // Rows needed: the logits after the last prompt token and after every
  // sentence token.
  const size_t first_row = prompt_tokens.size() - 1;
  const auto began = std::chrono::steady_clock::now();
  LlamaVerifierStats work;
  // Isolate the first short check in both directions. Even the shared
  // marker can retain rounding from a different CPU batch at startup.
  ScopedComparison comparison(*this, stable_prefix);
  if (!comparison.PrepareMarker(prompt, error)) return fail();
  // Only the initial Space batch benefits from higher parallelism.
  // Restore the normal setting even when the peer cancels the decode.
  const bool wide = check == Check::kInitialSpace && !on_gpu_ &&
                    options_.initial_batch_threads > options_.cpu.batch;
  if (wide)
    llama_set_n_threads(context_, options_.cpu.single,
                        options_.initial_batch_threads);
  if (branch_id_ && (cut.context_steps || cut.conditions || prompt.empty()))
    BeginConversion(0);
  if (check != Check::kRegular) alternative = {};
  const bool success = Extend(all, first_row, work, error, alternative);
  if (success && branch_id_) prompt_size_ = prompt_tokens.size();
  if (wide)
    llama_set_n_threads(context_, options_.cpu.single, options_.cpu.batch);
  if (!success) return fail();
  if (stable_prefix && !on_gpu_ && comparison.ready()) work.reused_tokens = 0;
  const auto decoded = std::chrono::steady_clock::now();

  tokens->resize(target_tokens.size() + 1);
  for (size_t i = 0; i < target_tokens.size(); ++i) {
    Describe(&rows_[first_row + i], target_tokens[i], &(*tokens)[i]);
  }
  const float* last = rows_.back().logprobs.data();
  const int32_t end = *std::max_element(
      end_tokens_.begin(), end_tokens_.end(),
      [last](int32_t a, int32_t b) { return last[a] < last[b]; });
  Describe(&rows_.back(), end, &tokens->back());
  tokens->back().bytes.clear();

  if (stats != nullptr) {
    *stats = work;
    stats->prompt_tokens = static_cast<int>(prompt_tokens.size());
    stats->target_tokens = static_cast<int>(target_tokens.size());
    stats->gpu = on_gpu_;
    stats->context_steps_dropped = static_cast<int>(cut.context_steps);
    stats->conditions_dropped = static_cast<int>(cut.conditions);
    stats->decode_usec =
        std::chrono::duration_cast<std::chrono::microseconds>(decoded - began)
            .count();
  }
  return true;
}

namespace {

// The answer's figures for what of the prompt gave way to fit the window
// (zenz_wire_protocol.h): context steps trimmed, conditions left out.
std::string PromptCutStats(const LlamaVerifierStats& stats) {
  return " context_steps_dropped=" +
         std::to_string(stats.context_steps_dropped) +
         " conditions_dropped=" + std::to_string(stats.conditions_dropped);
}

// Whether the client closed the connection: it gave up on the request (a
// newer check replaced it).
bool PeerClosed(int fd) {
  if (fd < 0) {
    return false;
  }
  pollfd descriptor = {};
  descriptor.fd = fd;
  descriptor.events = POLLIN;
  int result = 0;
  do {
    result = ::poll(&descriptor, 1, 0);
  } while (result < 0 && errno == EINTR);
  if (result <= 0) {
    return false;
  }
  if ((descriptor.revents & (POLLHUP | POLLERR | POLLNVAL)) != 0) {
    return true;
  }
  char byte = 0;
  ssize_t read = 0;
  do {
    read = ::recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT);
  } while (read < 0 && errno == EINTR);
  return read == 0;
}

// ggml asks its first CPU worker after each operation. Poll the socket on
// the first callback and then at intervals, retaining a detected disconnect.
// Each synchronous inference owns its check. Check boundaries directly.
auto PollPeerAtIntervals(int fd, std::chrono::microseconds interval) {
  return [fd, interval, next = std::chrono::steady_clock::time_point(),
          closed = false]() mutable {
    if (closed) return true;
    const auto now = std::chrono::steady_clock::now();
    if (now < next) return false;
    next = now + interval;
    closed = PeerClosed(fd);
    return closed;
  };
}

class ScopedStopOnPeerClose final {
 public:
  ScopedStopOnPeerClose(LlamaVerifier& verifier, int fd)
      : verifier_(verifier) {
    verifier_.SetStop(PollPeerAtIntervals(fd, std::chrono::microseconds(500)));
  }
  ~ScopedStopOnPeerClose() { verifier_.SetStop(nullptr); }

  ScopedStopOnPeerClose(const ScopedStopOnPeerClose&) = delete;
  ScopedStopOnPeerClose& operator=(const ScopedStopOnPeerClose&) = delete;

 private:
  LlamaVerifier& verifier_;
};

}  // namespace

constexpr double kMinSupport = 3.5;

namespace {

struct LeadPolicy {
  double minimum;
  bool isolate_compound = false;
};

LeadPolicy ReviewPolicy(std::string_view before, std::string_view after,
                        bool strict, double margin) {
  const auto a = Util::Utf8ToUtf32(before);
  const auto b = Util::Utf8ToUtf32(after);
  auto [x, y] = std::mismatch(a.begin(), a.end(), b.begin(), b.end());
  auto left = a.end();
  auto right = b.end();
  while (left != x && right != y && left[-1] == right[-1]) {
    --left;
    --right;
  }
  const auto kanji = [](char32_t c) {
    return Util::GetScriptType(c) == Util::KANJI;
  };
  const auto kana = [](char32_t c) {
    const auto type = Util::GetScriptType(c);
    return type == Util::HIRAGANA || type == Util::KATAKANA || c == U'ー';
  };
  // Preserve established kana spellings when the alternative forms a
  // compound, including a kanji shared with the unchanged suffix. Require
  // independent support for close alternatives, or strong evidence to
  // restore an earlier spelling on the combined-score path.
  const bool compound = x != left && y != right && b.end() - y >= 2 &&
                        kanji(*y) && kanji(y[1]) && std::all_of(x, left, kana);
  // Replacing a kanji word while also rewriting a later kanji as kana
  // risks undoing a separate correction. Do not let a small combined
  // lead decide both changes together.
  const bool mixed = left - x >= 2 && right - y >= 2 && kanji(*x) &&
                     kanji(*y) && kanji(left[-1]) && kana(right[-1]);
  if (compound || mixed) {
    if (strict) return {std::log(3.0)};
    if (margin < std::log(1000.0)) return {0};
  }
  // A frequency advantage alone is weak evidence for replacing an
  // entire kanji compound. Limit how much contrary context the earlier
  // dictionary path can override, discounting the admission threshold.
  const bool whole_word =
      (x == a.begin() || !kanji(x[-1])) && (left == a.end() || !kanji(*left));
  if (!strict && whole_word && left - x >= 2 && right - y >= 2 &&
      std::all_of(x, left, kanji) && std::all_of(y, right, kanji)) {
    return {-std::max(std::log(5.0), 0.4 * (margin - kMinSupport)), true};
  }
  if (!strict) return {-0.7 * margin};
  if (margin >= std::log(100.0) || x == a.end() || y == b.end() ||
      Util::GetScriptType(*x) != Util::HIRAGANA || !kanji(*y))
    return {0};
  const auto end = std::find_if_not(y, b.end(), kanji);
  return {end != b.end() && Util::GetScriptType(*end) == Util::HIRAGANA
              ? std::log(2.0)
              : 0};
}

}  // namespace

double internal::RequiredLead(std::string_view before, std::string_view after,
                              bool strict, double margin) {
  return ReviewPolicy(before, after, strict, margin).minimum;
}

size_t internal::SelectHomophone(const std::vector<std::string>& words,
                                 const std::vector<ContextScore>& scores) {
  if (words.size() < 2 || words.size() > zenz::kMaxHomophones ||
      scores.size() != words.size())
    return 0;
  size_t best = 0;
  bool tied = false;
  for (size_t i = 0; i < scores.size(); ++i) {
    if (!std::isfinite(scores[i].gain) ||
        !std::isfinite(scores[i].with_context))
      return 0;
    if (i == 0) continue;
    if (scores[i].gain > scores[best].gain) {
      best = i;
      tied = false;
    } else if (scores[i].gain == scores[best].gain) {
      tied = true;
    }
  }
  const double margin = scores[best].gain - scores[0].gain;
  if (tied || !std::isfinite(margin) || margin < 1.5) return 0;
  const auto form = zenz::HomophoneForm::Parse(words.front());
  if (!form) return 0;
  if (!form->IsKanjiPair()) {
    // A rare spelling in isolation can have a large gain even if context
    // still favors the original. Also require separation from the runner-up.
    double runner_up = scores[0].gain;
    for (size_t i = 1; i < words.size(); ++i) {
      if (zenz::HomophoneForm::Parse(words[i]) != form) return 0;
      if (i != best) runner_up = std::max(runner_up, scores[i].gain);
    }
    const double lead = scores[best].gain - runner_up;
    const double loss = scores[0].with_context - scores[best].with_context;
    if (!std::isfinite(lead) || lead < std::log(2.0) || !std::isfinite(loss) ||
        loss >= 2)
      return 0;
    return best;
  }
  if (zenz::HomophoneForm::Parse(words[best]) != form) return best;
  // An unusually low standalone score can inflate gain when the first
  // kanji is unchanged. A rejected winner must never unlock a runner-up.
  const auto supported = [&](size_t i) {
    return Util::Utf8SubString(words[0], 0, 1) !=
               Util::Utf8SubString(words[i], 0, 1) ||
           scores[i].with_context > scores[0].with_context;
  };
  if (!supported(best)) return 0;

  // Only close competitors ranked earlier by the dictionary can displace
  // the gain winner. Compare differences to retain the small rank bonus.
  size_t selected = best;
  double lead = 0;
  for (size_t i = 1; i < best; ++i) {
    const double gap = scores[best].gain - scores[i].gain;
    if (gap > 1 || scores[i].gain - scores[0].gain < 1.5 ||
        zenz::HomophoneForm::Parse(words[i]) != form || !supported(i))
      continue;
    const double delta =
        0.5 * (scores[i].with_context - scores[best].with_context) - gap +
        (best - i) / 16.0;
    if (!std::isfinite(delta)) return 0;
    if (delta > lead) {
      selected = i;
      lead = delta;
    } else if (delta == lead) {
      selected = best;
    }
  }
  return lead >= 1.25 ? selected : best;
}

namespace {

// If the first changed character copies a two-kanji sequence from
// the left context, require independent support after its last occurrence.
// A different topic can use a homophone of the preceding technical term.
std::optional<std::string> AfterEcho(std::string_view context,
                                     std::string_view before,
                                     std::string_view after) {
  if (context.empty()) return std::nullopt;
  const auto a = Util::Utf8ToUtf32(before);
  const auto b = Util::Utf8ToUtf32(after);
  const size_t first =
      std::mismatch(a.begin(), a.end(), b.begin(), b.end()).second - b.begin();
  size_t last = std::string_view::npos;
  for (size_t i = first ? first - 1 : 0; i <= first && i + 1 < b.size(); ++i) {
    if (Util::GetScriptType(b[i]) != Util::KANJI ||
        Util::GetScriptType(b[i + 1]) != Util::KANJI)
      continue;
    const auto pair = Util::Utf32ToUtf8(std::u32string_view(b).substr(i, 2));
    const size_t match = context.rfind(pair);
    if (match != context.npos &&
        (last == context.npos || match + pair.size() > last))
      last = match + pair.size();
  }
  if (last == context.npos) return std::nullopt;
  return std::string(context.substr(last));
}

// The retained dictionary path may change only a whole kanji word
// immediately before the same digit sequence and suffix.
bool SameQuantity(std::string_view before, std::string_view after) {
  const auto a = Util::Utf8ToUtf32(before);
  const auto b = Util::Utf8ToUtf32(after);
  if (a.size() != b.size()) return false;
  auto [x, y] = std::mismatch(a.begin(), a.end(), b.begin());
  const auto kanji = [](char32_t c) {
    return Util::GetScriptType(c) == Util::KANJI;
  };
  if (x != a.begin() && kanji(x[-1])) return false;
  const auto end = std::find_if_not(x, a.end(), kanji);
  const auto other = y + (end - x);
  const auto numeric = [](char32_t c) {
    return zenz::kReviewNumberChars.find(c) != std::u32string_view::npos;
  };
  if (std::any_of(x, end, numeric) || std::any_of(y, other, numeric))
    return false;
  return end - x >= 2 && end != a.end() && *end >= U'0' && *end <= U'9' &&
         std::all_of(y, other, kanji) && std::equal(end, a.end(), other);
}

// Use only the already sanitized left context, never the user's profile,
// style, topic or settings. Compare complete sentences under the same prompt.
PosixZenzResponse CompareSentences(const PosixZenzRequest& request,
                                   const BatchScore& score,
                                   LlamaVerifier& verifier) {
  PosixZenzResponse result;
  std::vector<std::string> choices;
  std::string_view rest = request.verify_target;
  if (rest.empty()) return result;
  const char mode = rest.front();
  const bool two_words = mode == 'G';
  const bool joint = mode == 'E';
  const bool mixed = joint || (mode >= '2' && mode <= '9');
  const bool confirmed = mode == 'A';
  const bool retained = mode == 'D';
  const bool replayed = mode == 'F';
  if (!two_words && !replayed && !mixed && !confirmed && !retained &&
      mode != 'B' && mode != 'C')
    return result;
  rest.remove_prefix(1);
  size_t strict = mixed && !joint ? static_cast<size_t>(mode - '0') : 0;
  size_t ordinary = 0;
  size_t single = 0;
  if (joint) {
    if (rest.size() < 3 || rest[0] < '1' || rest[0] > '9' ||
        rest[1] <= rest[0] || rest[1] > '9' || rest[2] < rest[0] ||
        rest[2] >= rest[1])
      return result;
    strict = rest[0] - '0';
    ordinary = rest[1] - '0';
    single = rest[2] - '0';
    rest.remove_prefix(3);
  }
  for (;;) {
    const auto pos = rest.find('\0');
    if (rest.empty() || pos == 0 || choices.size() >= zenz::kMaxRerankChoices)
      return result;
    choices.emplace_back(rest.substr(0, pos));
    if (pos == rest.npos) break;
    rest.remove_prefix(pos + 1);
  }
  if (retained &&
      (choices.size() != 2 || !SameQuantity(choices[0], choices[1])))
    return result;
  if (two_words && choices.size() != 3) return result;
  if (joint && ordinary >= choices.size()) return result;
  if (((confirmed || replayed) && choices.size() != 2) || choices.size() < 2 ||
      strict >= choices.size())
    return result;
  const auto stop = [fd = request.peer_fd] { return PeerClosed(fd); };
  if (stop()) return result;
  size_t begin, end;
  ContextChars(request.prompt, &begin, &end);
  const auto context =
      std::string_view(request.prompt).substr(begin, end - begin);
  if (two_words && context.empty()) return result;
  constexpr std::chrono::microseconds kReviewInterval{100};
  const auto scores = score(
      context, choices, PollPeerAtIntervals(request.peer_fd, kReviewInterval),
      request.rerank_budget_msec);
  if (stop() || scores.size() != choices.size() ||
      !std::all_of(scores.begin(), scores.end(),
                   [](double v) { return std::isfinite(v); }))
    return result;
  // Keep the original winner if it qualified for verification. Otherwise
  // a joint revision can compete even when one of its edits alone narrowly
  // wins the language-model vote. Verify only one challenger per request.
  const auto boundary = two_words ? scores.begin() + 2
                        : joint   ? scores.begin() + ordinary
                                  : scores.end();
  auto winner = std::max_element(scores.begin(), boundary);
  // Require independent support for the first substitution as well.
  if (joint && *winner - scores.front() < kMinSupport &&
      scores[single] - scores.front() >= std::log(2.0)) {
    const auto extra = std::max_element(boundary, scores.end());
    if (*extra >= *winner - std::log(2.0)) winner = extra;
  }
  // Preserve an already qualified full restoration. The extra path
  // needs positive local evidence on both words and a positive contextual
  // lead over both existing paths.
  if (two_words && *winner - scores.front() < kMinSupport &&
      scores[2] > *winner)
    winner = scores.begin() + 2;
  const size_t best = winner - scores.begin();
  const bool combined_edit = joint && best >= ordinary;
  const double margin = scores[best] - scores.front();
  // Ambiguous changes keep the checked conversion without a second decode.
  size_t selected = 0;
  if (!std::isfinite(margin)) return result;
  double minimum = confirmed ? std::log(2.0) : kMinSupport;
  // A runner-up on the original path needs 20:1 contextual support
  // and a positive combined lead. Never bypass the independent recheck.
  // A single, locally close stem with exact dictionary replay needs
  // 5:1 contextual support plus the usual full-sentence comparison.
  if (replayed) minimum = std::log(5.0);
  if (retained) minimum = std::log(20.0);
  if (combined_edit) minimum = std::log(2.0);
  if (two_words && best == 2) minimum = 0;
  if (margin >= minimum) {
    if (auto tail = AfterEcho(context, choices.front(), choices[best])) {
      const auto local =
          score(*tail, {choices.front(), choices[best]},
                PollPeerAtIntervals(request.peer_fd, kReviewInterval),
                request.rerank_budget_msec);
      if (stop() || local.size() != 2 || !std::isfinite(local[1] - local[0]))
        return result;
      if (local[1] - local[0] < minimum ||
          (two_words && best == 2 && local[1] <= local[0])) {
        result.status = zenz::kZenzWireStatusOk;
        result.value.assign(1, 0);
        return result;
      }
    }
    if (confirmed) {
      result.status = zenz::kZenzWireStatusOk;
      result.value.assign(1, 1);
      return result;
    }
    // A strict comparison needs a stable sign. Replacing a whole kanji
    // compound also needs a stable margin, including the first batch.
    const bool require_both = mode == 'B' || (mixed && best >= strict);
    auto policy = two_words && best == 2 ? LeadPolicy{0}
                  : retained ? LeadPolicy{-0.7 * margin, true}
                             : ReviewPolicy(choices.front(), choices[best],
                                            require_both, margin);
    if (combined_edit) policy.minimum = std::max(policy.minimum, std::log(2.0));
    // Quantized CPU scores can move across the decision boundary when
    // the prompt is split into different batches. Recheck close calls
    // in the original layout, without repeating the other model's vote.
    const bool original_shared_head =
        policy.isolate_compound && mode == 'C' && !context.empty() &&
        Util::Utf8SubString(choices.front(), 0, 1) !=
            Util::Utf8SubString(choices[best], 0, 1);
    for (bool allow_reuse : {true, false}) {
      LlamaVerifier::ScopedComparison comparison(
          verifier,
          mode == 'B' || (joint && strict == 1) || policy.isolate_compound);
      if (!comparison.ready()) return result;
      const bool shared_prompt =
          allow_reuse && comparison.ReusePrompt(request.prompt);
#if defined(TITIQ_VERIFY_INSTANCE)
      if (shared_prompt) result.debug = "reused_prompt";
#endif
      if (policy.isolate_compound && !shared_prompt) {
        std::string error;
        if (!comparison.PrepareMarker(request.prompt, &error)) return result;
      }
      // A better first word alone cannot justify rewriting a later
      // compound. Score that same first word with the old compound too.
      const size_t indices[] = {0, best, single};
      double totals[3] = {};
      for (size_t i = 0; i < (combined_edit ? 3 : 2); ++i) {
        if (stop()) return result;
        LlamaVerifierStats stats;
        std::string error;
        std::vector<zenz::ZenzTokenInfo> tokens;
        // Preserve the initial Space thread budget for compound comparisons.
        // Subsequent choices share their prefix at the ordinary width.
        const auto check = i == 0 && policy.isolate_compound
                               ? LlamaVerifier::Check::kInitialSpace
                               : LlamaVerifier::Check::kRegular;
        if (!verifier.Verify(request.prompt, choices[indices[i]], &tokens,
                             &stats, &error, check, request.branch_id) ||
            tokens.empty() || stats.context_steps_dropped ||
            stats.conditions_dropped)
          return result;
#if defined(TITIQ_VERIFY_INSTANCE)
        if (stats.branch_saved) {
          std::fprintf(stderr, "zenz_rerank_branch_saved=%d full=%d\n",
                       stats.branch_saved, stats.scoring_rows == 0);
        }
#endif
        for (const auto& token : tokens) totals[i] += token.logprob;
        if (!std::isfinite(totals[i])) return result;
      }
      const double lead = totals[1] - totals[0];
      const double joint_lead = totals[1] - totals[2];
      const double guard = std::log(2.0);
      if (shared_prompt && !original_shared_head &&
          (std::abs(lead - policy.minimum) <= guard ||
           (combined_edit && std::abs(joint_lead - std::log(2.0)) <= guard))) {
#if defined(TITIQ_VERIFY_INSTANCE)
        result.debug = "reused_prompt rechecked";
#endif
        continue;
      }
      if (lead > policy.minimum &&
          (!combined_edit || joint_lead > std::log(2.0)))
        selected = best;
      break;
    }
  }
  result.status = zenz::kZenzWireStatusOk;
  result.value.assign(1, static_cast<char>(selected));
  return result;
}

struct HomophoneDecision {
  size_t index = 0;
  uint8_t lower_mask = 0;
};

// An ordinary correction can end on any of the original alternatives.
// Require the selected word itself (including after dictionary tie-breaking)
// to lead every competitor on gain, and beat that baseline in context.
HomophoneDecision CompareHomophones(const std::vector<std::string>& words,
                                    const std::vector<ContextScore>& scores) {
  static_assert(zenz::kMaxHomophones <= 8);
  const size_t index = internal::SelectHomophone(words, scores);
  if (!index) return {};
  HomophoneDecision result{index};
  if (zenz::HomophoneForm::Parse(words[index]) !=
      zenz::HomophoneForm::Parse(words.front()))
    return result;
  uint8_t mask = 0;
  for (size_t i = 0; i < scores.size(); ++i) {
    if (i == index) continue;
    const double lead = scores[index].gain - scores[i].gain;
    if (!std::isfinite(lead) || lead < std::log(2.0)) return result;
    if (scores[index].with_context > scores[i].with_context) mask |= 1u << i;
  }
  result.lower_mask = mask;
  return result;
}

// Remember only positions and a process-keyed tag, never a
// second copy of the prompt or the candidates. Lengths delimit raw bytes,
// including the prompt boundary and every candidate in dictionary order.
struct LastComparison {
  HomophoneDecision decision;
#if defined(__APPLE__)
  using Tag = std::array<unsigned char, CC_SHA256_DIGEST_LENGTH>;
  Tag tag{};

  void Identify(const PosixZenzRequest& request) {
    static const Tag key = [] {
      Tag random;
      arc4random_buf(random.data(), random.size());
      return random;
    }();
    CCHmacContext context;
    CCHmacInit(&context, kCCHmacAlgSHA256, key.data(), key.size());
    const auto add = [&](std::string_view text) {
      const size_t size = text.size();
      CCHmacUpdate(&context, &size, sizeof(size));
      CCHmacUpdate(&context, text.data(), size);
    };
    add(request.prompt);
    const size_t count = request.homophones.size();
    CCHmacUpdate(&context, &count, sizeof(count));
    for (const auto& word : request.homophones) add(word);
    CCHmacFinal(&context, tag.data());
  }

  bool Matches(const LastComparison& other) const {
    return timingsafe_bcmp(tag.data(), other.tag.data(), tag.size()) == 0;
  }
#else
  void Identify(const PosixZenzRequest&) {}
  bool Matches(const LastComparison&) const { return false; }
#endif
};

// The serialized backend owns the future across calls. Missing a deadline
// never destroys a live async future on the ordinary verification path.
// Only shutdown joins an outstanding task. No peer or request is borrowed.
class ContextComparison {
 public:
  using Clock = std::chrono::steady_clock;

  LastComparison last;  // Accessed only by the serialized backend.

  bool Busy() {
    if (!work_.valid()) return false;
    if (work_.wait_for(Clock::duration::zero()) != std::future_status::ready)
      return true;
    work_ = {};  // Discard an expired result.
    return false;
  }

  bool Start(const ContextBatchScore& score, const PosixZenzRequest& request) {
    size_t begin, end;
    if (!ContextChars(request.prompt, &begin, &end) || Busy()) return false;
    cancel_.store(false);
    deadline_ = Clock::now() + std::chrono::milliseconds(std::min<uint32_t>(
                                   12, request.timeout_msec));
    try {
      work_ = std::async(
          std::launch::async,
          [this, score, context = request.prompt.substr(begin, end - begin),
           words = request.homophones]() mutable {
            // Release text before marking the task ready, including on errors.
            return Compare(score, std::move(context), std::move(words));
          });
      return true;
    } catch (...) {
      return false;
    }
  }

  void Cancel() { cancel_.store(true); }

  HomophoneDecision Take() {
    const auto until =
        std::min(deadline_, Clock::now() + std::chrono::microseconds(500));
    if (work_.wait_until(until) != std::future_status::ready) {
      Cancel();
      return {};
    }
    try {
      return work_.get();
    } catch (...) {
      return {};
    }
  }

 private:
  HomophoneDecision Compare(const ContextBatchScore& score, std::string context,
                            std::vector<std::string> words) const {
    const auto stop = [this] {
      return cancel_.load() || Clock::now() >= deadline_;
    };
    if (stop()) return {};
    const auto scores = score(context, words, stop);
    if (stop()) return {};
    const auto decision = CompareHomophones(words, scores);
    return stop() ? HomophoneDecision{} : decision;
  }

  std::atomic<bool> cancel_{false};
  Clock::time_point deadline_;
  // Destroy first: the worker reads the cancellation flag and deadline.
  std::future<HomophoneDecision> work_;
};

}  // namespace

PosixZenzBackend CreateLlamaVerifyBackend(
    std::shared_ptr<LlamaVerifier> verifier,
    std::chrono::steady_clock::duration load_retry_interval, BatchScore rerank,
    std::function<bool()> rerank_ready, ContextBatchScore context_gains) {
  struct LoadFailure {
    std::optional<std::chrono::steady_clock::time_point> at;
    std::string error;
  };
  auto failure = std::make_shared<LoadFailure>();
  return [verifier, load_retry_interval, failure, rerank = std::move(rerank),
          ready = std::move(rerank_ready), gains = std::move(context_gains),
          comparison = std::make_shared<ContextComparison>()](
             const PosixZenzRequest& request) -> PosixZenzResponse {
    PosixZenzResponse response;
    response.status = ::mozc::zenz::kZenzWireStatusError;
    // Consume on every call, including failures and unrelated checks.
    const auto previous = std::exchange(comparison->last, LastComparison{});
    const bool loaded = verifier->loaded();
    std::string error;
    if (!loaded) {
      const auto now = std::chrono::steady_clock::now();
      if (failure->at.has_value() &&
          now - *failure->at < load_retry_interval) {
        response.debug = failure->error;
        return response;
      }
      if (!verifier->Load(&error)) {
        failure->at = now;
        failure->error = error;
        response.debug = error;
        return response;
      }
      failure->at.reset();
    }
    // Only sentence checks are asked of this scorer.
    if (!request.verify) {
      response.debug = "unsupported_request";
      return response;
    }
    // A client that gave up is not answered: a newer request waits.
    ScopedStopOnPeerClose stop_on_close(*verifier, request.peer_fd);
    const uint32_t branch_id =
        request.prepare_rerank ? NextBranchId() : request.branch_id;
    if (request.prepare_rerank) verifier->BeginConversion(branch_id);
    if (request.rerank) {
      if (rerank && (!ready || ready()) && !comparison->Busy()) {
        response = CompareSentences(request, rerank, *verifier);
      }
      verifier->BeginConversion(0);
      return response;
    }
    LlamaVerifierStats stats;
    std::vector<::mozc::zenz::ZenzTokenInfo> tokens;
    using Check = LlamaVerifier::Check;
    Check check = Check::kRegular;
    if (rerank && request.stable_prefix)
      check = Check::kIsolated;
    else if (rerank && request.initial_space_batch)
      check = Check::kInitialSpace;
    const bool eligible = request.prepare_rerank &&
                          request.homophones.size() >= 2 &&
                          request.homophones.size() <= zenz::kMaxHomophones &&
                          request.homophones.front() == request.verify_target &&
                          rerank && gains && (!ready || ready());
    LastComparison current;
    const bool cacheable =
        eligible && verifier->reuses_gpu_prefix() && request.timeout_msec > 0;
    if (cacheable) current.Identify(request);
    const bool matched = cacheable && loaded && previous.decision.index &&
                         current.Matches(previous);
    const bool comparing =
        eligible && !matched && comparison->Start(gains, request);
    if (!verifier->Verify(request.prompt, request.verify_target, &tokens,
                          &stats, &error, check, branch_id,
                          request.verify_alternative)) {
      if (comparing) comparison->Cancel();
      response.debug = error;
      return response;
    }
    if (!request.homophones.empty()) {
      if (stats.context_steps_dropped || stats.conditions_dropped ||
          PeerClosed(request.peer_fd)) {
        if (comparing) comparison->Cancel();
      } else if (matched && stats.gpu &&
                 stats.reused_tokens ==
                     stats.prompt_tokens + stats.target_tokens) {
        current.decision = previous.decision;
      } else if (comparing) {
        current.decision = comparison->Take();
      }
      response.value.assign(1, static_cast<char>(current.decision.index));
      if (current.decision.lower_mask)
        response.value.push_back(
            static_cast<char>(current.decision.lower_mask));
    }
    response.token_info = ::mozc::zenz::EncodeZenzTokenInfo(tokens);
    if (response.token_info.empty()) {
      verifier->BeginConversion(0);
      response.debug = "verifier_encode_failed";
      return response;
    }
    response.status = ::mozc::zenz::kZenzWireStatusOk;
    response.debug = "verify prompt_tokens=" +
                     std::to_string(stats.prompt_tokens) +
                     " target_tokens=" + std::to_string(stats.target_tokens) +
                     " reused=" + std::to_string(stats.reused_tokens) +
                     " decode_us=" + std::to_string(stats.decode_usec) +
                     (stats.gpu ? " device=gpu" : " device=cpu") +
                     PromptCutStats(stats);
#if defined(TITIQ_VERIFY_INSTANCE)
    response.debug += " single=" + std::to_string(stats.settings.single) +
                      " batch=" + std::to_string(stats.settings.batch) +
                      " scoring=" + std::to_string(stats.settings.scoring) +
                      " rows=" + std::to_string(stats.scoring_rows) +
                      " parts=" + std::to_string(stats.scoring_parts) +
                      " scoring_us=" + std::to_string(stats.scoring_usec) +
                      " fallback=" + std::to_string(stats.fell_back) +
                      " failed_new=" + std::to_string(stats.failed_new_tokens);
    if (!request.homophones.empty()) {
      response.debug +=
          " homophones=" + std::to_string(request.homophones.size()) +
          " homophone_started=" + std::to_string(comparing) +
          " homophone_reused=" +
          std::to_string(matched && current.decision.index) +
          " homophone_index=" +
          std::to_string(static_cast<unsigned char>(response.value.front()));
    }
    if (stats.metal_padding)
      response.debug += " metal_padding=" + std::to_string(stats.metal_padding);
    if (stats.padding_retry) response.debug += " padding_retry=1";
    if (stats.batch_extra)
      response.debug += " batch_extra=" + std::to_string(stats.batch_extra);
    if (stats.branch_saved) {
      response.debug += " branch_saved=" + std::to_string(stats.branch_saved) +
                        " full=" + std::to_string(stats.scoring_rows == 0);
    }
#endif
    if (request.prepare_rerank && branch_id && stats.gpu &&
        !stats.conditions_dropped && !stats.context_steps_dropped)
      response.debug +=
          " branch_id=" + std::to_string(branch_id) + " batch_verify=1";
    if (rerank && (!ready || ready())) {
      response.debug += " rinna=1";
      if (cacheable && stats.gpu && current.decision.index &&
          !PeerClosed(request.peer_fd))
        comparison->last = current;
    }
    return response;
  };
}

}  // namespace zenz_scorer
}  // namespace mozc
