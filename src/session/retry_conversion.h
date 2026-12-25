// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// The order of the texts the retry key shows: the text on screen with a
// word replaced by another of the same reading. Holds no state.

#ifndef MOZC_SESSION_RETRY_CONVERSION_H_
#define MOZC_SESSION_RETRY_CONVERSION_H_

#include <cstddef>
#include <string>
#include <vector>

#include "engine/retry_segment.h"
#include "zenz/zenz_token_info.h"

namespace mozc {
namespace session {

// The texts of one round of the key, the original not counted.
inline constexpr size_t kMaxRetryTexts = 6;

struct RetryProposal {
  std::string text;
  // In the order of the segments.
  std::vector<engine::RetryReplacement> changes;
};

// The text the segments show.
std::string RetryText(const std::vector<engine::RetrySegment>& segments);

// The best first, as many as there are; never the text shown. `tokens` is
// Zenz's check of that text (ASCII in half width), or null: the dictionary's
// order then.
std::vector<RetryProposal> ProposeRetries(
    const std::vector<engine::RetrySegment>& segments,
    const std::vector<zenz::ZenzTokenInfo>* tokens);

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_RETRY_CONVERSION_H_
