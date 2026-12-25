// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// The order of the texts the retry key shows: the text on screen with a
// word replaced by another of the same reading. Holds no state.

#ifndef MOZC_SESSION_RETRY_CONVERSION_H_
#define MOZC_SESSION_RETRY_CONVERSION_H_

#include <cstddef>
#include <optional>
#include <string>
#include <vector>

#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "engine/retry_segment.h"
#include "zenz/zenz_token_info.h"

namespace mozc {
namespace session {

// The texts of one round of the key, the original not counted.
inline constexpr size_t kMaxRetryTexts = 6;

// The texts Zenz is asked about, besides the one they are made from and the
// one with several words replaced.
inline constexpr size_t kMaxScoredRetries = 8;

// Of both, the places the user's own words take before the others. More of
// them compete for the rest as any word does.
inline constexpr size_t kMaxFavoredOwnRetries = 2;

struct RetryProposal {
  std::string text;
  // In the order of the segments.
  std::vector<engine::RetryReplacement> changes;
  // The word is the user's own (RetryAlternative::own): no limit leaves it out.
  bool own = false;
};

// The text the segments show.
std::string RetryText(const std::vector<engine::RetrySegment>& segments);

// Texts with one word replaced, the best first, as many as there are; never
// the text shown. `tokens` is Zenz's check of that text (ASCII in half width),
// to choose which ones to ask Zenz about. Null: the dictionary's order, to be
// shown as it is.
std::vector<RetryProposal> ProposeRetries(
    const std::vector<engine::RetrySegment>& segments,
    const std::vector<zenz::ZenzTokenInfo>* tokens);

// How likely Zenz finds the whole text (natural log). Nullopt when the answer
// is not of that text.
std::optional<float> RetryScore(const std::vector<zenz::ZenzTokenInfo>& tokens,
                                absl::string_view text);

struct ScoredRetry {
  const RetryProposal* proposal;
  float score;
};

// The text with every word replaced that Zenz likes better than the one
// shown, when there are two or more.
std::optional<RetryProposal> JoinRetries(
    const std::vector<engine::RetrySegment>& segments,
    absl::Span<const ScoredRetry> retries, float shown_score);

// The places in `retries` of those to show, the likeliest first.
std::vector<size_t> OrderRetries(
    const std::vector<engine::RetrySegment>& segments,
    absl::Span<const ScoredRetry> retries, float shown_score);

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_RETRY_CONVERSION_H_
