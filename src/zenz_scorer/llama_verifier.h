#ifndef MOZC_ZENZ_SCORER_LLAMA_VERIFIER_H_
#define MOZC_ZENZ_SCORER_LLAMA_VERIFIER_H_

#include <chrono>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

#include "zenz/zenz_token_info.h"
#include "zenz_scorer/posix_server.h"
#include "zenz_scorer/rinna_scorer.h"

struct llama_context;
struct llama_model;

namespace mozc {
namespace zenz_scorer {

namespace internal {
// Normalize the n vocabulary logits for one position.
void LogSoftmax(const float* logits, int n, std::vector<float>* row);

// Highest log probabilities first, breaking ties by smaller token ID.
std::vector<int32_t> TopTokenIds(const std::vector<float>& row, int top_k);

// Lower bound (exclusive) on the independent Zenz log-score difference.
double RequiredLead(std::string_view before, std::string_view after,
                    bool strict, double margin);

// Return the selected dictionary index, or zero to keep the original.
size_t SelectHomophone(const std::vector<std::string>& words,
                       const std::vector<ContextScore>& scores);
}  // namespace internal

// llama.cpp chooses between single and batch after prefix reuse. Scoring
// limits the number of independent row groups, not the OS thread count.
struct ThreadSettings {
  int single = 4;
  int batch = 4;
  int scoring = 4;
};

struct LlamaVerifierOptions {
  std::string model_path;
  int context_size = 512;
  ThreadSettings cpu{6, 6, 4};
  ThreadSettings metal;
  // Optional CPU batch width for the initial ordinary conversion check.
  // Zero keeps the same budget as other requests.
  int initial_batch_threads = 0;
  // Candidates reported at every position.
  int top_k = 10;
  // Keeps the evaluated tokens between requests and evaluates only what
  // follows the part they share with the next request.
  bool reuse_prefix = true;
  // Evaluates on the GPU (Metal) where there is one, as llama-server does.
  // Where there is none, or the GPU cannot load, warm up or evaluate, the
  // verifier goes on with the CPU alone.
  bool use_gpu = true;
  // Checker builds only: the GPU fails to load, or to evaluate the first
  // sentence, to test the change to the CPU.
  bool fail_gpu_for_test = false;
  bool fail_gpu_decode_for_test = false;
  bool fail_metal_padding_for_test = false;
  // Called once after the first context is created, before its warmup.
  // Optional work must not block or access the verifier.
  std::function<void()> on_first_context;
};

struct LlamaVerifierStats {
  ThreadSettings settings;
  int scoring_rows = 0;
  int scoring_parts = 0;
  bool fell_back = false;
  int failed_new_tokens = 0;
  int64_t scoring_usec = 0;
  int prompt_tokens = 0;
  int target_tokens = 0;
  // Tokens taken from the previous request instead of evaluated again.
  int reused_tokens = 0;
  // Additional tokens reused from the preceding fork instead of the latest
  // path.
  int branch_saved = 0;
  // Additional suffix rows decoded alongside the requested verification.
  int batch_extra = 0;
  // Temporary causal tail, never part of the prompt or returned scores.
  int metal_padding = 0;
  bool padding_retry = false;
  int64_t decode_usec = 0;
  // Whether the GPU evaluated it.
  bool gpu = false;
  // How much of the prompt gave way to fit the window (FitPrompt()): steps
  // of the text before the reading, and conditions left out whole.
  int context_steps_dropped = 0;
  int conditions_dropped = 0;
};

// Checks a sentence against the model in the scorer's own process: the
// prompt and the sentence go through one llama_decode, and every position of
// the sentence reports the sentence's own token and the model's most likely
// tokens with their natural log probabilities (log-softmax of the raw
// logits, as llama-server's n_probs). One more entry follows the sentence:
// what the model would write after it, with the end of text's probability as
// its logprob (the most likely end-of-generation token's). A token that ends
// the text is reported with empty bytes.
class LlamaVerifier final {
 public:
  class ScopedComparison;

  explicit LlamaVerifier(LlamaVerifierOptions options);
  ~LlamaVerifier();

  LlamaVerifier(const LlamaVerifier&) = delete;
  LlamaVerifier& operator=(const LlamaVerifier&) = delete;

  bool Load(std::string* error);
  bool loaded() const { return model_ != nullptr; }
  bool reuses_gpu_prefix() const { return on_gpu_ && options_.reuse_prefix; }

  // Asked now and then while the model computes, and before it starts: when
  // it says to stop, the request is dropped (Verify() fails with
  // "verifier_stopped"). The work held for reuse stays good. Cleared
  // with an empty function.
  void SetStop(std::function<bool()> stop) { stop_ = std::move(stop); }

  // The extra path may only be used during one marked conversion. Zero
  // ends the conversion; the ordinary cross-request prefix is unaffected.
  void BeginConversion(uint32_t branch_id);

  enum class Check { kRegular, kInitialSpace, kIsolated };
  bool Verify(std::string_view prompt, std::string_view target,
              std::vector<::mozc::zenz::ZenzTokenInfo>* tokens,
              LlamaVerifierStats* stats, std::string* error,
              Check check = Check::kRegular, uint32_t branch_id = 0,
              std::string_view alternative = {});

