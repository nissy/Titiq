// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <limits>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "absl/strings/string_view.h"
#include "base/strings/japanese.h"
#include "base/util.h"
#include "session/zenz_verify_fixer.h"

namespace mozc::session {
namespace {

using Text = std::u32string_view;
using Interval = std::pair<size_t, size_t>;

bool Kanji(char32_t c) {
  return c == U'々' || Util::GetScriptType(c) == Util::KANJI;
}

bool AllKanji(Text word) {
  return !word.empty() && std::all_of(word.begin(), word.end(), Kanji);
}

// Only the kanji run touching an edit is relevant. A common particle,
// prefix or an unrelated noun in the segment must not change the decision.
enum class Protection { kNone, kAlways, kCompareScores };

Protection WordProtection(const ZenzVerifyFixer::Groups& groups, size_t segment,
                          const std::string& after) {
  const auto old_word = Util::Utf8ToUtf32(groups[segment].front());
  const auto new_word = Util::Utf8ToUtf32(after);
  Text a = old_word;
  Text b = new_word;
  while (!a.empty() && !b.empty() && a.front() == b.front()) {
    a.remove_prefix(1);
    b.remove_prefix(1);
  }
  const size_t first = old_word.size() - a.size();
  while (!a.empty() && !b.empty() && a.back() == b.back()) {
    a.remove_suffix(1);
    b.remove_suffix(1);
  }
  if (!AllKanji(a)) return Protection::kNone;
  if (!b.empty() && std::all_of(b.begin(), b.end(), [](char32_t c) {
        return c == U'ー' || Util::GetScriptType(c) == Util::KATAKANA;
      })) {
    return Protection::kAlways;
  }
  if (!AllKanji(b)) return Protection::kNone;
  size_t left = first;
  size_t end = first + a.size();
  while (left > 0 && Kanji(old_word[left - 1])) --left;
  while (end < old_word.size() && Kanji(old_word[end])) ++end;
  Text run = Text(old_word).substr(left, end - left);
  if (a.size() != b.size() ||
      run.find_first_not_of(kReviewNumberChars) == Text::npos) {
    return Protection::kAlways;
  }
  // A converter boundary can fall inside a compound (e.g. 五|壇法).
  // Only an immediately adjacent kanji continues its run.
  const bool preceding =
      left < first || (first == 0 && segment > 0 &&
                       Kanji(Util::Utf8ToUtf32(groups[segment - 1][0]).back()));
  const bool following =
      first + a.size() < end ||
      (first + a.size() == old_word.size() && segment + 1 < groups.size() &&
       Kanji(Util::Utf8ToUtf32(groups[segment + 1][0]).front()));
  if (preceding && following) return Protection::kAlways;
  if (run.size() == 1) {
    return old_word.size() == 1 ? Protection::kAlways : Protection::kNone;
  }
  return Protection::kCompareScores;
}

// Partition the reading for scoring only. Minimize distance from 20,
// penalize lengths outside 15..25 and prefer existing punctuation breaks.
// No converter boundary is moved, including for a single very long word.
std::vector<Interval> Partition(const std::vector<std::string>& readings) {
  const size_t n = readings.size();
  std::vector<int> offset(n + 1);
  std::vector<int> cost(n + 1, std::numeric_limits<int>::max());
  std::vector<size_t> from(n + 1);
  cost[0] = 0;
  constexpr Text no_start = U"、。）」・ゃゅょぁぃぅぇぉっー";
  constexpr Text no_end = U"「（・";
  for (size_t end = 1; end <= n; ++end) {
    const auto word = Util::Utf8ToUtf32(readings[end - 1]);
    offset[end] = offset[end - 1] + static_cast<int>(word.size());
    if (end < n && (no_start.find(Util::Utf8ToUtf32(readings[end]).front()) !=
                        Text::npos ||
                    no_end.find(word.back()) != Text::npos)) {
      continue;
    }
    const bool punctuation = word.back() == U'、' || word.back() == U'。';
    for (size_t start = 0; start < end; ++start) {
      if (cost[start] == std::numeric_limits<int>::max()) continue;
      const int distance = std::abs(offset[end] - offset[start] - 20);
      const int excess = std::max(0, distance - 5);
      const int total = cost[start] + distance * distance +
                        3 * excess * excess +
                        (end == n || punctuation ? 0 : 100);
      if (total < cost[end]) {
        cost[end] = total;
        from[end] = start;
      }
    }
  }
  std::vector<Interval> result;
  for (size_t i = n; i > 0; i = from[i]) result.emplace_back(from[i], i);
  std::reverse(result.begin(), result.end());
  return result;
}

}  // namespace

// One token may straddle a segment boundary. Seek the token containing the
// first differing byte, including when a UTF-8 character spans two tokens.
std::optional<float> ZenzVerifyFixer::TokenGain(
    const std::vector<zenz::ZenzTokenInfo>& tokens, absl::string_view old,
    absl::string_view next) {
  const size_t at =
      std::mismatch(old.begin(), old.end(), next.begin(), next.end()).first -
      old.begin();
  size_t pos = 0;
  for (const auto& token : tokens) {
    if (pos + token.bytes.size() > at) {
      std::optional<float> best;
      for (const auto& alt : token.top) {
        const float gain = alt.logprob - token.logprob;
        if (!alt.bytes.empty() && std::isfinite(gain) &&
            next.substr(pos).starts_with(alt.bytes) &&
            !old.substr(pos).starts_with(alt.bytes) &&
            (!best || gain > *best)) {
          best = gain;
        }
      }
      return best;
    }
    pos += token.bytes.size();
  }
  return std::nullopt;
}

bool ZenzVerifyFixer::ProtectedReviewEdit(const Groups& groups, size_t index,
                                          const std::string& word) {
  return WordProtection(groups, index, word) == Protection::kAlways;
}

std::optional<ZenzVerifyFixer::LocalComparison>
ZenzVerifyFixer::NearbySpellings() const {
  if (phase_ != Phase::kConvert || !scores_ || fixes_ || choice_ ||
      !kept_spellings_.empty() || focus_inputs_.size() != 1 || focus_started_)
    return std::nullopt;
  const auto& input = focus_inputs_.front();
  const auto& groups = input.review_groups;
  std::string text;
  size_t segment = groups.size();
  for (size_t i = 0; i < groups.size(); ++i) {
    if (groups[i].empty() || groups[i][0].empty()) return std::nullopt;
    if (text == head_) segment = i;
    text += groups[i][0];
  }
  if (text != sentence_ || segment == 0 || segment == groups.size() ||
      groups[segment].size() < 3)
    return std::nullopt;
  const auto& group = groups[segment];
  const auto& left = groups[segment - 1][0];
  const size_t first = Util::CharsLen(head_) - Util::CharsLen(left);
  const size_t end = Util::CharsLen(head_) + Util::CharsLen(group[0]);
  for (const auto& range : input.ranges) {
    if (range.first < end && first < range.second) return std::nullopt;
  }
  LocalComparison result{segment, {}};
  result.candidates.push_back({0, text, {}});
  const auto base = japanese::FullWidthAsciiToHalfWidthAscii(text);
  // A counter can share a kanji run with its number. Preserve the
  // dictionary digits in both alternatives before scoring the window.
  const auto digits = NumberCharacters(Util::Utf8ToUtf32(
      japanese::FullWidthAsciiToHalfWidthAscii(group.front())));
  for (size_t j = 1; j <= 2; ++j) {
    if (group[j].empty() || !Util::IsValidUtf8(group[j]) ||
        NumberCharacters(Util::Utf8ToUtf32(
            japanese::FullWidthAsciiToHalfWidthAscii(group[j]))) != digits ||
        WordProtection(groups, segment, group[j]) != Protection::kCompareScores)
      return std::nullopt;
    auto alt = text;
    alt.replace(head_.size(), group[0].size(), group[j]);
    const auto gain = TokenGain(input.tokens, base,
                                japanese::FullWidthAsciiToHalfWidthAscii(alt));
    if (!gain || *gain <= 0) return std::nullopt;
    result.candidates.push_back({*gain, alt, {{segment, group[j]}}});
  }
  const auto& a = result.candidates[1];
  const auto& b = result.candidates[2];
  if (a.text == b.text ||
      (!a.text.starts_with(pending_text_) &&
       !b.text.starts_with(pending_text_)) ||
      std::abs(a.priority - b.priority) > std::log(2.0f))
    return std::nullopt;
  return result;
}

void ZenzVerifyFixer::StartLocalComparison(LocalComparison comparison) {
  rerank_choices_ = std::move(comparison.candidates);
  first_strict_choice_ = comparison.policy == LocalComparison::Policy::kCombined
                             ? rerank_choices_.size()
                             : 1;
  rerank_source_ = 0;
  rerank_pending_ = true;
  focus_started_ = true;
  Finish(Stop::kLocalComparison);
}

void ZenzVerifyFixer::StartContextReview(
    const std::vector<std::string>& readings,
    const std::vector<size_t>& fixed_segments, ReviewPermission allowed) {
  if (!CanStartContextReview()) return;
  const auto& input = *review_input_;
  const auto& groups = input.groups;
  if (readings.size() != groups.size()) return;
  size_t chars = 0;
  std::vector<size_t> offsets{0};
  for (size_t i = 0; i < groups.size(); ++i) {
    if (readings[i].empty() || !Util::IsValidUtf8(readings[i]) ||
        groups[i].empty() || groups[i][0].empty() ||
        !Util::IsValidUtf8(groups[i][0]) ||
        input.text.compare(offsets.back(), groups[i][0].size(), groups[i][0]) !=
            0) {
      return;
    }
    chars += Util::CharsLen(readings[i]);
    offsets.push_back(offsets.back() + groups[i][0].size());
  }
  if (chars < kMinReviewChars || chars > 192 ||
      offsets.back() != input.text.size()) {
    return;
  }
  const auto windows = Partition(readings);
  // There is no independent local evidence if this would be another
  // score of the same full sentence.
  if (windows.size() < 2) return;
  Review& review = review_.emplace(Review{});
  review.windows.emplace_back();
  const auto fold = [](absl::string_view s) {
    return japanese::FullWidthAsciiToHalfWidthAscii(s);
  };
  review.original = fold(input.text);
  const auto& base = review.original;
  size_t position = 0;
  for (const auto& [start, end] : windows) {
    auto& window = review.windows.emplace_back();
    for (size_t i = start; i < end; ++i) window.reading += readings[i];
    window.left = input.text.substr(0, offsets[start]);
    window.text =
        fold(input.text.substr(offsets[start], offsets[end] - offsets[start]));
    for (size_t i = start; i < end; ++i) {
      const auto& group = groups[i];
      const size_t begin = position;
      position += Util::CharsLen(group[0]);
      if (std::find(fixed_segments.begin(), fixed_segments.end(), i) !=
          fixed_segments.end()) {
        continue;
      }
      if (std::any_of(input.ranges.begin(), input.ranges.end(),
                      [&](const auto& range) {
                        return range.first < position && begin < range.second;
                      })) {
        continue;
      }
      bool close = false;
      const size_t first = review.choices.size();
      std::set<std::string> seen{base};
      for (size_t j = 1; j < group.size() && j < 10; ++j) {
        if (group[j].empty() || !Util::IsValidUtf8(group[j])) continue;
        std::string text = input.text;
        text.replace(offsets[i], group[0].size(), group[j]);
        const auto full = fold(text);
        if (!seen.insert(full).second) continue;
        const auto gain = TokenGain(input.tokens, base, full);
        if (!gain) continue;
        if (j < 3 && std::abs(*gain) <= std::log(30.0f)) close = true;
        if (*gain <= 0) continue;
        const auto local = fold(text.substr(
            offsets[start],
            offsets[end] - offsets[start] - group[0].size() + group[j].size()));
        review.choices.push_back(
            {i, j + 1, review.windows.size() - 1, local, full, false});
      }
      for (size_t j = first; j < review.choices.size(); ++j) {
        review.choices[j].first_pass = close && review.choices[j].rank <= 3;
      }
    }
  }
  for (size_t i = 0; i < review.choices.size(); ++i) {
    if (review.choices[i].first_pass) review.full_order.push_back(i);
  }
  const auto segment = [&](size_t i) { return review.choices[i].segment; };
  if (allowed && !review.full_order.empty() &&
      segment(review.full_order.front()) != segment(review.full_order.back())) {
    // An edit near the end preserves more of the original prompt. Do not
    // move any request ahead of a privacy rejection, or change which edit
    // owns the fresh response for a shared, width-folded sentence.
    std::set<absl::string_view> distinct;
    if (std::all_of(review.full_order.begin(), review.full_order.end(),
                    [&](size_t i) {
                      const auto& edit = review.choices[i];
                      return distinct.insert(edit.full).second &&
                             allowed(base, edit.full, review.Local(edit));
                    })) {
      std::stable_sort(
          review.full_order.begin(), review.full_order.end(),
          [&](size_t a, size_t b) { return segment(a) > segment(b); });
    }
  }
  AdvanceReview();
}

absl::string_view ZenzVerifyFixer::ReviewReading() const {
  if (!review_) return {};
  return review_->windows[review_->slot].reading;
}

absl::string_view ZenzVerifyFixer::ReviewContext() const {
  if (!review_) return {};
  return review_->windows[review_->slot].left;
}

absl::string_view ZenzVerifyFixer::ReviewOriginalText() const {
  if (!review_) return {};
  return review_->original;
}

absl::string_view ZenzVerifyFixer::ReviewFullText() const {
  if (!review_) return {};
  if (!review_->active_choice) return review_->target;
  return review_->choices[*review_->active_choice].full;
}

ZenzVerifyFixer::LocalTexts ZenzVerifyFixer::ReviewLocalTexts() const {
  if (!review_ || !review_->active_choice) return {};
  return review_->Local(review_->choices[*review_->active_choice]);
}

// A missing score suspends evaluation until ScoreFocus supplies the answer.
// Only a complete pass produces a winner. Timeouts discard this review.
void ZenzVerifyFixer::AdvanceReview() {
  auto& state = *review_;
  const auto& input = *review_input_;
  const auto& groups = input.groups;
  const auto score = [&](size_t slot, const std::string& target,
                         std::optional<size_t> choice) -> std::optional<float> {
    const auto it = scores_->find({slot, target});
    if (it != scores_->end()) return it->second;
    state.active_choice = choice;
    state.slot = slot;
    state.target = target;
    return std::nullopt;
  };
  const float threshold = std::log(10.0f);
  const auto evaluate = [&](size_t index) {
    auto& choice = state.choices[index];
    if (choice.evaluated) return true;
    const size_t slot = choice.window;
    const auto base = score(slot, state.windows[slot].text, index);
    if (!base) return false;
    const auto local = score(slot, choice.local, index);
    if (!local) return false;
    choice.partial = *local - *base;
    if (choice.first_pass || choice.partial >= threshold) {
      const auto full = score(0, choice.full, index);
      if (!full) return false;
      choice.whole = *full - focus_initial_;
    }
    choice.evaluated = true;
    return true;
  };
  const auto protection = [&](const Alternative& choice) {
    const auto& group = groups[choice.segment];
    return WordProtection(groups, choice.segment, group[choice.rank - 1]);
  };
  const auto protected_word = [&](const Alternative& choice) {
    const auto rule = protection(choice);
    return rule == Protection::kAlways ||
           (rule == Protection::kCompareScores &&
            (choice.partial - choice.whole > std::log(2.0f) ||
             choice.partial > 2 * choice.whole));
  };
  const auto finish = [&](FocusSentence winner) {
    focus_winner_ = std::move(winner);
    review_winner_ = !FocusWinner().empty();
    review_.reset();
    review_input_.reset();
  };

  // With a sole edit there is no competing score or combined sentence.
  // Reuse the preceding full prompt before switching to local context.
  // Never prune a contender that could affect the ranking of another.
  if (state.choices.size() == 1) {
    const auto& choice = state.choices.front();
    if (protection(choice) == Protection::kAlways) {
      review_prune_ = ReviewPrune::kProtected;
      finish({});
      return;
    }
    const auto full = score(0, choice.full, 0);
    if (!full) return;
    const float gain = *full - focus_initial_;
    if (choice.first_pass ? gain <= 0 : gain < threshold) {
      // A sole locally supported edit can already have a positive full
      // score. Ask for independent confirmation without decoding it again.
      if (gain > 0 && rerank_choices_.size() == 2 &&
          first_strict_choice_ == 1 && rerank_source_ == input.source &&
          rerank_choices_.front().text == input.text &&
          japanese::FullWidthAsciiToHalfWidthAscii(
              rerank_choices_.back().text) == choice.full &&
          rerank_choices_.back().changed.size() == 1 &&
          rerank_choices_.back().changed.front().first == choice.segment &&
          rerank_choices_.back().changed.front().second ==
              groups[choice.segment][choice.rank - 1])
        confirm_scored_pair_ = true;
      review_prune_ = ReviewPrune::kFullScore;
      finish({});
      return;
    }
  } else {
    // Every pass-one edit requires a full score. Keep that prompt hot
    // without changing the order used to rank edits or combine them.
    // Pass-two-only edits still need local evidence before a full request.
    while (state.next_full < state.full_order.size()) {
      const size_t index = state.full_order[state.next_full];
      if (!score(0, state.choices[index].full, index)) return;
      ++state.next_full;
    }
  }

  // Only a fresh full reply establishes that the session screened both
  // the full edit and its local window. Preserve requests for cached or
  // unknown edits. Pass two accepts equality at the threshold.
  const auto ruled_out = [&](const Alternative& edit, bool first_pass) {
    return edit.full_checked &&
           ((first_pass ? edit.whole <= 0 : edit.whole < threshold) ||
            protection(edit) == Protection::kAlways);
  };

  // Pass one: pick the best mean gain among close top-three candidates.
  // Each edit must improve the whole sentence and do at least as well
  // locally. If combined, the full combination must also be verified.
  // Partition and StartContextReview append choices in segment order.
  // Finish ranking a segment before testing its winner: a later choice
  // in the same segment can overturn an otherwise disqualifying edit.
  FocusSentence candidate;
  size_t next = 0;
  // A losing edit can block a competing winner on the sum of scores.
  // Skip the entire pass only when no edit could be accepted.
  bool rejected = std::none_of(
      state.choices.begin(), state.choices.end(), [&](const Alternative& edit) {
        return edit.first_pass && !ruled_out(edit, /*first_pass=*/true);
      });
  for (size_t i = 0; i < groups.size(); ++i) {
    const Alternative* best = nullptr;
    while (next < state.choices.size() && state.choices[next].segment == i) {
      const size_t index = next++;
      const auto& choice = state.choices[index];
      if (!choice.first_pass) continue;
      if (rejected && ruled_out(choice, /*first_pass=*/false)) continue;
      if (!evaluate(index)) return;
      if (choice.whole + choice.partial >
          (best ? best->whole + best->partial : 0.0f)) {
        best = &choice;
      }
    }
    if (rejected) continue;
    if (!best) {
      candidate.text += groups[i].front();
      continue;
    }
    if (best->whole <= 0 || best->partial < best->whole ||
        protected_word(*best) || candidate.changed.size() == 3) {
      candidate.changed.clear();
      rejected = true;
      // No combination can survive. Pass two requires at least the
      // threshold on both scores. Preserve request order if any full
      // score is unknown or still allows a win, including a tie.
      if (std::all_of(state.choices.begin(), state.choices.end(),
                      [&](const Alternative& edit) {
                        const auto it = scores_->find({0, edit.full});
                        return it != scores_->end() &&
                               it->second - focus_initial_ < threshold;
                      })) {
        finish({});
        return;
      }
      continue;
    }
    const auto& word = groups[i][best->rank - 1];
    candidate.text += word;
    candidate.changed.emplace_back(i, word);
  }
  if (!candidate.changed.empty()) {
    const auto total =
        score(0, japanese::FullWidthAsciiToHalfWidthAscii(candidate.text),
              std::nullopt);
    if (!total) return;
    if (*total >= focus_initial_) {
      finish(std::move(candidate));
      return;
    }
  }

  // Pass two: one edit only, with at least tenfold support in BOTH
  // contexts. Rank by the weaker of the two gains.
  const Alternative* best = nullptr;
  float strength = threshold;
  for (size_t i = 0; i < state.choices.size(); ++i) {
    const auto& choice = state.choices[i];
    if (ruled_out(choice, /*first_pass=*/false)) continue;
    if (!evaluate(i)) return;
    const float gain = std::min(choice.whole, choice.partial);
    if (gain >= strength && !protected_word(choice)) {
      best = &choice;
      strength = gain;
    }
  }
  FocusSentence winner;
  if (best) {
    for (size_t i = 0; i < groups.size(); ++i) {
      const auto& word = groups[i][i == best->segment ? best->rank - 1 : 0];
      winner.text += word;
      if (i == best->segment) winner.changed.emplace_back(i, word);
    }
  }
  finish(std::move(winner));
}

}  // namespace mozc::session
