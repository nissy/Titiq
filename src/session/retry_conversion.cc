// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/retry_conversion.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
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
// The dictionary's cost is -500 * log(probability).
constexpr float kCostPerNat = 500.0f;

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
  size_t pos = 0;
  for (const zenz::ZenzTokenInfo& token : tokens) {
    if (token.bytes.empty() || !std::isfinite(token.logprob)) {
      return std::nullopt;
    }
    if (diff >= pos + token.bytes.size()) {
      pos += token.bytes.size();
      continue;
    }
    const absl::string_view rest = alternate.substr(pos);
    std::optional<float> best;
    float least = token.logprob;
    for (const auto& other : token.top) {
      if (!std::isfinite(other.logprob)) continue;
      least = std::min(least, other.logprob);
      // Only a token that reaches the difference says something about it.
      if (pos + other.bytes.size() > diff &&
          absl::StartsWith(rest, other.bytes)) {
        best = std::max(best.value_or(other.logprob), other.logprob);
      }
    }
    // One it does not list is less likely than all it does.
    return best.value_or(least - 1.0f) - token.logprob;
  }
  return std::nullopt;
}

// The check must be of this very text: all but its end mark spell it.
bool IsCheckOf(const Tokens& tokens, absl::string_view text) {
  std::string spelled;
  for (const zenz::ZenzTokenInfo& token : tokens) spelled += token.bytes;
  return spelled == text;
}

struct Edit {
  RetryReplacement change;
  float priority = 0;
  // How much more likely than the word shown the dictionary finds it. The
  // priority has a bound on this, for the order only.
  float cost_gain = 0;
  // Zenz finds it more likely than the word shown.
  bool preferred = false;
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
  std::set<std::string> seen;
  size_t rank = 0;
  const size_t first = edits->size();
  // The word shown is one of the segment's words, too: where no other is near
  // the best, the segment keeps it.
  float best = 0;
  for (const RetryAlternative& alternative : segment.alternatives) {
    const size_t span = std::max<size_t>(alternative.span, 1);
    if (rank >= kMaxAlternativesPerSegment) break;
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
    Edit edit{.change = {begin, alternative.value, span}};
    const Part before = Show(segments, begin, end, {});
    Part after = Show(segments, begin, end, {&edit.change, 1});
    after.cost += static_cast<float>(alternative.cost - segment.cost);
    const std::string normalized = Normalize(after.text);
    if (!IsAnotherWord(before.key, before.text, after.text) ||
        !seen.insert(WithoutNumberStyle(normalized).value_or(normalized))
             .second) {
      continue;
    }
    edit.cost_gain = (before.cost - after.cost) / kCostPerNat;
    best = std::max(best, edit.cost_gain);
    const float dictionary = std::clamp(edit.cost_gain, -8.0f, 0.0f) -
                             0.25f * static_cast<float>(rank);
    ++rank;
    edit.priority = dictionary;
    if (tokens != nullptr) {
      const auto gain =
          TokenGain(*tokens, folded_text,
                    FoldAscii(TextWith(segments, {&edit.change, 1})));
      edit.preferred = gain && *gain > 0.0f;
      edit.priority = gain ? *gain + 0.2f * dictionary : dictionary - 1.0f;
    }
    edits->push_back(std::move(edit));
  }
  // By the dictionary: Zenz knows only the first token, and the お of おくる
  // is that of お佝僂, too.
  edits->erase(std::remove_if(edits->begin() + first, edits->end(),
                              [best](const Edit& edit) {
                                return edit.cost_gain < best - kFloor;
                              }),
               edits->end());
}

}  // namespace

std::string RetryText(const std::vector<RetrySegment>& segments) {
  return TextWith(segments, {});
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
  const auto add = [&](std::vector<RetryReplacement> changes) {
    RetryProposal proposal{TextWith(segments, changes), std::move(changes)};
    if (texts.insert(Normalize(proposal.text)).second) {
      proposals.push_back(std::move(proposal));
    }
  };

  // Where Zenz prefers another word in several places, they change together
  // first.
  std::vector<RetryReplacement> together;
  for (const Edit& edit : edits) {
    const size_t begin = edit.change.segment;
    const bool overlaps =
        std::any_of(together.begin(), together.end(), [&](const auto& other) {
          const auto end = [&](size_t i, size_t span) {
            return i + std::max(span, SpanOf(segments[i]));
          };
          return begin < end(other.segment, other.span) &&
                 other.segment < end(begin, edit.change.span);
        });
    if (edit.preferred && !overlaps && together.size() < kMaxChangedTogether) {
      together.push_back(edit.change);
    }
  }
  if (together.size() >= 2) {
    std::sort(
        together.begin(), together.end(),
        [](const auto& a, const auto& b) { return a.segment < b.segment; });
    add(std::move(together));
  }
  for (Edit& edit : edits) {
    if (edit.priority < edits.front().priority - kFloor) break;
    add({std::move(edit.change)});
  }
  return proposals;
}

}  // namespace session
}  // namespace mozc