  // A prompt too long for the window gives way, a level at a time, until
  // it and the sentence fit. First the text before the reading (after U+EE02
  // at the start, up to the next marker) drops its front, kContextDropStepChars
  // characters a level, counted from the start of that text, so the front
  // stays the same while the reading grows and the evaluated prompt is used
  // again from key to key. Then the conditions are left out, whole, one a
  // level: settings, style, profile, topic. The reading and the sentence
  // never give way.
  static constexpr size_t kContextDropStepChars = 64;
  // The levels `prompt` has: the last leaves no context and no conditions.
  static size_t PromptLevels(std::string_view prompt);
  // `prompt` at `level` (0: as it is). False past PromptLevels().
  static bool ShortenPrompt(std::string_view prompt, size_t level,
                            std::string* shortened);
  // What gave way at a level: steps of the context, and whole conditions.
  struct PromptCut {
    size_t context_steps = 0;
    size_t conditions = 0;
  };
  static PromptCut CutAtLevel(std::string_view prompt, size_t level);
  // Tokenizes `prompt` at the fewest levels that keep it to `budget` tokens.
  // Fails with "verifier_too_long" when even the last level is over. `cut`,
  // when given, says what gave way.
  static bool FitPrompt(
      std::string_view prompt, size_t budget,
      const std::function<bool(std::string_view, std::vector<int32_t>*)>&
          tokenize,
      std::vector<int32_t>* tokens, std::string* error,
      PromptCut* cut = nullptr);

 private:
  // Tokenizes `prompt` shortened (FitPrompt()) so that it and `reserved`
  // more tokens fit in the window.
  bool TokenizeToFit(std::string_view prompt, size_t reserved,
                     std::vector<int32_t>* tokens, PromptCut* cut,
                     std::string* error) const;
  bool LoadOn(bool gpu, std::string* error);
  void Unload();
  bool Warmup();
  // Makes the context hold `all`, evaluating what follows the part it shares
  // with what it holds, with the log probabilities after every position from
  // `first_row` in rows_. On a GPU failure, goes on with the CPU.
  bool Extend(const std::vector<int32_t>& all, size_t first_row,
              LlamaVerifierStats& stats, std::string* error,
              std::string_view alternative = {});
  bool Tokenize(std::string_view text, bool is_prompt,
                std::vector<int32_t>* tokens) const;
  std::string Piece(int32_t token) const;
  struct Row {
    std::vector<float> logprobs;
    // Derived only from this row. The next token belongs to the request.
    std::vector<int32_t> top_ids;
  };
  void Describe(Row* row, int32_t own,
                ::mozc::zenz::ZenzTokenInfo* info) const;

  LlamaVerifierOptions options_;
  llama_model* model_ = nullptr;
  llama_context* context_ = nullptr;
  bool on_gpu_ = false;
  const ThreadSettings& Settings() const {
    return on_gpu_ ? options_.metal : options_.cpu;
  }
  int n_vocab_ = 0;
  std::function<bool()> stop_;
  static bool Abort(void* verifier);
  std::vector<int32_t> end_tokens_;
  // The tokens whose keys and values the context holds, from position 0.
  std::vector<int32_t> evaluated_;
  // rows_[i]: the log probabilities after evaluated_[i], or empty where they
  // were not asked for.
  std::vector<Row> rows_;

  // On Metal both sequences use the same KV arena. Sequence 1 holds only
  // a displaced or predicted suffix for one more divergent request.
  struct Branch {
    size_t begin = 0;
    std::vector<int32_t> suffix;
    std::vector<Row> rows;
  } branch_;
  uint32_t branch_id_ = 0;
  // The prompt itself is already represented by evaluated_[0..prompt_size_).
  size_t prompt_size_ = 0;
  void DropBranch();
  size_t SelectPrefix(const std::vector<int32_t>& all, size_t start,
                      LlamaVerifierStats& stats, std::string_view alternative);
  int PrepareAlternative(const std::vector<int32_t>& all, size_t start,
                         std::string_view alternative);
};

using BatchScore = std::function<std::vector<double>(
    std::string_view, const std::vector<std::string>&,
    const std::function<bool()>&, uint32_t)>;

using ContextBatchScore = std::function<std::vector<ContextScore>(
    std::string_view, const std::vector<std::string>&,
    const std::function<bool()>&)>;

// The scorer backend handles checks and optional batch review. A model not
// loaded yet is loaded at a request; after a load fails, it is tried again
// no sooner than `load_retry_interval` later, and requests until then get
// that error at once (loading takes long and rarely succeeds right away).
PosixZenzBackend CreateLlamaVerifyBackend(
    std::shared_ptr<LlamaVerifier> verifier,
    std::chrono::steady_clock::duration load_retry_interval =
        std::chrono::seconds(60),
    BatchScore rerank = {},
    // Never advertise or invoke a batch scorer still being prepared.
    std::function<bool()> rerank_ready = {},
    ContextBatchScore context_gains = {});

}  // namespace zenz_scorer
}  // namespace mozc

#endif  // MOZC_ZENZ_SCORER_LLAMA_VERIFIER_H_
