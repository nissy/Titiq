// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_ZENZ_SCORER_RINNA_SCORER_H_
#define MOZC_ZENZ_SCORER_RINNA_SCORER_H_

#include <cstdint>
#include <functional>
#include <future>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace mozc::zenz_scorer {

struct ContextScore {
  double gain;
  double with_context;
};

// Used serially by the scorer process after llama backend initialization.
// Owns a CPU context separate from Zenz. No history is reused across calls.
class RinnaScorer final {
 public:
  RinnaScorer();
  ~RinnaScorer();

  RinnaScorer(const RinnaScorer&) = delete;
  RinnaScorer& operator=(const RinnaScorer&) = delete;

  // Replaces any previous model. A failed load disables scoring.
  bool Load(const std::string& path);

  // One log likelihood per candidate in input order. The common prefix is
  // omitted, so only differences WITHIN this call are meaningful. Returns
  // empty on failure, including when the entire batch does not fit.
  std::vector<double> Score(std::string_view context,
                            const std::vector<std::string>& candidates,
                            std::function<bool()> stop = {},
                            uint32_t rerank_budget_msec = 0);

  // One batch with and without the context. Compare the returned scores
  // only within this set of candidates, like the original log scores.
  std::vector<ContextScore> ContextGains(
      std::string_view context, const std::vector<std::string>& candidates,
      std::function<bool()> stop = {});

  // Single-token and batched decode settings on the active llama context.
  std::pair<int, int> ThreadCountsForTesting() const;

 private:
  std::vector<double> Evaluate(std::string_view context,
                               const std::vector<std::string>& candidates,
                               std::function<bool()>& stop, bool paired);
  struct State;
  std::unique_ptr<State> state_;
};

// Start once after Zenz initialized the backend. No request owns the load.
using RinnaLoad = std::shared_future<std::unique_ptr<RinnaScorer>>;
RinnaLoad StartRinnaLoad(const std::string& model_path);

// Nonblocking. Only a successfully loaded scorer may be advertised.
bool IsRinnaReady(const RinnaLoad& load);

}  // namespace mozc::zenz_scorer

#endif  // MOZC_ZENZ_SCORER_RINNA_SCORER_H_
