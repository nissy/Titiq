// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "zenz_scorer/rinna_scorer.h"

#include <Accelerate/Accelerate.h>
#include <CoreFoundation/CoreFoundation.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <future>
#include <iostream>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "llama.h"

namespace mozc::zenz_scorer {
namespace {

constexpr int kVocabSize = 32000;
constexpr int kCapacity = 512;
constexpr int kMaxCandidates = 16;
constexpr size_t kMaxBytes = 4096;

bool Compatible(const llama_model* model) {
  char arch[32];
  const llama_vocab* vocab = llama_model_get_vocab(model);
  return llama_model_meta_val_str(model, "general.architecture", arch,
                                  sizeof(arch)) == 4 &&
         std::string_view(arch, 4) == "gpt2" &&
         llama_model_ftype(model) == LLAMA_FTYPE_MOSTLY_Q8_0 &&
         llama_model_n_layer(model) == 6 && llama_model_n_embd(model) == 512 &&
         llama_model_n_head(model) == 8 &&
         llama_model_n_ctx_train(model) >= kCapacity &&
         llama_vocab_type(vocab) == LLAMA_VOCAB_TYPE_UGM &&
         llama_vocab_n_tokens(vocab) == kVocabSize &&
         llama_vocab_bos(vocab) == 1 && llama_vocab_eos(vocab) == 2;
}

// The exported Unigram GGUF lacks SentencePiece's nmt_nfkc normalization
// table. Normalize only the copy used for scoring, never the dictionary text.
std::string Normalize(std::string_view text) {
  if (text.empty() || text.size() > kMaxBytes ||
      text.find('\0') != std::string_view::npos) {
    return {};
  }
  CFStringRef source = CFStringCreateWithBytes(
      nullptr, reinterpret_cast<const UInt8*>(text.data()), text.size(),
      kCFStringEncodingUTF8, false);
  if (!source) return {};
  CFMutableStringRef normalized = CFStringCreateMutableCopy(nullptr, 0, source);
  CFRelease(source);
  if (!normalized) return {};
  CFStringNormalize(normalized, kCFStringNormalizationFormKC);
  char buffer[kMaxBytes + 1];
  const bool ok = CFStringGetCString(normalized, buffer, sizeof(buffer),
                                     kCFStringEncodingUTF8);
  CFRelease(normalized);
  if (!ok) return {};

  std::string result;
  bool gap = false;
  for (char ch : std::string_view(buffer)) {
    if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r') {
      gap = !result.empty();
    } else {
      if (gap) result.push_back(' ');
      gap = false;
      result.push_back(ch);
    }
  }
  return result;
}

using Tokens = std::vector<llama_token>;

Tokens Tokenize(const llama_vocab* vocab, std::string_view text) {
  const std::string normalized = Normalize(text);
  if (normalized.empty()) return {};
  Tokens tokens(kCapacity);
  const int n = llama_tokenize(vocab, normalized.data(), normalized.size(),
                               tokens.data(), kCapacity, /*add_special=*/false,
                               /*parse_special=*/false);
  if (n <= 0 || n > kCapacity) return {};
  tokens.resize(n);
  return tokens;
}

// Build one tree per request. A node belongs to all candidate sequences
// sharing its prefix. The last token needs a prediction but no decode.
class CandidateBatch {
 public:
  explicit CandidateBatch(llama_batch& batch) : batch_(batch) {
    batch_.n_tokens = 0;
  }

  bool Add(const Tokens& tokens, size_t begin, llama_seq_id sequence) {
    int parent = -1;
    for (size_t pos = 0; pos < tokens.size(); ++pos) {
      const llama_token token = tokens[pos];
      if (token < 0 || token >= kVocabSize) return false;
      if (pos >= begin) {
        batch_.logits[parent] = true;
        targets_[parent].push_back({sequence, token});
      }
      if (pos + 1 == tokens.size()) break;
      int row = parent + 1;
      while (row < batch_.n_tokens &&
             (parents_[row] != parent || batch_.token[row] != token)) {
        ++row;
      }
      if (row == batch_.n_tokens) {
        if (row == kCapacity) return false;
        ++batch_.n_tokens;
        parents_[row] = parent;
        batch_.token[row] = token;
        batch_.pos[row] = pos;
        batch_.n_seq_id[row] = 0;
        batch_.logits[row] = false;
      }
      batch_.seq_id[row][batch_.n_seq_id[row]++] = sequence;
      parent = row;
    }
    return true;
  }

  std::vector<double> Evaluate(llama_context* ctx, size_t count) const {
    llama_memory_clear(llama_get_memory(ctx), false);
    if (llama_decode(ctx, batch_) != 0) return {};
    std::vector<double> scores(count, 0);
    std::vector<float> weights(kVocabSize);
    for (int row = 0; row < batch_.n_tokens; ++row) {
      if (targets_[row].empty()) continue;
      const float* logits = llama_get_logits_ith(ctx, row);
      if (!logits) return {};
      // Normalize once per shared prediction, in the same precision as the
      // CPU calibration runs. Only the requested tokens need log scores.
      float maximum;
      vDSP_maxv(logits, 1, &maximum, kVocabSize);
      const float shift = -maximum;
      vDSP_vsadd(logits, 1, &shift, weights.data(), 1, kVocabSize);
      vvexpf(weights.data(), weights.data(), &kVocabSize);
      float sum;
      vDSP_sve(weights.data(), 1, &sum, kVocabSize);
      const double log_z = maximum + std::log(static_cast<double>(sum));
      for (const auto& [seq, token] : targets_[row]) {
        scores[seq] += logits[token] - log_z;
        if (!std::isfinite(scores[seq])) return {};
      }
    }
    return scores;
  }

