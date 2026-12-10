#include "zenz_scorer/llama_verifier.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cerrno>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <numeric>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include <poll.h>
#include <sys/socket.h>
#include <sys/types.h>

#include "ggml-backend.h"
#include "llama.h"
#include "zenz/zenz_token_info.h"
#include "zenz/zenz_wire_protocol.h"
#include "zenz_scorer/posix_server.h"

namespace mozc {
namespace zenz_scorer {
namespace {

// As llama-server's client (llama_http_client.cc).
constexpr uint32_t kDefaultGenerateTimeoutMsec = 5000;
constexpr uint32_t kMinGenerateTimeoutMsec = 50;
constexpr uint32_t kMaxGenerateTimeoutMsec = 30000;
constexpr uint32_t kMaxGenerateChars = 256;

// The markers that end a generated text, as llama-server's stop list
// (zenz_scorer/llama_http_client.cc): the prompt's private-use field marks
// (U+EE00..U+EE0F) and line ends. Cuts `text` at the first one.
bool CutAtStopMarker(std::string* text) {
  size_t end = std::string::npos;
  for (size_t i = 0; i < text->size(); ++i) {
    const unsigned char c = (*text)[i];
    if (c == '\n' || c == '\r') {
      end = i;
      break;
    }
    // U+EE00..U+EE0F: EE B8 80..8F.
    if (c == 0xEE && i + 2 < text->size() &&
        static_cast<unsigned char>((*text)[i + 1]) == 0xB8 &&
        (static_cast<unsigned char>((*text)[i + 2]) & 0xF0) == 0x80) {
      end = i;
      break;
    }
  }
  if (end == std::string::npos) {
    return false;
  }
  text->resize(end);
  return true;
}

int CountChars(std::string_view text) {
  int n = 0;
  for (const char c : text) {
    n += (static_cast<unsigned char>(c) & 0xC0) != 0x80;
  }
  return n;
}

// Trims ASCII white space and keeps at most `max_chars` characters.
void TrimToChars(std::string* text, size_t max_chars) {
  size_t begin = 0, end = text->size();
  while (begin < end && ((*text)[begin] == ' ' || (*text)[begin] == '\t')) {
    ++begin;
  }
  while (end > begin && ((*text)[end - 1] == ' ' || (*text)[end - 1] == '\t')) {
    --end;
  }
  *text = text->substr(begin, end - begin);
  size_t chars = 0;
  for (size_t i = 0; i < text->size(); ++i) {
    if ((static_cast<unsigned char>((*text)[i]) & 0xC0) != 0x80) {
      if (chars == max_chars) {
        text->resize(i);
        return;
      }
      ++chars;
    }
  }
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

bool LlamaVerifier::Abort(void* verifier) {
  const LlamaVerifier* self = static_cast<const LlamaVerifier*>(verifier);
  return self->stop_ && self->stop_();
}

bool LlamaVerifier::Extend(const std::vector<int32_t>& all, size_t first_row,
                           size_t* reused, std::string* error) {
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
  *reused = start;
  if (start >= all.size()) {
    return true;
  }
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
      fprintf(stderr, "mozc_zenz_scorer: verifier uses the CPU (%s)\n",
              error->c_str());
      Unload();
      if (!LoadOn(/*gpu=*/false, error)) {
        return false;
      }
      return Extend(all, first_row, reused, error);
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

bool LlamaVerifier::Verify(std::string_view prompt, std::string_view target,
                           std::vector<::mozc::zenz::ZenzTokenInfo>* tokens,
                           LlamaVerifierStats* stats, std::string* error) {
  tokens->clear();
  if (context_ == nullptr) {
    *error = "verifier_not_loaded";
    return false;
  }
  std::vector<int32_t> prompt_tokens, target_tokens;
  if (!Tokenize(target, false, &target_tokens)) {
    *error = "verifier_tokenize_failed";
    return false;
  }
  // The answer carries one row per sentence token and one for the end.
  if (target_tokens.size() + 1 > ::mozc::zenz::kMaxZenzTokenInfoTokens) {
    *error = "verifier_too_long";
    return false;
  }
  // The text before the reading gives way to the sentence: it is shortened
  // from its start until the prompt and the sentence fit in the window.
  PromptCut cut;
  if (!TokenizeToFit(prompt, target_tokens.size(), &prompt_tokens, &cut,
                     error)) {
    return false;
  }
  std::vector<int32_t> all = prompt_tokens;
  all.insert(all.end(), target_tokens.begin(), target_tokens.end());
  // Rows needed: the logits after the last prompt token and after every
  // sentence token.
  const size_t first_row = prompt_tokens.size() - 1;
  const auto began = std::chrono::steady_clock::now();
  size_t reused = 0;
  if (!Extend(all, first_row, &reused, error)) {
    return false;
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
    stats->reused_tokens = static_cast<int>(reused);
    stats->gpu = on_gpu_;
    stats->context_steps_dropped = static_cast<int>(cut.context_steps);
    stats->conditions_dropped = static_cast<int>(cut.conditions);
    stats->decode_usec =
        std::chrono::duration_cast<std::chrono::microseconds>(decoded - began)
            .count();
  }
  return true;
}

bool LlamaVerifier::Generate(std::string_view prompt, int max_tokens,
                             size_t max_chars,
                             std::chrono::steady_clock::time_point deadline,
                             std::string* text, LlamaVerifierStats* stats,
                             std::string* error) {
  text->clear();
  if (context_ == nullptr) {
    *error = "verifier_not_loaded";
    return false;
  }
  std::vector<int32_t> all;
  // Room is kept for at least one written token.
  PromptCut cut;
  if (!TokenizeToFit(prompt, 1, &all, &cut, error)) {
    return false;
  }
  const size_t prompt_size = all.size();
  const llama_vocab* vocab = llama_model_get_vocab(model_);
  const auto began = std::chrono::steady_clock::now();
  size_t reused = 0;
  if (!Extend(all, prompt_size - 1, &reused, error)) {
    return false;
  }
  // As llama-server with temperature 0: the most likely token each time,
  // until the end of the text, a control token or a stop marker.
  bool ended = false;
  for (int i = 0; i < max_tokens; ++i) {
    if (std::chrono::steady_clock::now() >= deadline) {
      *error = "generation_timeout";
      return false;
    }
    const std::vector<float>& row = rows_[all.size() - 1];
    const int32_t next = static_cast<int32_t>(
        std::max_element(row.begin(), row.end()) - row.begin());
    if (llama_vocab_is_eog(vocab, next) || llama_vocab_is_control(vocab, next) ||
        std::find(end_tokens_.begin(), end_tokens_.end(), next) !=
            end_tokens_.end()) {
      ended = true;
      break;
    }
    text->append(Piece(next));
    if (CutAtStopMarker(text) ||
        static_cast<size_t>(CountChars(*text)) > max_chars ||
        all.size() + 1 >= static_cast<size_t>(options_.context_size)) {
      ended = true;
      break;
    }
    all.push_back(next);
    if (!Extend(all, all.size() - 1, &reused, error)) {
      return false;
    }
  }
  (void)ended;
  TrimToChars(text, max_chars);
  if (stats != nullptr) {
    stats->prompt_tokens = static_cast<int>(prompt_size);
    stats->target_tokens = static_cast<int>(all.size() - prompt_size);
    stats->gpu = on_gpu_;
    stats->context_steps_dropped = static_cast<int>(cut.context_steps);
    stats->conditions_dropped = static_cast<int>(cut.conditions);
    stats->decode_usec = std::chrono::duration_cast<std::chrono::microseconds>(
                             std::chrono::steady_clock::now() - began)
                             .count();
  }
  if (text->empty()) {
    *error = "empty_content";
    return false;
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

// Stops the verifier's work while `fd`'s client is gone, asking at most
// every kPeerCheckInterval.
class ScopedStopOnPeerClose final {
 public:
  ScopedStopOnPeerClose(LlamaVerifier& verifier, int fd)
      : verifier_(verifier) {
    verifier_.SetStop([fd, next = std::chrono::steady_clock::time_point(),
                       closed = false]() mutable {
      if (closed) {
        return true;
      }
      const auto now = std::chrono::steady_clock::now();
      if (now < next) {
        return false;
      }
      next = now + kPeerCheckInterval;
      closed = PeerClosed(fd);
      return closed;
    });
  }
  ~ScopedStopOnPeerClose() { verifier_.SetStop(nullptr); }

  ScopedStopOnPeerClose(const ScopedStopOnPeerClose&) = delete;
  ScopedStopOnPeerClose& operator=(const ScopedStopOnPeerClose&) = delete;

 private:
  static constexpr std::chrono::microseconds kPeerCheckInterval{500};
  LlamaVerifier& verifier_;
};

}  // namespace

PosixZenzBackend CreateLlamaVerifyBackend(
    std::shared_ptr<LlamaVerifier> verifier, int n_predict,
    std::chrono::steady_clock::duration load_retry_interval) {
  struct LoadFailure {
    std::optional<std::chrono::steady_clock::time_point> at;
    std::string error;
  };
  auto failure = std::make_shared<LoadFailure>();
  return [verifier, n_predict, load_retry_interval, failure](
             const PosixZenzRequest& request) -> PosixZenzResponse {
    PosixZenzResponse response;
    response.status = ::mozc::zenz::kZenzWireStatusError;
    std::string error;
    if (!verifier->loaded()) {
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
    // A client that gave up is not answered: a newer request waits.
    ScopedStopOnPeerClose stop_on_close(*verifier, request.peer_fd);
    LlamaVerifierStats stats;
    if (!request.verify) {
      // Continuation prediction: what follows the prompt.
      const uint32_t timeout_msec = std::clamp<uint32_t>(
          request.timeout_msec == 0 ? kDefaultGenerateTimeoutMsec
                                    : request.timeout_msec,
          kMinGenerateTimeoutMsec, kMaxGenerateTimeoutMsec);
      const size_t max_chars = std::clamp<uint32_t>(
          request.max_output_chars == 0 ? kMaxGenerateChars
                                        : request.max_output_chars,
          1, kMaxGenerateChars);
      const int max_tokens =
          std::max(4, std::min(n_predict, static_cast<int>(max_chars)));
      std::string text;
      if (!verifier->Generate(request.prompt, max_tokens, max_chars,
                              std::chrono::steady_clock::now() +
                                  std::chrono::milliseconds(timeout_msec),
                              &text, &stats, &error)) {
        response.debug = error;
        return response;
      }
      response.value = std::move(text);
      response.status = ::mozc::zenz::kZenzWireStatusOk;
      response.debug = "generate prompt_tokens=" +
                       std::to_string(stats.prompt_tokens) +
                       " tokens=" + std::to_string(stats.target_tokens) +
                       " decode_us=" + std::to_string(stats.decode_usec) +
                       (stats.gpu ? " device=gpu" : " device=cpu") +
                       PromptCutStats(stats);
      return response;
    }
    std::vector<::mozc::zenz::ZenzTokenInfo> tokens;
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
                     (stats.gpu ? " device=gpu" : " device=cpu") +
                     PromptCutStats(stats);
    return response;
  };
}

}  // namespace zenz_scorer
}  // namespace mozc
