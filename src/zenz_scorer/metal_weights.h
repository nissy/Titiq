// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_ZENZ_SCORER_METAL_WEIGHTS_H_
#define MOZC_ZENZ_SCORER_METAL_WEIGHTS_H_

#include <cstddef>
#include <cstdint>
#include <memory>
#include <span>
#include <string>

struct llama_model;
struct llama_model_params;

namespace mozc::zenz_scorer::internal {

struct UnmapWeights {
  size_t size = 0;
  void operator()(uint8_t* data) const;
};
using WeightImage = std::unique_ptr<uint8_t, UnmapWeights>;

// Returns an empty image for unsupported, incomplete or invalid weights.
WeightImage ExpandMetalWeights(std::span<const uint8_t> source);

// Optional Metal optimization. The caller owns the model on success and
// loads the original GGUF on failure.
llama_model* LoadMetalWeights(const std::string& path,
                              llama_model_params params);

}  // namespace mozc::zenz_scorer::internal

#endif  // MOZC_ZENZ_SCORER_METAL_WEIGHTS_H_