 private:
  llama_batch& batch_;
  std::array<int, kCapacity> parents_;
  std::array<std::vector<std::pair<llama_seq_id, llama_token>>, kCapacity>
      targets_;
};

}  // namespace

struct RinnaScorer::State {
  llama_model* model = nullptr;
  llama_context* context = nullptr;
  llama_batch batch{};

  ~State() {
    llama_batch_free(batch);
    if (context) llama_free(context);
    if (model) llama_model_free(model);
  }
};

RinnaLoad StartRinnaLoad(const std::string& model_path) {
  const auto load =
      [](const std::string& path) -> std::unique_ptr<RinnaScorer> {
    try {
      auto scorer = std::make_unique<RinnaScorer>();
      if (scorer->Load(path)) return scorer;
    } catch (...) {
      // Keep a loader exception out of the verification path.
    }
    std::cerr << "[titiq-zenz-scorer] optional model unavailable\n";
    return nullptr;
  };
  try {
    return std::async(std::launch::async, load, model_path).share();
  } catch (...) {
    // A worker may be unavailable. Do not load on the server thread.
    std::cerr << "[titiq-zenz-scorer] optional loader unavailable\n";
    return {};
  }
}

bool IsRinnaReady(const RinnaLoad& load) {
  return load.valid() &&
         load.wait_for(std::chrono::seconds(0)) == std::future_status::ready &&
         load.get() != nullptr;
}

RinnaScorer::RinnaScorer() = default;
RinnaScorer::~RinnaScorer() = default;

bool RinnaScorer::Load(const std::string& path) {
  state_.reset();
  if (path.empty() || path.find('\0') != std::string::npos) return false;
  auto state = std::make_unique<State>();
  auto model_params = llama_model_default_params();
  // Zero offloaded layers alone still lets llama.cpp initialize Metal.
  static ggml_backend_dev_t no_devices[] = {nullptr};
  model_params.devices = no_devices;
  model_params.n_gpu_layers = 0;
  state->model = llama_model_load_from_file(path.c_str(), model_params);
  if (!state->model || !Compatible(state->model)) return false;

  auto params = llama_context_default_params();
  params.n_ctx = params.n_batch = params.n_ubatch = kCapacity;
  params.n_seq_max = kMaxCandidates;
  params.kv_unified = true;
  params.n_threads = params.n_threads_batch = 6;
  params.no_perf = true;
  params.op_offload = false;
  state->context = llama_init_from_model(state->model, params);
  if (!state->context) return false;
  state->batch = llama_batch_init(kCapacity, 0, kMaxCandidates);
  const llama_batch& batch = state->batch;
  if (!batch.token || !batch.pos || !batch.n_seq_id || !batch.seq_id ||
      !batch.logits) {
    return false;
  }
  state_ = std::move(state);
  return true;
}

std::vector<double> RinnaScorer::Score(
    std::string_view context, const std::vector<std::string>& candidates,
    std::function<bool()> stop) {
  if (!state_ || candidates.empty() || candidates.size() > kMaxCandidates) {
    return {};
  }
  const llama_vocab* vocab = llama_model_get_vocab(state_->model);
  // The reference tokenizer encodes the two parts independently, with BOS
  // only when no previous text was supplied and no terminal EOS.
  const Tokens prefix = context.empty() ? Tokens{llama_vocab_bos(vocab)}
                                        : Tokenize(vocab, context);
  if (prefix.empty()) return {};
  std::vector<Tokens> rows;
  rows.reserve(candidates.size());
  size_t begin = kCapacity;
  for (const std::string& candidate : candidates) {
    const Tokens suffix = Tokenize(vocab, candidate);
    if (suffix.empty() || prefix.size() + suffix.size() > kCapacity) return {};
    Tokens& row = rows.emplace_back(prefix);
    row.insert(row.end(), suffix.begin(), suffix.end());
    // Score at least the last token even for a candidate that is itself
    // a prefix of another one.
    begin = std::min(begin, row.size() - 1);
    begin =
        std::mismatch(row.begin(), row.begin() + begin, rows.front().begin())
            .first -
        row.begin();
  }

  CandidateBatch batch(state_->batch);
  for (size_t i = 0; i < rows.size(); ++i) {
    if (!batch.Add(rows[i], begin, i)) return {};
  }
  if (stop && stop()) return {};
  llama_set_abort_callback(
      state_->context,
      [](void* data) {
        auto& cancelled = *static_cast<std::function<bool()>*>(data);
        return cancelled && cancelled();
      },
      &stop);
  auto scores = batch.Evaluate(state_->context, candidates.size());
  llama_set_abort_callback(state_->context, nullptr, nullptr);
  return scores;
}

}  // namespace mozc::zenz_scorer
