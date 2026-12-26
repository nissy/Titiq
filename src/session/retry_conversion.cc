// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/retry_conversion.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "absl/strings/ascii.h"
#include "absl/strings/match.h"
#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "base/strings/japanese.h"
#include "base/strings/unicode.h"
#include "base/util.h"
#include "engine/retry_segment.h"
#include "session/zenz_verify_fixer.h"
#include "zenz/zenz_token_info.h"

namespace mozc {
namespace session {
namespace {

using ::mozc::engine::RetryAlternative;
using ::mozc::engine::RetryReplacement;
using ::mozc::engine::RetrySegment;
using Tokens = std::vector<zenz::ZenzTokenInfo>;

constexpr size_t kMaxAlternativesPerSegment = 8;
constexpr size_t kMaxChangedTogether = 3;
// Natural log: a text this much less likely than the best is not shown.
constexpr float kFloor = 6.0f;
// The same by Zenz's score of the whole text.
constexpr float kScoreFloor = 8.0f;
// The dictionary's cost is -500 * log(probability).
constexpr float kCostPerNat = 500.0f;

// Of texts without a reading (natural log): this much above the best text of
// the reading typed is clearly better, this much is as good, and a word alone
// is shown down to this.
constexpr float kClearlyBetter = 3.0f;
constexpr float kAsGood = 1.0f;
constexpr float kWordFloor = -1.0f;
// A correction comes first only this much above, a particle when clearly
// better: where what is meant is not found, the text typed is so odd that a
// wrong word is better, too.
constexpr float kFirstCorrection = 10.0f;
// A word alone needs this much more for a key left out or one too many: the
// wrong key is the likelier slip.
constexpr float kWordLengthCost = 1.0f;
constexpr size_t kMaxReadingsShown = 3;
constexpr size_t kMaxReadingsOfAKind = 2;
// Without Zenz, a reading must be this much more likely by the dictionary.
constexpr int kMinCostGain = 2500;

std::string FoldAscii(absl::string_view text) {
  return japanese::FullWidthAsciiToHalfWidthAscii(text);
}

// The same for every width, case and kind of kana.
std::string Normalize(absl::string_view text) {
  return absl::AsciiStrToLower(japanese::KatakanaToHiragana(
      japanese::HalfWidthKatakanaToFullWidthKatakana(FoldAscii(text))));
}

// A word in kana or kanji. The marks among the kana are not one alone.
bool HasJapanese(absl::string_view text) {
  constexpr std::u32string_view kMarks = U"ー・゛゜ｰ･ﾞﾟ";
  for (const char32_t c : Utf8AsChars32(text)) {
    if (kMarks.find(c) != std::u32string_view::npos) continue;
    switch (Util::GetScriptType(c)) {
      case Util::HIRAGANA:
      case Util::KATAKANA:
      case Util::KANJI:
        return true;
      default:
        break;
    }
  }
  return false;
}

bool IsDigit(char32_t c) {
  constexpr std::u32string_view kKanji =
      U"〇零一二三四五六七八九十百千万億兆京"
      U"壱壹弌弐貳貮弍参參弎肆伍陸漆捌玖拾廿佰陌仟阡萬";
  return (U'0' <= c && c <= U'9') ||
         (0x2460 <= c && c <= 0x249B) ||  // circled, (1), 1.
         (0x24EA <= c && c <= 0x24FF) || (0x2776 <= c && c <= 0x2793) ||
         (0x3251 <= c && c <= 0x325F) || (0x32B1 <= c && c <= 0x32BF) ||
         (0x3220 <= c && c <= 0x3229) || (0x3280 <= c && c <= 0x3289) ||
         (0x2160 <= c && c <= 0x217F) ||  // Roman
         (0x2070 <= c && c <= 0x2089) ||  // small
         c == 0xB9 || c == 0xB2 || c == 0xB3 ||
         kKanji.find(c) != std::u32string_view::npos;
}

// The length of the number at `begin`, with what only its style adds: 1,000,
// 0x3e8, 0b11. The text is Normalize()d.
size_t NumberLength(std::u32string_view text, size_t begin) {
  if (!IsDigit(text[begin])) return 0;
  const auto is_ascii_digit = [&](size_t i, bool hex) {
    return i < text.size() && ((U'0' <= text[i] && text[i] <= U'9') ||
                               (hex && U'a' <= text[i] && text[i] <= U'f'));
  };
  size_t end = begin + 1;
  if (text[begin] == U'0' && end < text.size() &&
      (text[end] == U'x' || text[end] == U'b') &&
      is_ascii_digit(end + 1, text[end] == U'x')) {
    const bool hex = text[end] == U'x';
    for (++end; is_ascii_digit(end, hex);) ++end;
    return end - begin;
  }
  while (end < text.size() &&
         (IsDigit(text[end]) ||
          ((text[end] == U',' || text[end] == U'.') &&
           is_ascii_digit(end - 1, false) && is_ascii_digit(end + 1, false)))) {
    ++end;
  }
  return end - begin;
}

// Every number written the same way, or nullopt without one.
std::optional<std::string> WithoutNumberStyle(absl::string_view text) {
  const std::u32string characters = Util::Utf8ToUtf32(text);
  std::string result;
  bool found = false;
  for (size_t i = 0; i < characters.size();) {
    if (const size_t length = NumberLength(characters, i); length > 0) {
      result += '0';
      found = true;
      i += length;
    } else {
      Util::CodepointToUtf8Append(characters[i], &result);
      ++i;
    }
  }
  return found ? std::make_optional(std::move(result)) : std::nullopt;
}

// Whether the alternative is another word, not another look of the same.
bool IsAnotherWord(absl::string_view key, absl::string_view shown,
                   absl::string_view value) {
  if (value.empty()) return false;
  const std::string normalized = Normalize(value);
  if (normalized == Normalize(shown)) return false;
  // Letters, digits, symbols and emoji, and punctuation are not proposed, and
  // stay where they were typed. For a reading in kana (いち shown as 1, すいか
  // as Suica) there are other words.
  if (!HasJapanese(value) || !(HasJapanese(shown) || HasJapanese(key))) {
    return false;
  }
  // The reading itself, in either kana: the list has it.
  if (normalized == Normalize(key)) return false;
  // Another style of the number, but 一 is a word where いち gave 1.
  const auto number = WithoutNumberStyle(normalized);
  return !number || !HasJapanese(shown) ||
         number != WithoutNumberStyle(Normalize(shown));
}

size_t SpanOf(const RetrySegment& segment) {
  return std::max<size_t>(segment.span, 1);
}

// The segments [begin, end) as shown, with `changes` made.
struct Part {
  std::string key;
  std::string text;
  float cost = 0;
};
Part Show(const std::vector<RetrySegment>& segments, size_t begin, size_t end,
          absl::Span<const RetryReplacement> changes) {
  Part part;
  for (size_t i = begin; i < end; ++i) part.key += segments[i].key;
  for (size_t i = begin; i < end;) {
    const auto change =
        std::find_if(changes.begin(), changes.end(),
                     [i](const auto& change) { return change.segment == i; });
    part.text += change != changes.end() ? change->value : segments[i].value;
    part.cost += static_cast<float>(segments[i].cost);
    i += change != changes.end() ? change->span : SpanOf(segments[i]);
  }
  return part;
}

std::string TextWith(const std::vector<RetrySegment>& segments,
                     absl::Span<const RetryReplacement> changes) {
  return Show(segments, 0, segments.size(), changes).text;
}

// How much more likely Zenz finds `alternate` than `original`, at the first
// token where they part. Both are whole texts.
std::optional<float> TokenGain(const Tokens& tokens, absl::string_view original,
                               absl::string_view alternate) {
  const auto [first, unused] = std::mismatch(
      original.begin(), original.end(), alternate.begin(), alternate.end());
  const size_t diff = first - original.begin();
  if (diff >= original.size() || diff >= alternate.size()) return std::nullopt;
  // The texts are in half width, and Zenz can answer in full width.
  size_t pos = 0;
  std::string spelled;
  for (const zenz::ZenzTokenInfo& token : tokens) {
    if (token.bytes.empty() || !std::isfinite(token.logprob)) {
      return std::nullopt;
    }
    spelled += token.bytes;
    if (const size_t end = FoldAscii(spelled).size(); diff >= end) {
      pos = end;
      continue;
    }
    const absl::string_view rest = alternate.substr(pos);
    std::optional<float> best;
    float least = token.logprob;
    for (const auto& other : token.top) {
      if (!std::isfinite(other.logprob)) continue;
      least = std::min(least, other.logprob);
      // Only a token that reaches the difference says something about it.
      const std::string bytes = FoldAscii(other.bytes);
      if (pos + bytes.size() > diff && absl::StartsWith(rest, bytes)) {
        best = std::max(best.value_or(other.logprob), other.logprob);
      }
    }
    // One it does not list is less likely than all it does.
    return best.value_or(least - 1.0f) - token.logprob;
  }
  return std::nullopt;
}

// The check must be of this very text: all but its end mark spell it.
bool IsCheckOf(const Tokens& tokens, absl::string_view folded_text) {
  std::string spelled;
  for (const zenz::ZenzTokenInfo& token : tokens) spelled += token.bytes;
  return !tokens.empty() && tokens.back().bytes.empty() &&
         FoldAscii(spelled) == folded_text;
}

struct Edit {
  RetryReplacement change;
  bool own = false;
  // By the dictionary (natural log), where the word has a cost.
  std::optional<float> likelihood;
  float priority = 0;
};

// Whether a word of `span` segments put at `begin` leaves the user's alone.
bool ReplacesNoFixedWord(const std::vector<RetrySegment>& segments,
                         size_t begin, size_t span) {
  for (size_t i = begin; i < begin + span; i += SpanOf(segments[i])) {
    if (segments[i].fixed) return false;
  }
  return true;
}

void AddEdits(const std::vector<RetrySegment>& segments, size_t begin,
              absl::string_view folded_text, const Tokens* tokens,
              std::vector<Edit>* edits) {
  const RetrySegment& segment = segments[begin];
  std::vector<Edit> words;
  std::map<std::string, size_t> seen;
  // The word shown is one of the segment's words, too: where no other is near
  // the best, the segment keeps it.
  std::optional<float> shown;
  std::optional<float> best;
  for (const RetryAlternative& alternative : segment.alternatives) {
    const size_t span = std::max<size_t>(alternative.span, 1);
    if (span > segments.size() - begin ||
        !ReplacesNoFixedWord(segments, begin, span)) {
      continue;
    }
    // Both words over the same reading.
    size_t end = begin;
    while (end < begin + std::max(span, SpanOf(segment))) {
      end += SpanOf(segments[end]);
    }
    end = std::min(end, segments.size());
    Edit edit{.change = {begin, alternative.value, span},
              .own = alternative.own};
    const Part before = Show(segments, begin, end, {});
    const Part after = Show(segments, begin, end, {&edit.change, 1});
    if (!IsAnotherWord(before.key, before.text, after.text)) continue;
    const std::string normalized = Normalize(after.text);
    const auto [word, added] = seen.emplace(
        WithoutNumberStyle(normalized).value_or(normalized), words.size());
    if (!added) {
      words[word->second].own |= edit.own;
      continue;
    }
    // Relative to the word shown, or to a cost of 0 where it brought none.
    if (alternative.cost != 0) {
      edit.likelihood = (before.cost - after.cost -
                         static_cast<float>(alternative.cost - segment.cost)) /
                        kCostPerNat;
      best = std::max(best.value_or(*edit.likelihood), *edit.likelihood);
    }
    words.push_back(std::move(edit));
  }
  if (segment.cost != 0) {
    shown = 0.0f;
    best = std::max(best.value_or(0.0f), 0.0f);
  }
  // By the dictionary: Zenz knows only the first token, and the お of おくる
  // is that of お佝僂, too.
  std::erase_if(words, [&](const Edit& edit) {
    return !edit.own && edit.likelihood && *edit.likelihood < *best - kFloor;
  });
  // The user's own words take no place from the others.
  size_t rank = 0;
  for (Edit& edit : words) {
    if (rank >= kMaxAlternativesPerSegment && !edit.own) continue;
    const float reference = shown.value_or(best.value_or(0.0f));
    const float dictionary =
        std::clamp(edit.likelihood.value_or(reference) - reference, -8.0f,
                   0.0f) -
        0.25f * static_cast<float>(rank);
    if (!edit.own) ++rank;
    edit.priority = dictionary;
    if (tokens != nullptr) {
      const auto gain =
          TokenGain(*tokens, folded_text,
                    FoldAscii(TextWith(segments, {&edit.change, 1})));
      edit.priority = gain ? *gain + 0.2f * dictionary : dictionary - 1.0f;
    }
    edits->push_back(std::move(edit));
  }
}

// Whether two texts replace a word in the same place.
bool InOnePlace(const std::vector<RetrySegment>& segments,
                const RetryReplacement& a, const RetryReplacement& b) {
  const auto end = [&](const RetryReplacement& change) {
    return change.segment +
           std::max(change.span, SpanOf(segments[change.segment]));
  };
  return a.segment < end(b) && b.segment < end(a);
}

bool IsOneWord(const std::vector<RetrySegment>& segments) {
  size_t words = 0;
  for (size_t i = 0; i < segments.size(); i += SpanOf(segments[i])) {
    if (HasJapanese(segments[i].key) || HasJapanese(segments[i].value)) {
      ++words;
    }
  }
  return words <= 1;
}

}  // namespace

std::string RetryText(const std::vector<RetrySegment>& segments) {
  return TextWith(segments, {});
}

std::string RetryTextWith(const std::vector<RetrySegment>& segments,
                          const RetryReplacement& change) {
  return TextWith(segments, {&change, 1});
}

std::vector<RetryProposal> ProposeRetries(
    const std::vector<RetrySegment>& segments, const Tokens* tokens) {
  const std::string text = RetryText(segments);
  const std::string folded = FoldAscii(text);
  if (tokens != nullptr && !IsCheckOf(*tokens, folded)) tokens = nullptr;

  std::vector<Edit> edits;
  for (size_t i = 0; i < segments.size(); i += SpanOf(segments[i])) {
    AddEdits(segments, i, folded, tokens, &edits);
  }
  std::stable_sort(
      edits.begin(), edits.end(),
      [](const Edit& a, const Edit& b) { return a.priority > b.priority; });

  std::vector<RetryProposal> proposals;
  std::set<std::string> texts{Normalize(text)};
  for (Edit& edit : edits) {
    // Those Zenz is to be asked about have its whole answer to come.
    if (tokens == nullptr && !edit.own &&
        edit.priority < edits.front().priority - kFloor) {
      continue;
    }
    std::string with = TextWith(segments, {&edit.change, 1});
    if (texts.insert(Normalize(with)).second) {
      proposals.push_back(
          {std::move(with), {std::move(edit.change)}, edit.own});
    }
  }
  return proposals;
}

std::optional<float> RetryScore(const Tokens& tokens, absl::string_view text) {
  if (!IsCheckOf(tokens, FoldAscii(text))) return std::nullopt;
  const float score = ZenzVerifyTotal(tokens);
  return std::isfinite(score) ? std::make_optional(score) : std::nullopt;
}

std::optional<RetryProposal> JoinRetries(
    const std::vector<RetrySegment>& segments,
    absl::Span<const ScoredRetry> retries, float shown_score) {
  std::vector<ScoredRetry> better;
  for (const ScoredRetry& retry : retries) {
    if (retry.score > shown_score) better.push_back(retry);
  }
  std::stable_sort(
      better.begin(), better.end(),
      [](const auto& a, const auto& b) { return a.score > b.score; });
  RetryProposal joined;
  for (const ScoredRetry& retry : better) {
    const RetryReplacement& change = retry.proposal->changes.front();
    if (joined.changes.size() < kMaxChangedTogether &&
        std::none_of(joined.changes.begin(), joined.changes.end(),
                     [&](const RetryReplacement& other) {
                       return InOnePlace(segments, change, other);
                     })) {
      joined.changes.push_back(change);
    }
  }
  if (joined.changes.size() < 2) return std::nullopt;
  std::sort(joined.changes.begin(), joined.changes.end(),
            [](const auto& a, const auto& b) { return a.segment < b.segment; });
  joined.text = TextWith(segments, joined.changes);
  return joined;
}

std::vector<size_t> OrderRetries(const std::vector<RetrySegment>& segments,
                                 absl::Span<const ScoredRetry> retries,
                                 float shown_score) {
  const bool one_word = IsOneWord(segments);
  std::vector<size_t> order;
  for (size_t i = 0; i < retries.size(); ++i) {
    const auto& [proposal, score] = retries[i];
    // Of the texts with another word in this place, and the one shown.
    float best = shown_score;
    for (const auto& [other, other_score] : retries) {
      if (proposal->changes.size() == 1 && other->changes.size() == 1 &&
          InOnePlace(segments, proposal->changes[0], other->changes[0])) {
        best = std::max(best, other_score);
      }
    }
    if (one_word || proposal->own || score > shown_score ||
        score >= best - kScoreFloor) {
      order.push_back(i);
    }
  }
  std::stable_sort(order.begin(), order.end(), [&](size_t a, size_t b) {
    return retries[a].score > retries[b].score;
  });
  return order;
}

bool IsOneWordCorrection(const bool has_letters, const size_t segments,
                         const size_t correction_segments) {
  // The letters break up the reading typed.
  return correction_segments <= 1 || (!has_letters && segments <= 1);
}

std::optional<float> RetryTextScore(const Tokens& tokens,
                                    const absl::string_view text) {
  const std::optional<float> total = RetryScore(tokens, text);
  if (!total) return std::nullopt;
  return *total - tokens.back().logprob;
}

std::vector<PlacedReading> PlaceReadings(
    const absl::Span<const ScoredReading> readings, const float reference,
    const ReadingsFirst& first) {
  using Place = PlacedReading::Place;
  // One text not known could be the better one: none of its kind comes first.
  bool corrections_known = true;
  bool particles_known = true;
  for (const ScoredReading& reading : readings) {
    const ReadingProposal& proposal = *reading.proposal;
    bool& known =
        proposal.change.particle ? particles_known : corrections_known;
    known &= reading.score.has_value() &&
             (!proposal.has_letters || reading.typed_score.has_value());
  }
  const auto score = [&](const size_t i) {
    const ReadingProposal& proposal = *readings[i].proposal;
    const bool costs =
        proposal.one_word && !proposal.has_letters && proposal.changes_length;
    return *readings[i].score - (costs ? kWordLengthCost : 0);
  };
  std::vector<size_t> order;
  for (size_t i = 0; i < readings.size(); ++i) {
    if (readings[i].score) order.push_back(i);
  }
  std::stable_sort(order.begin(), order.end(),
                   [&](size_t a, size_t b) { return score(a) > score(b); });

  std::vector<PlacedReading> placed;
  size_t corrections = 0;
  size_t particles = 0;
  bool as_good_placed = false;
  for (const size_t i : order) {
    const ReadingProposal& proposal = *readings[i].proposal;
    const bool particle = proposal.change.particle;
    size_t& of_kind = particle ? particles : corrections;
    if (placed.size() == kMaxReadingsShown || of_kind == kMaxReadingsOfAKind) {
      continue;
    }
    const float gain = score(i) - reference;
    if (proposal.has_letters &&
        !(readings[i].typed_score &&
          *readings[i].score - *readings[i].typed_score >= kClearlyBetter)) {
      continue;
    }
    PlacedReading reading{.index = i, .place = Place::kAfterBest};
    if (proposal.one_word &&
        !(proposal.has_letters && gain >= kClearlyBetter)) {
      if (gain < kWordFloor) continue;
    } else if (gain >= kClearlyBetter) {
      reading.clear = true;
      const bool may_be_first = particle               ? first.particles
                                : proposal.one_word    ? first.word_with_letters
                                : proposal.has_letters ? first.letters
                                                       : first.kana;
      if (may_be_first &&
          (particle ? particles_known
                    : corrections_known && gain >= kFirstCorrection)) {
        reading.place = Place::kFirst;
        reading.before_fix = proposal.has_letters && placed.empty();
      }
    } else if (gain >= kAsGood && !as_good_placed) {
      as_good_placed = true;
      reading.place = Place::kAfterSecond;
    } else {
      continue;
    }
    ++of_kind;
    placed.push_back(reading);
  }
  return placed;
}

std::vector<PlacedReading> PlaceReadingsByDictionary(
    const absl::Span<const ReadingProposal> readings) {
  std::optional<size_t> best;
  for (size_t i = 0; i < readings.size(); ++i) {
    if (readings[i].change.particle || readings[i].has_letters ||
        -readings[i].cost < kMinCostGain) {
      continue;
    }
    if (!best || readings[i].cost < readings[*best].cost) best = i;
  }
  if (!best) return {};
  return {{.index = *best, .place = PlacedReading::Place::kAfterSecond}};
}

std::vector<RetryChoice> ArrangeRetries(
    const std::vector<bool>& own,
    const absl::Span<const PlacedReading> readings, size_t room) {
  using Place = PlacedReading::Place;
  std::vector<bool> takes_text(own.size());
  std::vector<bool> takes_reading(readings.size());
  const auto take = [&room](std::vector<bool>& taken, const size_t i) {
    if (room == 0 || taken[i]) return;
    taken[i] = true;
    --room;
  };
  if (!own.empty()) take(takes_text, 0);
  const auto clear =
      std::find_if(readings.begin(), readings.end(),
                   [](const PlacedReading& reading) { return reading.clear; });
  if (clear != readings.end()) take(takes_reading, clear - readings.begin());
  size_t favored = 0;
  for (size_t i = 0; i < own.size() && favored < kMaxFavoredOwnRetries; ++i) {
    if (!own[i]) continue;
    ++favored;
    take(takes_text, i);
  }
  for (const bool is_clear : {true, false}) {
    for (size_t i = 0; i < readings.size(); ++i) {
      if (readings[i].clear == is_clear) take(takes_reading, i);
    }
  }
  for (size_t i = 0; i < own.size(); ++i) take(takes_text, i);

  std::vector<RetryChoice> order;
  const auto put = [&](const Place place) {
    for (size_t i = 0; i < readings.size(); ++i) {
      if (takes_reading[i] && readings[i].place == place) {
        order.push_back({.reading = true, .index = readings[i].index});
      }
    }
  };
  size_t texts = 0;
  put(Place::kFirst);
  for (size_t i = 0; i < own.size(); ++i) {
    if (!takes_text[i]) continue;
    order.push_back({.reading = false, .index = i});
    if (++texts == 1) put(Place::kAfterBest);
    if (texts == 2) put(Place::kAfterSecond);
  }
  if (texts < 1) put(Place::kAfterBest);
  if (texts < 2) put(Place::kAfterSecond);
  return order;
}

}  // namespace session
}  // namespace mozc
