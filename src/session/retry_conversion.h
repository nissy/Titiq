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
// The same with one word replaced.
std::string RetryTextWith(const std::vector<engine::RetrySegment>& segments,
                          const engine::RetryReplacement& change);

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

// Texts of another reading, or with another particle. Zenz scores a text
// without a reading here: how likely it is to follow the text before it.

inline constexpr size_t kMaxReadingCorrections = 4;
inline constexpr size_t kMaxParticleChanges = 3;

struct ReadingProposal {
  engine::RetryReadingChange change;
  std::string text;
  // Letters were left in the reading. `typed_text` has the word as the letters
  // typed instead, which can be what is meant (mac).
  bool has_letters = false;
  std::string typed_text;
  // A key was left out or is one too many.
  bool changes_length = false;
  // No other word around it tells whether it is meant.
  bool one_word = false;
  // Language cost above that of the reading typed.
  int cost = 0;
};

// `segments` and `correction_segments`: the conversions of the reading typed
// and of the one meant.
bool IsOneWordCorrection(bool has_letters, size_t segments,
                         size_t correction_segments);

// How likely Zenz finds the text (natural log), without its end.
std::optional<float> RetryTextScore(
    const std::vector<zenz::ZenzTokenInfo>& tokens, absl::string_view text);

struct ScoredReading {
  const ReadingProposal* proposal;
  // Nullopt where Zenz may not be asked or gave no answer.
  std::optional<float> score;
  std::optional<float> typed_score;
};

// The kinds shown before every text of the reading typed, not after the best
// of them. Those on have been right to with examples not used to set them.
struct ReadingsFirst {
  // Readings with letters left in them, and of kana alone.
  bool letters = false;
  bool kana = false;
  bool particles = false;
  // One word with letters left in it.
  bool word_with_letters = false;
};
inline constexpr ReadingsFirst kReadingsFirst = {.letters = true,
                                                 .word_with_letters = true};

struct PlacedReading {
  enum class Place { kFirst, kAfterBest, kAfterSecond };
  size_t index;
  Place place;
  // More likely than the texts of the reading typed, and not as likely.
  bool clear = false;
  // The likeliest of all, and letters were left in the reading: it comes even
  // before the text without an automatic correction.
  bool before_fix = false;
};

// Those to show, the likeliest first. `reference` is the score of the best
// text of the reading typed.
std::vector<PlacedReading> PlaceReadings(
    absl::Span<const ScoredReading> readings, float reference,
    const ReadingsFirst& first = kReadingsFirst);

// The one to show without Zenz, if any.
std::vector<PlacedReading> PlaceReadingsByDictionary(
    absl::Span<const ReadingProposal> readings);

struct RetryChoice {
  // In the readings placed, or else in the texts of the reading typed.
  bool reading;
  size_t index;
};
// The texts of a round with `room` places, in their order. `own` has an entry
// for each text of the reading typed, the best first (RetryProposal::own).
std::vector<RetryChoice> ArrangeRetries(
    const std::vector<bool>& own, absl::Span<const PlacedReading> readings,
    size_t room);

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_RETRY_CONVERSION_H_
