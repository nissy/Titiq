// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/zenz_verify_fixer.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "absl/algorithm/container.h"
#include "absl/strings/match.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/strings/strip.h"
#include "base/number_util.h"
#include "base/strings/japanese.h"
#include "base/util.h"
#include "converter/particle_reading.h"
#include "prediction/number_decoder.h"
#include "zenz/kana_stem.h"
#include "zenz/zenz_token_info.h"
#include "zenz/zenz_wire_protocol.h"

namespace mozc::session {
namespace {

constexpr float kStrongPreference = 3.0f;

// The byte length of the UTF-8 character at the start of `text`; 0 when it
// is not a whole character (a token may hold part of one).
size_t WholeCharLen(absl::string_view text) {
  if (text.empty()) {
    return 0;
  }
  const unsigned char lead = static_cast<unsigned char>(text[0]);
  const size_t length = lead < 0x80          ? 1
                        : (lead >> 5) == 0x6 ? 2
                        : (lead >> 4) == 0xE ? 3
                        : (lead >> 3) == 0x1E ? 4
                                              : 0;
  if (length == 0 || length > text.size()) {
    return 0;
  }
  for (size_t i = 1; i < length; ++i) {
    if ((static_cast<unsigned char>(text[i]) >> 6) != 0x2) {
      return 0;
    }
  }
  return length;
}

// The bytes of `text` up to its last whole UTF-8 character.
absl::string_view WholeChars(absl::string_view text) {
  size_t end = 0;
  while (end < text.size()) {
    const size_t length = WholeCharLen(text.substr(end));
    if (length == 0) {
      break;
    }
    end += length;
  }
  return text.substr(0, end);
}

std::string Fold(absl::string_view text) {
  return japanese::FullWidthAsciiToHalfWidthAscii(WholeChars(text));
}

// Whether a token `alt` goes on with the sentence's `rest`.
bool Continues(absl::string_view alt, absl::string_view rest) {
  if (alt.empty()) {
    return false;
  }
  if (absl::StartsWith(rest, alt) ||
      (!rest.empty() && absl::StartsWith(alt, rest))) {
    return true;
  }
  const std::string folded = Fold(alt);
  return !folded.empty() &&
         absl::StartsWith(Fold(rest.substr(0, alt.size() + 3)), folded);
}

std::string FirstChar(absl::string_view bytes) {
  const absl::string_view whole = WholeChars(bytes);
  if (whole.empty()) {
    return "";
  }
  return std::string(whole.substr(0, WholeCharLen(whole)));
}

bool IsAsciiDigitChar(absl::string_view ch) {
  return ch.size() == 1 && ch[0] >= '0' && ch[0] <= '9';
}

// Full and half width ASCII count as the same: the rewriters set the width.
bool SameTextPrefix(absl::string_view value, absl::string_view prefix) {
  return absl::StartsWith(Fold(value), Fold(prefix));
}

enum class MissingContinuation { kLeastReported, kScoredToken };

std::optional<ZenzVerifyDisagreement> FindDisagreement(
    const std::vector<zenz::ZenzTokenInfo>& tokens, absl::string_view sentence,
    float threshold, const ZenzProtectedRanges& protected_ranges,
    const ZenzProtectedRanges& collocations, MissingContinuation fallback,
    std::optional<ZenzVerifyDisagreement>* weak = nullptr) {
  if (tokens.empty()) {
    return std::nullopt;
  }
  size_t spelled = 0;
  for (size_t i = 0; i + 1 < tokens.size(); ++i) {
    spelled += tokens[i].bytes.size();
  }
  if (spelled != sentence.size()) {
    return std::nullopt;
  }
  size_t pos = 0;
  for (size_t i = 0; i + 1 < tokens.size(); ++i) {
    const zenz::ZenzTokenInfo& step = tokens[i];
    const absl::string_view rest = sentence.substr(pos);
    // The character the token starts in (a token may start inside one).
    const size_t at_char = Util::CharsLen(WholeChars(sentence.substr(0, pos)));
    pos += step.bytes.size();
    if (absl::c_any_of(protected_ranges, [&](const auto& range) {
          return range.first <= at_char && at_char < range.second;
        })) {
      continue;
    }
    // No end of the text in the middle of the sentence.
    std::vector<const zenz::ZenzTokenAlternative*> tops;
    for (const zenz::ZenzTokenAlternative& c : step.top) {
      if (!c.bytes.empty()) {
        tops.push_back(&c);
      }
    }
    if (tops.empty() || Continues(tops.front()->bytes, rest)) {
      continue;
    }
    // Prefer the best continuation, even when token boundaries differ.
    // A compound has an exact, finite score from Spells even off the list.
    std::optional<float> seen;
    float least = 0.0f;
    for (const zenz::ZenzTokenAlternative& c : step.top) {
      least = std::min(least, c.logprob);
      if (Continues(c.bytes, rest)) {
        seen = std::max(seen.value_or(c.logprob), c.logprob);
      }
    }
    const float path = seen.value_or(
        fallback == MissingContinuation::kScoredToken ? step.logprob : least);
    const float margin = tops.front()->logprob - path;
    const bool promoted = absl::c_any_of(collocations, [&](const auto& range) {
      return range.first <= at_char && at_char < range.second;
    });
    const float minimum =
        promoted ? std::max(threshold, kStrongPreference) : threshold;
    if (margin < minimum) {
      // Keep the first weaker suggestion only in case the ordinary scan
      // finds no actionable disagreement anywhere in the sentence.
      constexpr float kBoundaryMargin = 0.5f;
      if (weak && !*weak && margin >= kBoundaryMargin) {
        weak->emplace(
            ZenzVerifyDisagreement{sentence.size() - rest.size(),
                                   margin,
                                   {{FirstChar(tops.front()->bytes), margin}}});
      }
      continue;
    }
    ZenzVerifyDisagreement found;
    found.offset = sentence.size() - rest.size();
    found.margin = margin;
    for (const zenz::ZenzTokenAlternative* c : tops) {
      if (Continues(c->bytes, rest) || c->logprob - path < minimum) {
        continue;
      }
      std::string ch = FirstChar(c->bytes);
      if (ch.empty() ||
          absl::c_any_of(found.choices,
                         [&](const auto& choice) { return choice.first == ch; })) {
        continue;
      }
      found.choices.emplace_back(std::move(ch), c->logprob - path);
    }
    return found;
  }
  return std::nullopt;
}

}  // namespace

std::optional<ZenzVerifyDisagreement> FindZenzVerifyDisagreement(
    const std::vector<zenz::ZenzTokenInfo>& tokens, absl::string_view sentence,
    float threshold, const ZenzProtectedRanges& protected_ranges,
    const ZenzProtectedRanges& collocations) {
  return FindDisagreement(tokens, sentence, threshold, protected_ranges,
                          collocations, MissingContinuation::kLeastReported);
}

float ZenzVerifyTotal(const std::vector<zenz::ZenzTokenInfo>& tokens) {
  float total = 0.0f;
  for (const zenz::ZenzTokenInfo& token : tokens) {
    total += token.logprob;
  }
  return total;
}

ZenzVerifyFixer::ZenzVerifyFixer(std::string sentence, float threshold,
                                 ZenzProtectedRanges protected_ranges,
                                 bool enable_review,
                                 ZenzProtectedRanges collocations)
    : original_(sentence),
      threshold_(threshold),
      sentence_(std::move(sentence)),
      initial_collocations_(std::move(collocations)),
      protected_(std::move(protected_ranges)) {
  if (enable_review) scores_.emplace();
  if (sentence_.empty()) {
    Finish(Stop::kPassed);
  }
}

void ZenzVerifyFixer::DraftDigits(absl::string_view reading) {
  if (!NeedsDigitDraft()) return;
  draft_attempted_ = true;
  if (reading.empty()) return;
  using prediction::NumberDecoder;
  const auto results = NumberDecoder::Decode(reading);
  for (const auto& result : results) {
    const auto& text = result.candidate;
    const size_t n = text.find_first_not_of("0123456789");
    const auto number = std::string_view(text).substr(0, n);
    if (number.size() > digit_draft_.size() + 1 &&
        number.size() <= kMaxNumberDigits + 1 &&
        number.front() == pending_text_.back()) {
      digit_draft_ = number.substr(1);
    }
  }
  if (!protected_.empty() || !kept_spellings_.empty()) return;
  std::string series;
  for (int count = 0; count < 3 && !reading.empty(); ++count) {
    std::optional<prediction::NumberDecoderResult> best;
    for (size_t n = 2; n <= 12; ++n) {
      const auto key = Util::Utf8SubString(reading, 0, n);
      for (const auto& part : NumberDecoder::Decode(key)) {
        if (part.is_counter_suffix &&
            part.consumed_key_byte_len == key.size() &&
            part.candidate.find_first_of("0123456789") == 0) {
          best = part;
          break;
        }
      }
      if (key.size() == reading.size()) break;
    }
    if (!best) break;
    series += best->candidate;
    if (series.front() != pending_text_.back() ||
        Util::CharsLen(series) > kMaxNumberDigits + 1)
      break;
    // A multi-character counter can span several conversion segments.
    // Predict it together with the remaining digits, using the same
    // per-token agreement check and retry as for a sequence of counts.
    const auto suffix = series.find_first_not_of("0123456789");
    if (count > 0 ||
        (suffix != series.npos && suffix > 1 &&
         Util::CharsLen(absl::string_view(series).substr(suffix)) > 1))
      digit_draft_ = series.substr(1);
    reading.remove_prefix(best->consumed_key_byte_len);
    if (reading.empty()) break;
  }
}

ZenzVerifyFixer::Step ZenzVerifyFixer::NextStep() const {
  switch (phase_) {
    case Phase::kVerifySentence:
      // Zenz writes ASCII in half width.
      return {Step::Kind::kVerify,
              japanese::FullWidthAsciiToHalfWidthAscii(sentence_)};
    case Phase::kReadDigits:
      return {Step::Kind::kVerify, pending_text_ + digit_draft_};
    case Phase::kConvert:
      return {Step::Kind::kConvert, pending_text_};
    case Phase::kDone:
      break;
  }
  return {};
}

SurfacePrefixConstraint ZenzVerifyFixer::SuggestionConstraint(
    bool short_without_context) const {
  if (phase_ != Phase::kConvert) return {};
  // A margin of 3 corresponds to about 20:1 in token likelihood. The
  // proposal may differ from the first choice if that choice had no path.
  using Check = SurfacePrefixConstraint::SpellingCheck;
  const float margin = choices_[choice_].second;
  const bool check_whole = short_without_context || margin < kStrongPreference;
  return {.prefix = pending_text_,
          .keep_kanji_words = short_without_context,
          .purpose = SurfacePrefixConstraint::Purpose::kCheckSuggestion,
          .reviewed_value = sentence_,
          .spelling_check = check_whole ? Check::kBoth : Check::kWord,
          .strong_split_evidence = !short_without_context &&
                                   std::isfinite(margin) &&
                                   margin >= 2 * kStrongPreference};
}

namespace {
using Tokens = std::vector<zenz::ZenzTokenInfo>;

bool Spells(const Tokens& tokens, absl::string_view expected) {
  if (tokens.size() < 2 || !tokens.back().bytes.empty() ||
      !std::isfinite(ZenzVerifyTotal(tokens))) {
    return false;
  }
  for (size_t i = 0; i + 1 < tokens.size(); ++i) {
    if (tokens[i].bytes.empty() ||
        !absl::StartsWith(expected, tokens[i].bytes)) {
      return false;
    }
    expected.remove_prefix(tokens[i].bytes.size());
  }
  return expected.empty();
}

bool CompleteWordScore(const Tokens& tokens, absl::string_view value) {
  return Spells(tokens, value) && absl::c_all_of(tokens, [](const auto& token) {
           if (token.bytes.empty()) return true;  // EOS
           bool has_text = false;
           for (const auto& choice : token.top) {
             if (!std::isfinite(choice.logprob)) return false;
             if (!choice.bytes.empty()) has_text = true;
           }
           return has_text;
         });
}

struct Edit {
  float priority;
  size_t segment;
  std::string word;
};

// Compare at a token boundary inside both spellings of this segment.
// A differing byte inside a UTF-8 character is not a token boundary.
std::optional<float> LocalGain(const Tokens& tokens, absl::string_view original,
                               absl::string_view alternate, size_t end,
                               float minimum = 1.0f) {
  size_t pos = 0;
  while (pos < end && pos < alternate.size() &&
         original[pos] == alternate[pos]) {
    ++pos;
  }
  if (pos >= end || pos == alternate.size()) return std::nullopt;
  pos = WholeChars(original.substr(0, pos)).size();
  const auto rest = alternate.substr(pos);
  for (const auto& token : tokens) {
    if (pos < token.bytes.size()) {
      if (pos != 0) return std::nullopt;
      std::optional<float> best;
      for (const auto& alt : token.top) {
        const float gain = alt.logprob - token.logprob;
        if (!alt.bytes.empty() && std::isfinite(gain) && gain >= minimum &&
            absl::StartsWith(rest, alt.bytes) && (!best || gain > *best)) {
          best = gain;
        }
      }
      return best;
    }
    pos -= token.bytes.size();
  }
  return std::nullopt;
}

std::vector<Edit> FocusEdits(const ZenzVerifyFixer::Groups& groups,
                             const ZenzProtectedRanges& ranges,
                             const Tokens& tokens, const std::string& text,
                             float minimum = 1.0f) {
  std::vector<Edit> edits;
  const std::string original = Fold(text);
  std::set<std::string> seen{original};
  size_t offset = 0;
  size_t chars = 0;
  size_t folded = 0;
  for (size_t i = 0; i < groups.size(); ++i) {
    const auto& group = groups[i];
    if (group.empty() || text.compare(offset, group[0].size(), group[0]) != 0) {
      return {};
    }
    const size_t end = chars + Util::CharsLen(group[0]);
    const size_t next = offset + group[0].size();
    const size_t folded_end = folded + Fold(group[0]).size();
    if (!absl::c_any_of(ranges, [&](const auto& r) {
          return r.first < end && chars < r.second;
        })) {
      size_t eligible = 0;
      for (size_t j = 1; j < group.size() && j < 8; ++j) {
        if (group[j].empty()) continue;
        ++eligible;
        std::string alt = original;
        const auto word = Fold(group[j]);
        alt.replace(folded, folded_end - folded, word);
        if (!seen.insert(alt).second) continue;
        if (auto gain = LocalGain(tokens, original, alt,
                                  std::min(folded_end, folded + word.size()),
                                  minimum)) {
          edits.push_back({*gain - 0.15f * (eligible - 1), i, group[j]});
        }
      }
    }
    offset = next;
    chars = end;
    folded = folded_end;
  }
  if (offset != text.size()) return {};
  std::stable_sort(
      edits.begin(), edits.end(),
      [](const Edit& a, const Edit& b) { return a.priority > b.priority; });
  if (edits.size() > 12) edits.resize(12);
  return edits;
}

std::vector<ZenzVerifyFixer::FocusSentence> FocusSentences(
    const ZenzVerifyFixer::Groups& groups, const std::vector<Edit>& edits,
    const std::string& base) {
  if (edits.empty()) return {};
  using Plan = std::vector<size_t>;
  std::vector<std::pair<float, Plan>> combos;
  for (size_t a = 0; a < edits.size(); ++a) {
    for (size_t b = a + 1; b < edits.size(); ++b) {
      const size_t left = std::min(edits[a].segment, edits[b].segment);
      const size_t right = std::max(edits[a].segment, edits[b].segment);
      if (left == right || right - left > 3) continue;
      const float pair =
          edits[a].priority + 0.15f * (edits[a].priority + edits[b].priority);
      combos.push_back({pair, {a, b}});
      for (size_t c = b + 1; c < edits.size(); ++c) {
        const size_t at = edits[c].segment;
        if (at != left && at != right &&
            std::max(right, at) - std::min(left, at) <= 3) {
          combos.push_back({pair + 0.15f * edits[c].priority, {a, b, c}});
        }
      }
    }
  }
  std::stable_sort(
      combos.begin(), combos.end(),
      [](const auto& a, const auto& b) { return a.first > b.first; });
  std::vector<ZenzVerifyFixer::FocusSentence> result;
  std::set<std::string> seen{Fold(base)};
  auto add = [&](const Plan& plan) {
    if (result.size() >= 4) return;
    std::string text;
    for (size_t i = 0; i < groups.size(); ++i) {
      const std::string* word = &groups[i].front();
      for (const size_t j : plan) {
        if (edits[j].segment == i) word = &edits[j].word;
      }
      text += *word;
    }
    if (seen.insert(Fold(text)).second) {
      auto& choice = result.emplace_back();
      choice.text = std::move(text);
      for (const size_t j : plan) {
        choice.priority += edits[j].priority;
        choice.changed.emplace_back(edits[j].segment, edits[j].word);
      }
    }
  };
  add({0});
  for (size_t i = 0; i < combos.size() && i < 2; ++i) add(combos[i].second);
  for (size_t i = 1; i < edits.size(); ++i) add({i});
  for (size_t i = 2; i < combos.size(); ++i) add(combos[i].second);
  // Try compatible edits together first when their combined local
  // evidence is strongest. Equal scores keep the shortlist order.
  std::stable_sort(
      result.begin(), result.end(),
      [](const auto& a, const auto& b) { return a.priority > b.priority; });
  return result;
}

// Inspect only the changed span. Digits outside it (dates, units etc.)
// must not prevent an unrelated correction. Never replace a numeric span,
// introduce digits, change ASCII identifiers, or change only kana spelling.
bool SafeEdit(std::u32string_view from, std::u32string_view to) {
  const auto ideograph = [](char32_t c) {
    return Util::GetScriptType(c) == Util::KANJI || c == U'々';
  };
  const auto japanese = [&](char32_t c) {
    return ideograph(c) || Util::GetScriptType(c) == Util::HIRAGANA ||
           Util::GetScriptType(c) == Util::KATAKANA || c == U'ー';
  };
  return !from.empty() && !to.empty() &&
         from.find_first_not_of(kReviewNumberChars) != from.npos &&
         to.find_first_of(kReviewNumberChars) == to.npos &&
         std::all_of(from.begin(), from.end(),
                     [&](char32_t c) {
                       return japanese(c) || (c >= U'0' && c <= U'9');
                     }) &&
         std::all_of(to.begin(), to.end(), japanese) &&
         std::any_of(to.begin(), to.end(), ideograph);
}

struct Difference {
  size_t left;
  size_t right;
};

Difference ChangedSpan(std::u32string_view a, std::u32string_view b) {
  size_t left = 0;
  while (!a.empty() && !b.empty() && a.front() == b.front()) {
    a.remove_prefix(1);
    b.remove_prefix(1);
    ++left;
  }
  while (!a.empty() && !b.empty() && a.back() == b.back()) {
    a.remove_suffix(1);
    b.remove_suffix(1);
  }
  return {left, left + a.size()};
}

// Only an exact dictionary path may undo an ASCII spelling generated
// during verification. Never synthesize a new kana substitute.
bool RestoreKana(const ZenzVerifyFixer::Groups& groups,
                 std::u32string_view original, size_t left, size_t right,
                 std::u32string_view from, std::u32string_view to) {
  if (to.size() < 2 || from.size() < 2) return false;
  const auto hiragana = [](char32_t c) {
    return Util::GetScriptType(c) == Util::HIRAGANA;
  };
  if (right == original.size() || !hiragana(original[right])) return false;
  size_t offset = 0;
  bool starts_word = false;
  size_t boundaries = 0;
  for (const auto& group : groups) {
    starts_word |= offset == left;
    if (left < offset && offset < right) ++boundaries;
    offset += Util::CharsLen(group.front());
  }
  // A lowercase word followed by unchanged hiragana. Do not
  // reinterpret acronyms, mixed identifiers or parts of a longer token.
  if (starts_word && boundaries == 0 && from.size() >= 3 &&
      (left == 0 || hiragana(original[left - 1])) &&
      std::all_of(from.begin(), from.end(),
                  [](char32_t c) { return c >= U'a' && c <= U'z'; })) {
    return std::all_of(to.begin(), to.end(), [](char32_t c) {
      return Util::GetScriptType(c) == Util::KATAKANA || c == U'ー';
    });
  }
  // A generated digit and counter can absorb the end of one segment
  // and the start of the next. Require continuous hiragana on both sides:
  // even an ambiguous counter can be a genuine quantity after a noun.
  const bool split =
      !starts_word && boundaries == 1 && from.size() == 2 &&
      from.front() >= U'0' && from.front() <= U'9' &&
      Util::GetScriptType(from.back()) == Util::KANJI &&
      kReviewNumberChars.find(from.back()) == kReviewNumberChars.npos &&
      left > 0 && hiragana(original[left - 1]) &&
      std::all_of(to.begin(), to.end(), hiragana);
  if (!split) return false;
  // The same boundary also occurs in genuine counts and dates. Use the
  // counter rules from digit prediction, including ambiguous readings.
  const auto reading = Util::Utf32ToUtf8(to);
  for (const auto& part : prediction::NumberDecoder::Decode(reading)) {
    if (part.is_counter_suffix && part.consumed_key_byte_len == reading.size())
      return false;
  }
  return true;
}

// A kanji numeral at the start of an ordinary dictionary compound
// can be part of its spelling. Never reinterpret a run of numerals,
// a digit, or an isolated counter as such a compound.
bool LexicalNumeral(std::u32string_view prefix, std::u32string_view before,
                    std::u32string_view after, std::u32string_view suffix) {
  // Expanding protection must not also admit new lexical substitutions.
  constexpr std::u32string_view lexical_digits =
      U"〇一二三四五六七八九十百千万億兆";
  const auto ordinary = [](char32_t c) {
    return Util::GetScriptType(c) == Util::KANJI &&
           kReviewNumberChars.find(c) == kReviewNumberChars.npos;
  };
  return (prefix.empty() ||
          kReviewNumberChars.find(prefix.back()) == kReviewNumberChars.npos) &&
         !before.empty() &&
         std::all_of(before.begin(), before.end(), ordinary) &&
         !after.empty() && Util::GetScriptType(after.front()) == Util::KANJI &&
         lexical_digits.find(after.front()) != lexical_digits.npos &&
         (after.size() == 1
              ? !suffix.empty() && ordinary(suffix.front())
              : std::all_of(after.begin() + 1, after.end(), ordinary));
}
}  // namespace

std::u32string ZenzVerifyFixer::NumberCharacters(std::u32string_view value) {
  std::u32string digits;
  for (char32_t c : value) {
    if (kReviewNumberChars.find(c) != kReviewNumberChars.npos) digits += c;
  }
  return digits;
}

// Two independent revisions can enclose unchanged segments. Preserve
// one revision while restoring the other, only when both spellings are
// visible on the original path. Never synthesize a new segmentation.
std::vector<ZenzVerifyFixer::FocusSentence> ZenzVerifyFixer::SeparateRevisions(
    const ZenzVerifyFixer::Groups& first, const ZenzVerifyFixer::Groups& last,
    const std::string& initial, const std::string& answer) {
  if (first.size() < 3 || last.size() != first.size()) return {};
  std::string from, to;
  std::vector<size_t> changed;
  std::vector<size_t> restore;
  for (size_t i = 0; i < first.size(); ++i) {
    if (first[i].empty() || last[i].empty()) return {};
    const auto& old = first[i][0];
    const auto& word = last[i][0];
    if (old.empty() || word.empty()) return {};
    from += old;
    to += word;
    if (old == word) continue;
    if (changed.size() == 2 ||
        std::find(first[i].begin(), first[i].end(), word) == first[i].end() ||
        ZenzVerifyFixer::ProtectedReviewEdit(first, i, word) ||
        ZenzVerifyFixer::ProtectedReviewEdit(last, i, old))
      return {};
    const auto a = Util::Utf8ToUtf32(Fold(old));
    const auto b = Util::Utf8ToUtf32(Fold(word));
    const auto [l, r] = ChangedSpan(a, b);
    const auto before = std::u32string_view(a).substr(l, r - l);
    const auto after =
        std::u32string_view(b).substr(l, b.size() - l - (a.size() - r));
    if (before.find_first_of(kReviewNumberChars) != before.npos ||
        after.find_first_of(kReviewNumberChars) != after.npos ||
        (!SafeEdit(after, before) && !SafeEdit(before, after)))
      return {};
    if (SafeEdit(after, before)) restore.push_back(i);
    changed.push_back(i);
  }
  if (restore.empty() || changed.size() != 2 || changed[0] + 1 == changed[1] ||
      from != initial || to != answer ||
      NumberCharacters(Util::Utf8ToUtf32(Fold(from))) !=
          NumberCharacters(Util::Utf8ToUtf32(Fold(to))))
    return {};
  std::vector<ZenzVerifyFixer::FocusSentence> result{{.text = answer}};
  for (size_t undo : restore) {
    const size_t keep =
        undo == changed.front() ? changed.back() : changed.front();
    std::string text;
    for (size_t i = 0; i < first.size(); ++i)
      text += i == keep ? last[i][0] : first[i][0];
    result.push_back(
        {.text = std::move(text), .changed = {{keep, last[keep][0]}}});
  }
  return result;
}

// Only reconsider segments touched by Zenz. Keep the exact dictionary
// spelling and its source segment separate from the folded scoring text.
std::vector<ZenzVerifyFixer::FocusSentence>
ZenzVerifyFixer::InitialAlternatives(const ZenzVerifyFixer::Groups& groups,
                                     const std::string& initial,
                                     const std::string& answer) {
  const auto original = Util::Utf8ToUtf32(Fold(initial));
  const auto current = Util::Utf8ToUtf32(Fold(answer));
  const auto [left, right] = ChangedSpan(original, current);
  if (left == right) return {};
  // Do not unwind independent corrections spanning unrelated words.
  size_t touched = 0;
  std::string joined;
  for (const auto& group : groups) {
    if (group.empty() || group.front().empty()) return {};
    joined += group.front();
  }
  if (joined != initial) return {};
  std::vector<ZenzVerifyFixer::FocusSentence> result;
  result.push_back({.text = answer});
  std::set<std::string> seen{Fold(answer), Fold(initial)};
  const auto [a, b] = ChangedSpan(current, original);
  // Same surface key does not prove the pronunciation of a compound.
  // Do not undo a checked single-kanji correction within a kanji run.
  const bool compound =
      b - a == 1 && right - left == 1 &&
      ((left > 0 && Util::GetScriptType(original[left - 1]) == Util::KANJI) ||
       (right < original.size() &&
        Util::GetScriptType(original[right]) == Util::KANJI));
  // The iteration mark repeats the preceding kanji. Restoring its
  // dictionary spelling does not replace one kanji with another.
  const bool repetition = left > 0 && right == left + 1 &&
                          original[left] == U'々' && b == a + 1 &&
                          current[a] == original[left - 1];
  const auto before = std::u32string_view(current).substr(a, b - a);
  const auto after = std::u32string_view(original).substr(left, right - left);
  const auto suffix = std::u32string_view(original).substr(right);
  const bool lexical =
      after.size() == 1 && before.size() >= 2 && suffix.size() >= 2 &&
      Util::GetScriptType(suffix[1]) == Util::KANJI &&
      LexicalNumeral(std::u32string_view(original).substr(0, left), before,
                     after, suffix);
  const bool ending =
      compound && left >= 2 &&
      Util::GetScriptType(original[left - 1]) == Util::KANJI &&
      Util::GetScriptType(original[left - 2]) == Util::KANJI &&
      (suffix.empty() || Util::GetScriptType(suffix.front()) != Util::KANJI) &&
      Util::GetScriptType(current[a]) == Util::KANJI &&
      Util::GetScriptType(original[left]) == Util::KANJI;
  if (lexical || RestoreKana(groups, original, left, right, before, after) ||
      ((!compound || repetition || ending) && SafeEdit(before, after))) {
    result.push_back({.text = initial});
  }
  if (groups.size() < 3) {
    if (result.size() < 2) return {};
    return result;
  }
  size_t byte = 0, pos = 0;
  for (size_t i = 0; i < groups.size(); ++i) {
    const auto& group = groups[i];
    const size_t end = pos + Util::CharsLen(group.front());
    if (pos < right && end > left) {
      if (++touched > 2) return {};
      for (size_t j = 1; j < group.size() && j < 3; ++j) {
        if (group[j].empty()) continue;
        auto text = initial;
        text.replace(byte, group.front().size(), group[j]);
        const auto folded = Fold(text);
        if (!seen.insert(folded).second) continue;
        const auto next = Util::Utf8ToUtf32(folded);
        // A generated digit embedded in a misconverted word can disappear,
        // but the numbers present in the initial dictionary path cannot.
        if (NumberCharacters(original) != NumberCharacters(next)) continue;
        const auto [start, stop] = ChangedSpan(current, next);
        const size_t tail = current.size() - stop;
        if (!SafeEdit(std::u32string_view(current).substr(start, stop - start),
                      std::u32string_view(next).substr(
                          start, next.size() - start - tail)))
          continue;
        // A single-character segment immediately after an unchanged
        // digit cannot be in the interior of a kanji run. The original
        // numeric sequence must still match, as checked above.
        const bool counter = start > 0 && current[start - 1] >= U'0' &&
                             current[start - 1] <= U'9' && start == pos &&
                             end == pos + 1 && Util::CharsLen(group[j]) == 1 &&
                             Util::GetScriptType(next[start]) == Util::KANJI &&
                             current[start] != next[start];
        if (!counter &&
            ZenzVerifyFixer::ProtectedReviewEdit(groups, i, group[j]))
          continue;
        if (result.size() == zenz::kMaxRerankChoices) return {};
        result.push_back({.text = std::move(text), .changed = {{i, group[j]}}});
      }
    }
    byte += group.front().size();
    pos = end;
  }
  if (result.size() == 1) return {};
  return result;
}

// Compare only single edits on a path which spells the actual answer.
// The first differing byte can be inside a token spanning two segments.
void ZenzVerifyFixer::AddCloseAlternatives(const FocusInput& input,
                                           EditScope scope,
                                           bool allow_hiragana) {
  const auto& groups = input.review_groups;
  const auto& text = input.text;
  const auto base = Fold(text);
  const bool pair = groups.size() == 2;
  if ((groups.size() < 3 && !(pair && scope == EditScope::kStandalonePair)) ||
      !input.ranges.empty() || !Spells(input.tokens, base))
    return;
  std::vector<FocusSentence> choices;
  std::vector<FocusSentence> kana_choices;
  size_t offset = 0;
  for (size_t i = 0; i < groups.size(); ++i) {
    const auto& group = groups[i];
    if (group.empty() || group.front().empty() ||
        text.compare(offset, group[0].size(), group[0]) != 0)
      return;
    offset += group[0].size();
  }
  if (offset != text.size()) return;
  const bool review_head =
      scope == EditScope::kReviewHead &&
      inferior_target_.starts_with(Fold(groups.front().front()));
  // With only one other segment as context, keep the top three dictionary
  // ranks (including filtered slots) and require local support for each edit.
  const size_t limit = pair ? 3 : 6;
  offset = 0;
  for (size_t i = 0; i < groups.size(); ++i) {
    const auto& group = groups[i];
    const auto folded_from = Fold(group[0]);
    const auto from = Util::Utf8ToUtf32(folded_from);
    for (size_t j = 1; j < group.size() && j < limit; ++j) {
      if (group[j].empty()) continue;
      auto candidate = text;
      candidate.replace(offset, group[0].size(), group[j]);
      const auto gain = TokenGain(input.tokens, base, Fold(candidate));
      if (!gain || (pair && *gain < 0)) continue;
      const bool close = *gain >= -std::log(2.0f);
      if (!close && (!review_head || i != 0 || *gain < -std::log(10.0f)))
        continue;
      const auto folded_to = Fold(group[j]);
      const auto to = Util::Utf8ToUtf32(folded_to);
      const auto [left, right] = ChangedSpan(from, to);
      const auto before = std::u32string_view(from).substr(left, right - left);
      const auto after = std::u32string_view(to).substr(
          left, to.size() - left - (from.size() - right));
      const bool lexical =
          !pair && left == 0 && after.size() >= 2 &&
          before.size() == after.size() &&
          LexicalNumeral(
              Util::Utf8ToUtf32(Fold(std::string_view(text).substr(0, offset))),
              before, after, std::u32string_view(from).substr(right));
      // Folding can hide a width change outside the differing span.
      const bool hiragana =
          allow_hiragana && choices.empty() && j < 3 &&
          *gain >= std::log(2.0f) && folded_from == group[0] &&
          folded_to == group[j] && !before.empty() && !after.empty() &&
          std::all_of(
              before.begin(), before.end(),
              [](char32_t c) {
                return Util::GetScriptType(c) == Util::KANJI;
              }) &&
          std::all_of(
              after.begin(), after.end(),
              [](char32_t c) {
                return Util::GetScriptType(c) == Util::HIRAGANA;
              });
      if ((!SafeEdit(before, after) && !lexical && !hiragana) ||
          before.find_first_of(kReviewNumberChars) != before.npos ||
          ProtectedReviewEdit(groups, i, group[j]))
        continue;
      if (!close) {
        // Only whole, equal-length kanji words qualify for the combined
        // sentence check. Close choices still require both models to agree.
        const auto kanji = [](char32_t c) {
          return Util::GetScriptType(c) == Util::KANJI;
        };
        // The kanji run can continue across a segment boundary. Use the
        // same full scoring text as the verifier to find its right edge.
        const auto sentence = Util::Utf8ToUtf32(base);
        if (left != 0 || right < 2 || before.size() != after.size() ||
            right >= sentence.size() || kanji(sentence[right]) ||
            after.find_first_of(kReviewNumberChars) != after.npos ||
            !std::all_of(before.begin(), before.end(), kanji) ||
            !std::all_of(after.begin(), after.end(), kanji))
          continue;
        if (rerank_choices_.empty()) rerank_choices_.push_back({.text = text});
        rerank_choices_.push_back(
            {.text = std::move(candidate), .changed = {{i, group[j]}}});
        first_strict_choice_ = rerank_choices_.size();
        continue;
      }
      auto& destination = hiragana ? kana_choices : choices;
      destination.push_back({.priority = *gain - 0.15f * j,
                             .text = std::move(candidate),
                             .changed = {{i, group[j]}},
                             .replay = pair ? SegmentReplay::kShortPair
                                            : SegmentReplay::kStandard});
    }
    offset += group[0].size();
  }
  // Kana spellings must never displace another supported edit.
  if (choices.empty() && rerank_choices_.empty()) choices.swap(kana_choices);
  if (choices.empty()) return;
  std::stable_sort(
      choices.begin(), choices.end(),
      [](const auto& x, const auto& y) { return x.priority > y.priority; });
  rerank_source_ = input.source;
  for (auto& choice : choices) {
    const auto folded = Fold(choice.text);
    // Only the original path may restore its spelling. This also applies
    // when the 100:1 rule excluded it from the restoration candidates.
    if (pair && folded == Fold(focus_inputs_.front().text)) continue;
    // A strict candidate must also win on the full Zenz score. Keep
    // ties and incomplete comparisons eligible for independent review.
    if (review_head && first_strict_choice_ > 1 && complete_prompts_ &&
        strictly_inferior_ && folded == inferior_target_)
      continue;
    if (absl::c_any_of(rerank_choices_, [&](const auto& other) {
          return Fold(other.text) == folded;
        }))
      continue;
    if (rerank_choices_.empty()) rerank_choices_.push_back({.text = text});
    rerank_choices_.push_back(std::move(choice));
    if (rerank_choices_.size() >= first_strict_choice_ + 3) break;
  }
}

namespace {

bool ReplacesKanji(const std::string& from, const std::string& to) {
  const auto old = Util::Utf8ToUtf32(from);
  const auto word = Util::Utf8ToUtf32(to);
  if (old.size() != word.size() || old == word) return false;
  for (size_t i = 0; i < old.size(); ++i) {
    if (old[i] != word[i] &&
        (kReviewNumberChars.find(old[i]) != kReviewNumberChars.npos ||
         kReviewNumberChars.find(word[i]) != kReviewNumberChars.npos ||
         Util::GetScriptType(old[i]) != Util::KANJI ||
         Util::GetScriptType(word[i]) != Util::KANJI))
      return false;
  }
  return true;
}

// A high total can mask a bad second edit. Require agreement at every
// changed token after conditioning on the *new* prefix as well.
bool SupportsChanges(const Tokens& tokens, absl::string_view before) {
  for (const auto& token : tokens) {
    if (before.size() < token.bytes.size()) return false;
    if (!before.starts_with(token.bytes) &&
        (token.top.empty() || token.top.front().bytes != token.bytes))
      return false;
    before.remove_prefix(token.bytes.size());
  }
  return before.empty();
}

// Locate a word by its surface start only if the entire path agrees.
std::optional<size_t> WordStartingAt(const ZenzVerifyFixer::Groups& groups,
                                     absl::string_view sentence, size_t start) {
  std::optional<size_t> word;
  const size_t size = sentence.size();
  for (size_t i = 0; i < groups.size(); ++i) {
    if (size - sentence.size() == start) word = i;
    if (groups[i].empty() || groups[i].front().empty() ||
        !absl::ConsumePrefix(&sentence, groups[i].front()))
      return std::nullopt;
  }
  return sentence.empty() ? word : std::nullopt;
}

std::optional<ZenzVerifyFixer::BoundaryShift> ProposedShift(
    const ZenzVerifyFixer::Groups& groups, absl::string_view sentence,
    const ZenzVerifyDisagreement& found) {
  const auto& kana = found.choices.front().first;
  char32_t from;
  if (!converter::IsParticleReading(kana) ||
      !Util::SplitFirstChar32(sentence.substr(found.offset), &from, nullptr) ||
      !(zenz::NonNumericKanji(from) ||
        Util::GetScriptType(from) == Util::KATAKANA))
    return std::nullopt;
  const auto right = WordStartingAt(groups, sentence, found.offset);
  if (!right || *right == 0) return std::nullopt;
  return ZenzVerifyFixer::BoundaryShift{*right, kana};
}

// A whole kanji at a token boundary, with an unambiguous first choice.
bool PredictsCharacter(const Tokens& tokens, size_t offset,
                       absl::string_view next) {
  for (const auto& token : tokens) {
    if (!offset)
      return !token.top.empty() && token.top.front().bytes == next &&
             token.bytes == FirstChar(token.bytes) &&
             Util::GetFirstScriptType(token.bytes) == Util::KANJI;
    if (token.bytes.size() > offset) return false;
    offset -= token.bytes.size();
  }
  return false;
}

}  // namespace

bool ZenzVerifyFixer::CanAnticipateEdit() const {
  if (phase_ != Phase::kVerifySentence || !fixes_ || fixes_ >= kMaxFixes ||
      has_kept_spelling() || focus_inputs_.empty() || choice_ ||
      choices_.empty() || choices_[0].second < kStrongPreference ||
      prefix_ != head_ + choices_[0].first || !sentence_.starts_with(prefix_))
    return false;
  const auto& last = focus_inputs_.back();
  return Spells(last.tokens, Fold(last.text)) &&
         PredictsCharacter(last.tokens, Fold(head_).size(), choices_[0].first);
}

std::optional<ZenzVerifyFixer::WordLookup> ZenzVerifyFixer::NextWordLookup(
    bool same_readings) const {
  if (!same_readings || fixes_ != 1 || !CanAnticipateEdit())
    return std::nullopt;
  const auto& last = focus_inputs_.back();
  const auto& old = last.review_groups;
  const auto& now = review_groups_;
  const auto changed = WordStartingAt(old, last.text, head_.size());
  if (!changed || old.size() != now.size() ||
      WordStartingAt(now, sentence_, head_.size()) != changed)
    return std::nullopt;
  // Previous token positions are usable only if a single word changed,
  // preserving every character boundary and the entire remaining path.
  for (size_t i = 0; i < old.size(); ++i) {
    if (i == *changed ? !ReplacesKanji(old[i][0], now[i][0])
                      : old[i][0] != now[i][0])
      return std::nullopt;
  }
  const auto protected_word = [&](size_t begin, size_t end) {
    const auto overlaps = [&](const auto& range) {
      return range.first < end && range.second > begin;
    };
    return absl::c_any_of(last.ranges, overlaps) ||
           absl::c_any_of(protected_, overlaps);
  };
  const size_t start = Util::CharsLen(head_);
  const size_t end = start + Util::CharsLen(old[*changed][0]);
  if (protected_word(start, end)) return std::nullopt;
  const auto found =
      FindZenzVerifyDisagreement(last.tokens, Fold(last.text), threshold_,
                                 {{0, end}}, initial_collocations_);
  if (!found || found->choices.empty() || found->margin < kStrongPreference)
    return std::nullopt;
  const auto& next = found->choices.front().first;
  if (!PredictsCharacter(last.tokens, found->offset, next)) return std::nullopt;

  // Predict just the first later disagreement, using the same visible
  // dictionary runner-up on both paths. The real lookup must confirm it.
  size_t offset = end;
  size_t folded = Fold(head_ + old[*changed][0]).size();
  size_t pos = head_.size() + now[*changed][0].size();
  for (size_t i = *changed + 1; i < now.size(); ++i) {
    const auto& word = now[i][0];
    if (folded == found->offset) {
      if (old[i].size() < 2 || now[i].size() < 2 || old[i][1] != now[i][1] ||
          !now[i][1].starts_with(next) || !ReplacesKanji(word, now[i][1]) ||
          protected_word(offset, offset + Util::CharsLen(word)) ||
          ProtectedReviewEdit(old, i, now[i][1]) ||
          ProtectedReviewEdit(now, i, now[i][1]))
        return std::nullopt;
      return WordLookup{
          sentence_.substr(0, pos) + next,
          std::string(sentence_).replace(pos, word.size(), now[i][1])};
    }
    folded += Fold(word).size();
    pos += word.size();
    offset += Util::CharsLen(word);
  }
  return std::nullopt;
}

std::string ZenzVerifyFixer::VerifyAlternative(bool same_readings) const {
  if (!CanAnticipateEdit()) return {};
  const auto& last = focus_inputs_.back();
  const size_t start = Util::CharsLen(head_);
  const auto overlaps = [start](const auto& range) {
    return range.first < start + 2 && range.second > start;
  };
  if (absl::c_any_of(last.ranges, overlaps) ||
      absl::c_any_of(protected_, overlaps))
    return {};
  const auto& next = choices_[0].first;
  // The corrected character either split off as kana or began another
  // spelling of the same word. Never reach into an unrelated next word.
  const bool split = Util::GetFirstScriptType(next) == Util::HIRAGANA;
  if (!split &&
      (!same_readings || Util::GetFirstScriptType(next) != Util::KANJI))
    return {};
  const auto old = WordStartingAt(last.review_groups, last.text, head_.size());
  const size_t begin = split ? prefix_.size() : head_.size();
  const auto now = WordStartingAt(review_groups_, sentence_, begin);
  if (!old || !now) return {};
  const auto& before = last.review_groups[*old];
  const auto& after = review_groups_[*now];
  const auto& word = after.front();
  const size_t pos = split ? 0 : next.size();
  if (Util::CharsLen(before.front()) < 2 ||
      absl::string_view(last.text).substr(head_.size() +
                                          before.front().size()) !=
          absl::string_view(sentence_).substr(begin + word.size()))
    return {};
  if (split) {
    if (Util::Utf8SubString(before.front(), 1) != word) return {};
  } else if (*old != *now || before.size() < 2 || before[1] != word ||
             Util::Utf8SubString(before.front(), 2) !=
                 Util::Utf8SubString(word, 2) ||
             !ReplacesKanji(before.front(), word)) {
    return {};
  }
  // A fixed prefix can displace a sibling from the new list. Only the
  // immediate sibling of this exact spelling in the previous list qualifies.
  const auto candidate = [&](const std::string& alt) -> std::string {
    if (!alt.starts_with(word.substr(0, pos)) || !ReplacesKanji(word, alt) ||
        Util::Utf8SubString(word, split ? 1 : 2) !=
            Util::Utf8SubString(alt, split ? 1 : 2) ||
        ProtectedReviewEdit(review_groups_, *now, alt))
      return {};
    return Fold(
        absl::StrCat(absl::string_view(sentence_).substr(0, begin), alt,
                     absl::string_view(sentence_).substr(begin + word.size())));
  };
  if (after.size() >= 2) {
    auto current = candidate(after[1]);
    if (!current.empty()) return current;
  }
  if (split || before.size() < 3 || before[2].empty() ||
      ProtectedReviewEdit(last.review_groups, *old, before[2]))
    return {};
  return candidate(before[2]);
}

// Compare one joint path instead of searching and decoding both suffixes
// in sequence. Adjacent edits still use the ordinary focus search.
bool ZenzVerifyFixer::PreferDistantPair() {
  if (!scores_ || phase_ != Phase::kConvert || fixes_ || choice_ ||
      !kept_spellings_.empty() || focus_inputs_.size() != 1 || focus_started_)
    return false;
  const auto& input = focus_inputs_.front();
  const auto& groups = input.review_groups;
  if (input.source != 0 || !input.ranges.empty() || groups.size() < 5 ||
      !Spells(input.tokens, Fold(sentence_)))
    return false;
  constexpr float kLead = 3.0f;
  FocusSentence candidate;
  const auto edits =
      FocusEdits(groups, input.ranges, input.tokens, sentence_, kLead);
  if (edits.size() < 2 || absl::c_any_of(groups, [](const auto& g) {
        return g.empty() || g.front().empty();
      }))
    return false;
  for (size_t i = 0; i < groups.size(); ++i) {
    const auto& group = groups[i];
    const auto it = std::find_if(edits.begin(), edits.end(),
                                 [i](const Edit& e) { return e.segment == i; });
    if (it == edits.end()) {
      candidate.text += group.front();
      continue;
    }
    if (group.size() < 2 || it->word != group[1] ||
        !ReplacesKanji(group.front(), it->word) ||
        ProtectedReviewEdit(groups, i, it->word))
      return false;
    candidate.text += it->word;
    candidate.changed.emplace_back(i, it->word);
  }
  if (candidate.changed.size() != 2 ||
      candidate.changed.back().first - candidate.changed.front().first <= 3 ||
      !candidate.text.starts_with(pending_text_))
    return false;
  // Retain the first correction in isolation. It must earn its own
  // full score if the joint proposal fails with time left to try it.
  FocusSentence first;
  first.changed.push_back(candidate.changed.front());
  for (size_t i = 0; i < groups.size(); ++i)
    first.text += i == first.changed.front().first
                      ? first.changed.front().second
                      : groups[i].front();
  if (!first.text.starts_with(pending_text_)) return false;
  focus_queue_.push_back(std::move(candidate));
  focus_queue_.push_back(std::move(first));
  StartDirectComparison(input, edits.front().priority + kLead);
  return true;
}

const ZenzVerifyFixer::FocusSentence* ZenzVerifyFixer::DistantPair() const {
  if (stop_ != Stop::kDirectComparison || focus_index_ >= focus_queue_.size() ||
      focus_queue_[focus_index_].changed.size() != 2)
    return nullptr;
  return &focus_queue_[focus_index_];
}

// After correcting a number, a new prefix search can rewrite its spelling.
// Try a single strong, already available kana alternative in place instead.
bool ZenzVerifyFixer::PreferCheckedAlternative() {
  if (phase_ != Phase::kConvert || fixes_ == 0 || choice_ != 0 ||
      head_.find_first_of("0123456789") == std::string::npos ||
      !kept_spellings_.empty() || focus_inputs_.empty())
    return false;
  const auto& input = focus_inputs_.back();
  if (!input.ranges.empty() || input.review_groups.size() < 3 ||
      !Spells(input.tokens, Fold(sentence_)))
    return false;
  const auto edits = FocusEdits(input.review_groups, input.ranges, input.tokens,
                                sentence_, 3.0f);
  if (edits.size() != 1) return false;
  auto candidates = FocusSentences(input.review_groups, edits, sentence_);
  if (candidates.size() != 1 ||
      !candidates.front().text.starts_with(pending_text_))
    return false;
  const auto old = Util::Utf8ToUtf32(sentence_);
  const auto next = Util::Utf8ToUtf32(candidates.front().text);
  const size_t pos = Util::CharsLen(head_);
  if (pos >= old.size() || old.size() != next.size() ||
      Util::GetScriptType(old[pos]) != Util::KANJI ||
      Util::GetScriptType(next[pos]) != Util::HIRAGANA ||
      old.substr(pos + 1) != next.substr(pos + 1))
    return false;
  focus_queue_ = std::move(candidates);
  StartDirectComparison(input, 3.0f);
  return true;
}

void ZenzVerifyFixer::StartDirectComparison(const FocusInput& input,
                                            float lead) {
  focus_source_ = input.source;
  focus_initial_ = ZenzVerifyTotal(input.tokens);
  focus_best_ = focus_initial_ + lead;
  focus_runner_up_ = focus_initial_;
  focus_started_ = true;
  focus_inputs_.clear();
  Finish(Stop::kDirectComparison);
}

namespace {

// Avoid joining adjacent numbers, identifiers and noun compounds.
bool CounterBoundary(const std::string& left, const std::string& right) {
  if (left.empty() || right.empty()) return true;
  const auto a = Util::Utf8ToUtf32(Fold(left));
  const auto b = Util::Utf8ToUtf32(Fold(right));
  if (a.empty() || b.empty()) return false;
  const auto attached = [](char32_t c) {
    return Util::GetScriptType(c) == Util::KANJI ||
           Util::GetScriptType(c) == Util::ALPHABET ||
           kReviewNumberChars.find(c) != kReviewNumberChars.npos;
  };
  return !attached(a.back()) || !attached(b.front());
}

// Require both the same numerical value and the same spoken counter.
bool SameCounter(const std::vector<std::string>& group,
                 const std::string& reading) {
  if (group.size() < 2 || group[1].empty() ||
      !IsAsciiDigitChar(group[1].substr(0, 1)))
    return false;
  std::string kanji, digits, suffix;
  if (!NumberUtil::NormalizeNumbersWithSuffix(group.front(), false, &kanji,
                                              &digits, &suffix) ||
      suffix.empty() || digits.empty() || digits.front() == '0' ||
      group.front() != kanji + suffix || group[1] != digits + suffix)
    return false;
  auto key = Util::Utf8ToUtf32(reading);
  auto counter = Util::Utf8ToUtf32(suffix);
  while (!key.empty() && !counter.empty() && key.back() == counter.back() &&
         Util::GetScriptType(counter.back()) == Util::HIRAGANA) {
    key.pop_back();
    counter.pop_back();
  }
  if (key.empty() || counter.empty()) return false;
  const auto bare = Util::Utf32ToUtf8(key);
  for (const auto& n : prediction::NumberDecoder::Decode(bare)) {
    if (n.is_counter_suffix && n.consumed_key_byte_len == bare.size() &&
        n.candidate == digits + Util::Utf32ToUtf8(counter))
      return true;
  }
  return false;
}

}  // namespace

void ZenzVerifyFixer::ConsiderCounter(
    const FocusInput& input, const std::vector<std::string>& readings) {
  const auto& groups = input.review_groups;
  if (scores_ || !input.ranges.empty() || groups.size() != readings.size() ||
      input.source != verified_source_ ||
      !Spells(input.tokens, Fold(input.text)))
    return;
  FocusSentence candidate;
  std::string original;
  for (size_t i = 0; i < groups.size(); ++i) {
    const auto& group = groups[i];
    if (group.empty() || group.front().empty()) return;
    original += group.front();
    if (!SameCounter(group, readings[i])) {
      candidate.text += group.front();
      continue;
    }
    if (!candidate.changed.empty() ||
        !CounterBoundary(candidate.text, group.front()) ||
        (i + 1 < groups.size() &&
         (groups[i + 1].empty() ||
          !CounterBoundary(group.front(), groups[i + 1].front()))))
      return;
    candidate.text += group[1];
    candidate.changed.emplace_back(i, group[1]);
  }
  if (original != input.text || candidate.changed.empty()) return;
  const auto gain =
      TokenGain(input.tokens, Fold(original), Fold(candidate.text));
  if (!gain || *gain <= 0) return;
  focus_initial_ = ZenzVerifyTotal(input.tokens);
  focus_source_ = input.source;
  focus_queue_.push_back(std::move(candidate));
  focus_best_ = focus_initial_ + std::log(2.0f);
  focus_runner_up_ = focus_initial_;
  Finish(Stop::kDirectComparison);
}

namespace {

using zenz::NonNumericKanji;

bool KanjiWord(std::u32string_view text) {
  return text.size() >= 2 && absl::c_all_of(text, NonNumericKanji);
}

// One kanji with a kana ending, followed by a second such component.
bool CompoundVerb(std::u32string_view text) {
  const auto kana = [](char32_t c) {
    return Util::GetScriptType(c) == Util::HIRAGANA;
  };
  if (text.size() < 4 || !NonNumericKanji(text[0]) || !kana(text[1]))
    return false;
  const auto second = std::find_if_not(text.begin() + 2, text.end(), kana);
  return text.end() - second >= 2 && NonNumericKanji(*second) &&
         std::all_of(second + 1, text.end(), kana);
}

}  // namespace

bool ZenzVerifyFixer::OfferEarlierCompound() {
  if (stop_ != Stop::kKeptWord || fixes_ || verifies_ != 1 || focus_started_ ||
      !complete_prompts_ || !protected_.empty() || !kept_spellings_.empty() ||
      focus_inputs_.size() != 1 || !rerank_choices_.empty())
    return false;
  const auto& input = focus_inputs_.front();
  const auto& groups = input.review_groups;
  const auto text = Fold(sentence_);
  if (groups.size() < 3 || input.source || !input.ranges.empty() ||
      input.text != sentence_ || !Spells(input.tokens, text) ||
      !NumberCharacters(Util::Utf8ToUtf32(text)).empty())
    return false;

  // Locate the rejected edit in the original segmentation. Leave at
  // least one full segment between it and a proposed replacement.
  size_t kept = groups.size();
  size_t offset = 0;
  for (size_t i = 0; i < groups.size(); ++i) {
    const auto& group = groups[i];
    if (group.empty() || group[0].empty() ||
        sentence_.compare(offset, group[0].size(), group[0]) != 0)
      return false;
    offset += group[0].size();
    if (kept == groups.size() && offset > head_.size()) kept = i;
  }
  if (offset != sentence_.size() || kept == groups.size()) return false;

  FocusSentence best;
  size_t pos = 0, token = 0;
  offset = 0;
  for (size_t i = 0; i + 1 < kept; ++i) {
    const auto& group = groups[i];
    const auto& word = group[0];
    const size_t start = offset;
    offset += Fold(word).size();
    if (!CompoundVerb(Util::Utf8ToUtf32(word)) ||
        (i && !CounterBoundary(groups[i - 1][0], word)))
      continue;
    while (pos < start && token < input.tokens.size())
      pos += input.tokens[token++].bytes.size();
    if (pos != start || token >= input.tokens.size()) continue;
    const auto& step = input.tokens[token];
    if (step.bytes != Util::Utf8SubString(word, 0, 1)) continue;
    for (const auto& alt : step.top) {
      const float gain = alt.logprob - step.logprob;
      // Local odds can shift on a cold CPU batch. Admit a stem within
      // 3:1 only for dictionary replay, never for direct replacement.
      if (!std::isfinite(gain) || gain < -std::log(3.0f) ||
          (!best.text.empty() && gain <= best.priority))
        continue;
      if (!Util::IsValidUtf8(alt.bytes)) continue;
      const auto chars = Util::Utf8ToUtf32(alt.bytes);
      if (chars.size() != 1 || !NonNumericKanji(chars.front())) continue;
      const auto candidate = alt.bytes + word.substr(step.bytes.size());
      if (absl::c_find(group, candidate) != group.end() ||
          ProtectedReviewEdit(groups, i, candidate))
        continue;
      best = {.priority = gain, .changed = {{i, candidate}}};
      for (size_t j = 0; j < groups.size(); ++j)
        best.text += i == j ? candidate : groups[j][0];
    }
  }
  if (best.text.empty()) return false;
  rerank_choices_.push_back({.text = sentence_});
  rerank_choices_.push_back(std::move(best));
  first_strict_choice_ = rerank_choices_.size();
  rerank_source_ = 0;
  focus_started_ = true;
  return true;
}

// A prefix constraint can freeze an earlier word. Only replay an initial
// path if every boundary survived and exactly one segment was corrected.
void ZenzVerifyFixer::ConsiderRetainedWord(
    const FocusInput& first, const FocusInput& last,
    const std::vector<std::string>& readings) {
  const auto& old = first.review_groups;
  const auto& now = last.review_groups;
  if (old.size() < 3 || old.size() != readings.size() ||
      old.size() != now.size() || last.source != verified_source_ ||
      !Spells(first.tokens, Fold(first.text)) ||
      !Spells(last.tokens, Fold(last.text)))
    return;
  std::string initial, answer;
  size_t tail = 0;
  for (size_t i = 0; i < old.size(); ++i) {
    if (readings[i].empty() || old[i].empty() || old[i][0].empty() ||
        now[i].empty() || now[i][0].empty())
      return;
    initial += old[i][0];
    answer += now[i][0];
    if (old[i][0] == now[i][0]) continue;
    if (!i || tail) return;
    tail = i;
  }
  if (!tail || initial != first.text || answer != last.text) return;
  const size_t i = tail - 1;
  if (old[i].size() < 2 || (i && !CounterBoundary(now[i - 1][0], now[i][0])))
    return;
  if (!rerank_choices_.empty()) {
    // Long inputs can still confirm a scored pair during context review.
    if (!scores_) AddLinkedChoices(first, last, tail);
    return;
  }
  if (!SameCounter(old[tail], readings[tail]) || old[tail][1] != now[tail][0])
    return;
  const auto& alt = old[i][1];
  const auto from = Util::Utf8ToUtf32(old[i][0]);
  const auto to = Util::Utf8ToUtf32(alt);
  if (!KanjiWord(from) || !KanjiWord(to) || from.front() == to.front() ||
      from.size() != to.size() || absl::c_find(now[i], alt) != now[i].end() ||
      ProtectedReviewEdit(old, i, alt) || ProtectedReviewEdit(now, i, alt))
    return;
  FocusSentence candidate;
  for (size_t j = 0; j < now.size(); ++j)
    candidate.text += j == i ? alt : now[j][0];
  candidate.changed = {{i, alt}, {tail, now[tail][0]}};
  rerank_choices_.push_back({.text = last.text});
  rerank_choices_.push_back(std::move(candidate));
  before_counter_ = true;
}

// A distant, locally competitive word can supply the final kanji of a
// compound. Search only the missing stems for one such dictionary ending.
void ZenzVerifyFixer::AddLinkedChoices(const FocusInput& first,
                                       const FocusInput& last, size_t tail) {
  const auto& old = first.review_groups;
  const auto& now = last.review_groups;
  const size_t stem = tail - 1;
  const size_t start = rerank_choices_.size();
  if (start > 9 || first_strict_choice_ >= start || stem < 2 ||
      !NumberCharacters(Util::Utf8ToUtf32(Fold(last.text))).empty())
    return;
  const auto before = Util::Utf8ToUtf32(old[tail][0]);
  const auto after = Util::Utf8ToUtf32(now[tail][0]);
  const auto base = Util::Utf8ToUtf32(old[stem][0]);
  if (before.empty() || after.empty() || !KanjiWord(base) ||
      !NonNumericKanji(before.front()) || !NonNumericKanji(after.front()) ||
      before.substr(1) != after.substr(1) ||
      (after.size() > 1 && Util::GetScriptType(after[1]) == Util::KANJI) ||
      (after.size() == 1 && tail + 1 < now.size() &&
       !CounterBoundary(now[tail][0], now[tail + 1][0])))
    return;
  size_t bytes = 4;  // E, first strict, first joint, shared single edit.
  for (const auto& choice : rerank_choices_)
    bytes += Fold(choice.text).size() + 1;
  for (size_t n = first_strict_choice_; n < start; ++n) {
    const auto& choice = rerank_choices_[n];
    if (choice.changed.size() != 1) continue;
    const auto [head, word] = choice.changed.front();
    if (head + 1 >= stem || absl::c_find(old[head], word) == old[head].end() ||
        (head && !CounterBoundary(now[head - 1][0], word)) ||
        !CounterBoundary(word, now[head + 1][0]))
      continue;
    const auto from = Util::Utf8ToUtf32(old[head][0]);
    const auto to = Util::Utf8ToUtf32(word);
    if (!KanjiWord(from) || !KanjiWord(to) || from.size() != to.size() ||
        to.back() == before.front() || to.back() == after.front() ||
        ProtectedReviewEdit(old, head, word))
      continue;
    // AddCloseAlternatives already required a locally competitive
    // spelling. Rounding across CPU batches can change the sign near zero.
    // The scorer checks the whole proposal against both original paths.
    auto suffix = after;
    suffix.front() = to.back();
    const auto ending = Util::Utf32ToUtf8(suffix);
    if (absl::c_find(old[tail], ending) == old[tail].end() ||
        ProtectedReviewEdit(old, tail, ending) ||
        ProtectedReviewEdit(now, tail, ending))
      continue;
    for (const auto& alt : old[stem]) {
      const auto letters = Util::Utf8ToUtf32(alt);
      if (!KanjiWord(letters) || letters.size() != base.size() ||
          absl::c_find(now[stem], alt) != now[stem].end() ||
          ProtectedReviewEdit(old, stem, alt) ||
          ProtectedReviewEdit(now, stem, alt))
        continue;
      FocusSentence candidate;
      candidate.changed = {{head, word}, {stem, alt}, {tail, ending}};
      for (size_t j = 0; j < old.size(); ++j) {
        if (j == head)
          candidate.text += word;
        else if (j == stem)
          candidate.text += alt;
        else if (j == tail)
          candidate.text += ending;
        else
          candidate.text += old[j][0];
      }
      if (absl::c_any_of(rerank_choices_, [&](const auto& other) {
            return other.text == candidate.text;
          }))
        continue;
      bytes += Fold(candidate.text).size();
      if (bytes > zenz::kZenzWireMaxVerifyTargetBytes) return;
      ++bytes;
      linked_source_choice_ = n;
      first_linked_choice_ = start;
      rerank_choices_.push_back(std::move(candidate));
      if (rerank_choices_.size() == zenz::kMaxRerankChoices) return;
    }
    if (first_linked_choice_) return;
  }
}

// A kana correction to the second word can hide both runners-up. Preserve
// the existing restoration vote and compare at most one additional path.
void ZenzVerifyFixer::ConsiderTwoWords(
    const FocusInput& first, const FocusInput& last,
    const std::vector<std::string>& readings) {
  const auto& old = first.review_groups;
  const auto& now = last.review_groups;
  if (old.size() != 2 || now.size() != 2 || readings.size() != 2 ||
      last.source != verified_source_ || rerank_choices_.size() != 2 ||
      rerank_choices_[1].text != first.text || old[0].size() < 2 ||
      old[1].size() < 2 || now[0].empty() || now[1].empty() ||
      now[0][0] != old[0][0] || now[1][0] != readings[1] ||
      now[0][0] + now[1][0] != last.text ||
      !Spells(first.tokens, Fold(first.text)) ||
      !Spells(last.tokens, Fold(last.text)))
    return;
  const auto kana = [](char32_t c) {
    return Util::GetScriptType(c) == Util::HIRAGANA;
  };
  FocusSentence pair;
  for (size_t i = 0; i < 2; ++i) {
    const auto from = Util::Utf8ToUtf32(old[i][0]);
    const auto to = Util::Utf8ToUtf32(old[i][1]);
    const auto key = Util::Utf8ToUtf32(readings[i]);
    const size_t n =
        std::find_if_not(from.begin(), from.end(), NonNumericKanji) -
        from.begin();
    if (!n || n == from.size() || from.size() != to.size() ||
        from.front() == to.front() ||
        !std::all_of(to.begin(), to.begin() + n, NonNumericKanji) ||
        !std::all_of(from.begin() + n, from.end(), kana) ||
        from.substr(n) != to.substr(n) || !absl::c_all_of(key, kana) ||
        key.size() <= from.size() - n || !key.ends_with(from.substr(n)) ||
        ProtectedReviewEdit(old, i, old[i][1]) ||
        ProtectedReviewEdit(now, i, old[i][1]))
      return;
    // Score each substitution against the original tokens. In the joint
    // sentence the first mismatch would mask the second one.
    const auto single = i == 0 ? old[0][1] + old[1][0] : old[0][0] + old[1][1];
    const auto gain = TokenGain(first.tokens, first.text, single);
    if (!gain || *gain <= 0) return;
    pair.changed.emplace_back(i, old[i][1]);
    pair.text += old[i][1];
  }
  two_word_choice_ = rerank_choices_.size();
  rerank_choices_.push_back(std::move(pair));
}

void ZenzVerifyFixer::StartFocus(
    const std::string& baseline, bool retain_initial,
    const std::vector<std::string>& readings, FocusContext context,
    const std::vector<std::string>& initial_readings, bool prune_rejected) {
  const bool has_context = context == FocusContext::kWithPrompt;
  if (!done() || focus_started_ || stop_ == Stop::kFailed ||
      stop_ == Stop::kKeptWord || stop_ == Stop::kCompoundRejected)
    return;
  focus_started_ = true;
  if (retain_initial && !focus_inputs_.empty() && protected_.empty() &&
      kept_spellings_.empty() && sentence_ == baseline) {
    const auto& first = focus_inputs_.front();
    // The token at the first difference may not include the inflection.
    // Keep the runner-up even after a katakana-to-hiragana correction.
    if (!has_context && complete_prompts_ && stop_ == Stop::kPassed &&
        first.source == 0 && first.review_groups.size() == 1 &&
        first.review_groups.front().size() == 2 && fixes_ <= 1 &&
        focus_inputs_.size() == fixes_ + 1 && first.ranges.empty() &&
        focus_inputs_.back().ranges.empty() &&
        focus_inputs_.back().text == baseline &&
        Spells(focus_inputs_.back().tokens, baseline)) {
      const auto& word = first.review_groups.front()[1];
      const auto gain = TokenGain(focus_inputs_.back().tokens, baseline, word);
      if (gain && *gain >= -std::log(3.0f) && Util::CharsLen(baseline) >= 4 &&
          zenz::ChangesKanaStem(baseline, word)) {
        rerank_choices_ = {{.text = baseline},
                           {.text = word,
                            .changed = {{0, word}},
                            .replay = SegmentReplay::kSingleKana}};
        first_strict_choice_ = rerank_choices_.size();
      }
    }
    if (first.source == 0 && first.ranges.empty() &&
        first.review_groups.size() >= 2) {
      const auto current = std::find_if(
          focus_inputs_.rbegin(), focus_inputs_.rend(),
          [&](const FocusInput& input) { return input.text == baseline; });
      if (current != focus_inputs_.rend()) {
        // A two-segment original starts with full restoration. Skip that
        // comparison if the checked sentence already leads it by 100:1.
        // This does not suppress independent edits on the current path.
        if (first.text != baseline &&
            (first.review_groups.size() >= 3 ||
             ZenzVerifyTotal(current->tokens) - ZenzVerifyTotal(first.tokens) <
                 std::log(100.0f))) {
          rerank_choices_ =
              InitialAlternatives(first.review_groups, first.text, baseline);
        }
        first_strict_choice_ = std::max<size_t>(1, rerank_choices_.size());
        // A rejected suffix edit leaves the first dictionary word unchecked
        // against the preceding context. Never retry the rejected path.
        EditScope scope = EditScope::kOrdinary;
        if (has_context && stop_ == Stop::kScoreWorse && current->source == 0 &&
            first.text == baseline) {
          scope = EditScope::kReviewHead;
        } else if (context == FocusContext::kStandalone &&
                   stop_ == Stop::kPassed && complete_prompts_ &&
                   first.review_groups.size() == 2 &&
                   current->source == verified_source_ &&
                   readings.size() == 2 && readings == initial_readings) {
          scope = EditScope::kStandalonePair;
        }
        const bool allow_hiragana =
            context == FocusContext::kStandalone && complete_prompts_ &&
            stop_ == Stop::kPassed && verifies_ == 1 && !fixes_ &&
            current->source == 0 && baseline == original_;
        AddCloseAlternatives(*current, scope, allow_hiragana);
        if (rerank_choices_.empty() && current->ranges.empty() &&
            first.text != baseline) {
          rerank_choices_ =
              SeparateRevisions(first.review_groups, current->review_groups,
                                first.text, baseline);
          first_strict_choice_ = std::max<size_t>(1, rerank_choices_.size());
        }
        if (current->ranges.empty() && stop_ == Stop::kPassed && fixes_ == 1 &&
            complete_prompts_ && readings == initial_readings) {
          if (has_context && readings.size() == 2)
            ConsiderTwoWords(first, *current, readings);
          else
            ConsiderRetainedWord(first, *current, readings);
          if (before_counter_) first_strict_choice_ = rerank_choices_.size();
        }
      }
    }
  }
  for (auto i = focus_inputs_.rbegin(); i != focus_inputs_.rend(); ++i) {
    if (i->groups.size() < 3 || i->text != baseline ||
        !Spells(i->tokens, Fold(baseline)))
      continue;
    focus_source_ = i->source;
    focus_initial_ = ZenzVerifyTotal(i->tokens);
    focus_runner_up_ = focus_initial_;
    focus_best_ = focus_initial_ + 3.0f;
    const auto edits = FocusEdits(i->groups, i->ranges, i->tokens, baseline);
    focus_queue_ = FocusSentences(i->groups, edits, baseline);
    // The short-input path has no review cache. Preserve the first
    // comparison slot for a sentence we have not just rejected. This
    // does not discard the independent rinna comparison.
    if (prune_rejected && retain_initial && baseline == sentence_ &&
        !inferior_target_.empty()) {
      std::erase_if(focus_queue_, [&](const FocusSentence& candidate) {
        return Fold(candidate.text) == inferior_target_;
      });
    }
    if (scores_) {
      if (!i->review_groups.empty()) i->groups = std::move(i->review_groups);
      review_input_ = std::move(*i);
    }
    break;
  }
  if (!readings.empty() && !focus_inputs_.empty() && focus_queue_.empty() &&
      kept_spellings_.empty() && stop_ == Stop::kPassed && fixes_ > 0 &&
      original_.find_first_of("0123456789") == std::string::npos &&
      baseline.find_first_of("0123456789") != std::string::npos &&
      baseline == sentence_ && focus_inputs_.back().text == baseline)
    ConsiderCounter(focus_inputs_.back(), readings);
  inferior_target_.clear();
  focus_inputs_.clear();
}

// A missing field (including an older worker) must not authorize reuse.
// Keep the ordinary two-model check if any prompt lost context.
void ZenzVerifyFixer::RecordPromptCoverage(absl::string_view debug) {
  constexpr absl::string_view intact =
      " context_steps_dropped=0 conditions_dropped=0";
  const auto pos = debug.find(intact);
  if (!debug.starts_with("verify ") || pos == debug.npos ||
      (pos + intact.size() < debug.size() && debug[pos + intact.size()] != ' '))
    complete_prompts_ = false;
}

std::vector<std::string> ZenzVerifyFixer::StartRerank() {
  if (focusing() || !FocusWinner().empty() || rerank_choices_.empty())
    return {};
  // A failed counter check may leave ordinary alternatives pending.
  // They must not inherit the direct comparison's replay permissions.
  if (stop_ == Stop::kDirectComparison) Finish(Stop::kPassed);
  std::vector<std::string> texts;
  for (const auto& choice : rerank_choices_) texts.push_back(Fold(choice.text));
  // The cached score cannot stand in for policy checks on mixed-script
  // or kana rewrites. Only confirm an equal-length kanji substitution.
  if (confirm_scored_pair_ &&
      (texts.size() != 2 || !ReplacesKanji(texts[0], texts[1])))
    confirm_scored_pair_ = false;
  rerank_pending_ = true;
  return texts;
}

void ZenzVerifyFixer::FinishRerank(size_t index) {
  if (!reranking()) return;
  if (index > 0 && index < rerank_choices_.size()) {
    focus_winner_ = std::move(rerank_choices_[index]);
    const bool linked = first_linked_choice_ && index >= first_linked_choice_;
    const bool both = index == two_word_choice_;
    if (linked) focus_winner_.replay = SegmentReplay::kJoinLastEdits;
    if (both) focus_winner_.replay = SegmentReplay::kReplaceBoth;
    focus_source_ =
        linked || both || index < first_strict_choice_ ? 0 : rerank_source_;
    review_winner_ = true;  // Require exact replay and recheck protection.
  }
  rerank_pending_ = false;
  rerank_choices_.clear();
  two_word_choice_ = 0;
  first_linked_choice_ = 0;
  linked_source_choice_ = 0;
}

std::string ZenzVerifyFixer::FocusTarget() const {
  if (reviewing()) return review_->target;
  return focus_index_ < focus_queue_.size()
             ? Fold(focus_queue_[focus_index_].text)
             : std::string();
}

bool ZenzVerifyFixer::FocusDecided() const {
  if (!focusing() || FocusWinner().empty()) return false;
  // Local evidence is a scheduling estimate, never a sentence score.
  // Leave close alternatives in contention until the next budget check.
  constexpr float kLead = 1.0f;
  return focus_best_ - focus_runner_up_ >= kLead &&
         focus_best_ - focus_initial_ >=
             focus_queue_[focus_index_].priority + kLead;
}

void ZenzVerifyFixer::FinishFocus() {
  focus_queue_.resize(focus_index_);
  review_.reset();
  review_input_.reset();
}

void ZenzVerifyFixer::AbortFocus() {
  rerank_pending_ = false;
  rerank_choices_.clear();
  two_word_choice_ = 0;
  first_linked_choice_ = 0;
  linked_source_choice_ = 0;
  review_.reset();
  review_input_.reset();
  review_winner_ = false;
  focus_started_ = true;
  focus_queue_.clear();
  focus_winner_ = {};
}

void ZenzVerifyFixer::ScoreFocus(const Tokens& tokens) {
  if (reranking() || !focusing() || !Spells(tokens, FocusTarget())) {
    AbortFocus();
    return;
  }
  const float score = ZenzVerifyTotal(tokens);
  if (DistantPair()) {
    if (score <= focus_best_ || !SupportsChanges(tokens, Fold(sentence_))) {
      ++focus_index_;
      ++focus_scored_;
      focus_best_ = focus_initial_ + 3.0f;
      return;
    }
    focus_queue_.resize(1);
  }
  if (reviewing()) {
    (*scores_)[{review_->slot, review_->target}] = score;
    if (review_->slot == 0 && review_->active_choice) {
      auto& edit = review_->choices[*review_->active_choice];
      edit.whole = score - focus_initial_;
      edit.full_checked = true;
    }
    AdvanceReview();
    return;
  }
  if (scores_) (*scores_)[{0, FocusTarget()}] = score;
  ++focus_scored_;
  ApplyFocusScore(score);
}

bool ZenzVerifyFixer::HasReusableFocusScore() const {
  return scores_ && !reviewing() && focus_index_ < focus_queue_.size() &&
         !FocusDecided() && scores_->contains({0, FocusTarget()});
}

bool ZenzVerifyFixer::ReuseFocusScore() {
  if (!HasReusableFocusScore()) return false;
  ApplyFocusScore(scores_->at({0, FocusTarget()}));
  return true;
}

void ZenzVerifyFixer::ApplyFocusScore(float score) {
  if (score > focus_best_) {
    if (!FocusWinner().empty()) focus_runner_up_ = focus_best_;
    focus_best_ = score;
    if (stop_ == Stop::kDirectComparison) review_winner_ = true;
    focus_winner_ = std::move(focus_queue_[focus_index_]);
  } else {
    focus_runner_up_ = std::max(focus_runner_up_, score);
  }
  ++focus_index_;
}

void ZenzVerifyFixer::Finish(Stop stop) {
  stop_ = stop;
  phase_ = Phase::kDone;
}

bool ZenzVerifyFixer::OfferScoredHomophone(std::vector<std::string> words,
                                           uint8_t index, uint8_t lower_mask) {
  if (!index || index >= words.size() || words.size() > zenz::kMaxHomophones ||
      words.front() != original_)
    return false;
  auto& value = words[index];
  if (!complete_prompts_ || has_kept_spelling() || !protected_.empty() ||
      value.empty() || value == original_ || value == sentence_ ||
      focus_started_ || !FocusWinner().empty() || focus_inputs_.empty() ||
      !CompleteWordScore(focus_inputs_.front().tokens, original_))
    return false;
  if (verifies_ == 1) {
    if ((stop_ != Stop::kPassed && stop_ != Stop::kNoPath) || fixes_ ||
        sentence_ != original_ || focus_inputs_.size() != 1)
      return false;
  } else {
    const bool rollback = stop_ == Stop::kScoreWorse &&
                          sentence_ == original_ && complete_rollback_score_;
    const auto baseline = std::find(words.begin(), words.end(), sentence_);
    if ((!rollback && stop_ != Stop::kPassed) || !fixes_ ||
        baseline == words.end() ||
        !(lower_mask & (1u << (baseline - words.begin()))) ||
        focus_inputs_.size() + rollback != static_cast<size_t>(verifies_) ||
        focus_inputs_.back().text != sentence_)
      return false;
    for (size_t i = 0; i < focus_inputs_.size(); ++i) {
      const auto& input = focus_inputs_[i];
      if (!input.ranges.empty() ||
          (i && !CompleteWordScore(input.tokens, input.text)))
        return false;
    }
  }
  focus_winner_.text = std::move(value);
  return true;
}

void ZenzVerifyFixer::OfferCompound(std::string value) {
  if (phase_ != Phase::kVerifySentence || verifies_ || fixes_ ||
      !protected_.empty() || !initial_collocations_.empty() || value.empty() ||
      value == original_)
    return;
  checking_compound_ = true;
  choices_ = {{std::move(value), 0.0f}};
  phase_ = Phase::kConvert;
  TryNextChoice();
}

void ZenzVerifyFixer::OnVerified(
    std::optional<std::vector<zenz::ZenzTokenInfo>> tokens,
    std::optional<float> initial_margin) {
  if (phase_ == Phase::kReadDigits) {
    // A causal score at each draft token predicts that token from
    // the preceding prefix alone. Never read past a mismatch.
    const std::string draft = std::exchange(digit_draft_, {});
    if (!draft.empty() && tokens && !Spells(*tokens, pending_text_ + draft)) {
      return;  // Retry the checked prefix without the draft.
    }
    if (tokens && !tokens->empty()) {
      size_t row = tokens->size() - 1;
      if (draft.find_first_not_of("0123456789") != std::string::npos) {
        absl::string_view rest = draft;
        while (!rest.empty() && row > 0) {
          const auto& token = (*tokens)[--row];
          if (!absl::ConsumeSuffix(&rest, token.bytes) || token.top.empty() ||
              token.top.front().bytes != token.bytes)
            return;
        }
        if (!rest.empty()) return;
        choices_[choice_].first += draft;
        phase_ = Phase::kConvert;
        pending_text_.clear();
        TryNextChoice();
        return;
      }
      if (!draft.empty()) {
        if (row < draft.size()) return;
        row -= draft.size();
        for (size_t i = 0; i < draft.size(); ++i) {
          const auto& bytes = (*tokens)[row + i].bytes;
          if (bytes.size() != 1 || bytes.front() != draft[i]) return;
        }
      }
      for (; row < tokens->size(); ++row) {
        const auto& token = (*tokens)[row];
        const auto best =
            std::find_if(token.top.begin(), token.top.end(),
                         [](const auto& c) { return !c.bytes.empty(); });
        if (best == token.top.end() || !IsAsciiDigitChar(best->bytes) ||
            digits_.size() >= kMaxNumberDigits)
          break;
        digits_ += best->bytes;
        pending_text_ += best->bytes;
        if (row + 1 == tokens->size() || token.bytes != best->bytes) return;
      }
    }
    // The number ends: convert with all of it.
    choices_[choice_].first += digits_;
    digits_.clear();
    phase_ = Phase::kConvert;
    pending_text_.clear();
    TryNextChoice();
    return;
  }
  if (phase_ != Phase::kVerifySentence) {
    return;
  }
  if (!tokens.has_value() || tokens->empty() ||
      (boundary_shift_ &&
       (!complete_prompts_ || !CompleteWordScore(*tokens, sentence_)))) {
    // The sentence is not checked: only checked text is shown, and a fix
    // stands only if its own check finds it better. Mozc's sentence stays.
    sentence_ = original_;
    prefix_.clear();
    Finish(Stop::kFailed);
    return;
  }
  if (checking_compound_) {
    checking_compound_ = false;
    // The dictionary compared the spellings. Check its unique match once,
    // without treating it as the original or scoring the original as well.
    if (!initial_margin || !complete_prompts_ ||
        !CompleteWordScore(*tokens, sentence_)) {
      sentence_ = original_;
      Finish(Stop::kFailed);
      return;
    }
    if (const auto against =
            FindDisagreement(*tokens, sentence_, kStrongPreference, protected_,
                             {}, MissingContinuation::kScoredToken)) {
      sentence_ = original_;
      // Only a unique first token spelling the entire original can rule
      // out another edit. Otherwise start the ordinary check from scratch.
      const auto& top = tokens->front().top;
      if (against->offset == 0 && top.front().bytes == original_ &&
          std::all_of(top.begin() + 1, top.end(), [&](const auto& choice) {
            return choice.logprob < top.front().logprob;
          })) {
        ++verifies_;
        Finish(Stop::kCompoundRejected);
      }
      return;
    }
    ++verifies_;
    ++fixes_;
    prefix_ = sentence_;
    Finish(Stop::kPassed);
    return;
  }
  if (++verifies_ > 1) initial_collocations_.clear();
  const float total = ZenzVerifyTotal(*tokens);
  if (scores_) {
    const std::string target = Fold(sentence_);
    if (Spells(*tokens, target)) (*scores_)[{0, target}] = total;
  }
  if (previous_.has_value() && total <= previous_->second) {
    // Zenz likes the fixed sentence less: keep the one before.
    if (!scores_ && !focus_inputs_.empty() &&
        !focus_inputs_.front().review_groups.empty()) {
      const auto target = Fold(sentence_);
      if (Spells(*tokens, target)) {
        inferior_target_ = target;
        strictly_inferior_ = total < previous_->second;
      }
    }
    complete_rollback_score_ = previous_->first == original_ &&
                               protected_.empty() &&
                               CompleteWordScore(*tokens, sentence_);
    sentence_ = previous_->first;
    prefix_ = previous_prefix_;
    protected_ = previous_protected_;
    boundary_shift_.reset();
    Finish(Stop::kScoreWorse);
    return;
  }
  // The shift was the sole fallback on an otherwise unchanged path.
  // Its evidence covers this exact segmentation, never a chain of edits.
  if (boundary_shift_) {
    verified_source_ = focus_source_;
    Finish(Stop::kPassed);
    return;
  }
  previous_ = {sentence_, total};
  previous_prefix_ = prefix_;
  previous_protected_ = protected_;
  verified_source_ = focus_source_;
  focus_inputs_.push_back({sentence_,
                           std::move(focus_groups_),
                           {},
                           std::move(*tokens),
                           focus_source_,
                           std::move(review_groups_)});
  FindNextEdit(initial_margin);
}

void ZenzVerifyFixer::FindNextEdit(std::optional<float> initial_margin) {
  auto& input = focus_inputs_.back();
  // Never carry a position into a different prefix. Keep these ranges
  // local to scoring, separate from user choices and dictionary entries.
  input.ranges = protected_;
  for (const auto& [prefix, pos] : kept_spellings_) {
    if (sentence_.starts_with(prefix)) input.ranges.emplace_back(pos, pos + 1);
  }
  const std::string checked = Fold(sentence_);
  boundary_shift_.reset();
  std::optional<ZenzVerifyDisagreement> weak;
  const bool allow_shift =
      !initial_margin && verifies_ == 1 && !fixes_ && complete_prompts_ &&
      input.source == 0 && input.ranges.empty() &&
      initial_collocations_.empty() && input.review_groups.size() >= 2 &&
      checked == sentence_;
  auto found = FindDisagreement(
      input.tokens, checked, threshold_, input.ranges, initial_collocations_,
      MissingContinuation::kLeastReported, allow_shift ? &weak : nullptr);
  // A weak early proposal with no dictionary path must not displace a
  // stronger one later in the word, or add choices to an ordinary edit.
  if (!found && initial_margin && *initial_margin < threshold_ &&
      verifies_ == 1 && complete_prompts_ && input.ranges.empty()) {
    found = FindZenzVerifyDisagreement(input.tokens, checked, *initial_margin,
                                       input.ranges, initial_collocations_);
    if (found) {
      // Avoid a digit draft or kana lookup for a kanji-only proposal.
      std::erase_if(found->choices, [](const auto& choice) {
        return !Util::IsScriptType(choice.first, Util::KANJI);
      });
      if (found->choices.empty()) found.reset();
    }
  }
  if (!found && weak && CompleteWordScore(input.tokens, checked)) {
    boundary_shift_ = ProposedShift(input.review_groups, checked, *weak);
    if (boundary_shift_) found = std::move(weak);
  }
  if (!found.has_value()) {
    Finish(Stop::kPassed);
    return;
  }
  if (fixes_ >= kMaxFixes) {
    Finish(Stop::kMaxFixes);
    return;
  }
  // Width folding keeps every character, so the offset in characters is the
  // same in the sentence.
  const size_t head_chars =
      Util::CharsLen(WholeChars(absl::string_view(checked).substr(0, found->offset)));
  head_ = std::string(Util::Utf8SubString(sentence_, 0, head_chars));
  choices_ = found->choices;
  choice_ = 0;
  phase_ = Phase::kConvert;
  TryNextChoice();
}

void ZenzVerifyFixer::TryNextChoice() {
  for (; choice_ < choices_.size(); ++choice_) {
    std::string& ch = choices_[choice_].first;
    if (digits_.empty() && pending_text_.empty() && IsAsciiDigitChar(ch) &&
        phase_ == Phase::kConvert && !reading_digits_done_.contains(choice_)) {
      // A number is one unit: take the whole of it as Zenz writes it.
      reading_digits_done_.insert(choice_);
      draft_attempted_ = false;
      phase_ = Phase::kReadDigits;
      pending_text_ = absl::StrCat(
          japanese::FullWidthAsciiToHalfWidthAscii(head_), ch);
      return;
    }
    std::string prefix = head_ + ch;
    if (seen_prefixes_.contains(prefix)) {
      Finish(Stop::kSameConstraint);
      return;
    }
    pending_text_ = std::move(prefix);
    phase_ = Phase::kConvert;
    return;  // Ask for the conversion.
  }
  // A missed optional shift must not suppress review of the original.
  if (boundary_shift_) {
    boundary_shift_.reset();
    Finish(Stop::kPassed);
    return;
  }
  Finish(Stop::kNoPath);
}

void ZenzVerifyFixer::OnKeptSpelling() {
  if (checking_compound_) return OnConverted({});
  if (phase_ != Phase::kConvert || pending_text_.empty()) return;
  pending_text_.clear();
  // Bound skipped positions independently of accepted fixes.
  if (kept_spellings_.size() >= kMaxFixes) {
    Finish(Stop::kKeptWord);
    return;
  }
  const size_t pos = Util::CharsLen(head_);
  kept_spellings_.push_back(
      {std::string(Util::Utf8SubString(sentence_, 0, pos + 1)), pos});
  reading_digits_done_.clear();
  FindNextEdit();
}

void ZenzVerifyFixer::OnConverted(const ConversionResult& result) {
  if (phase_ != Phase::kConvert || pending_text_.empty()) {
    return;
  }
  const std::string prefix = std::move(pending_text_);
  pending_text_.clear();
  if (checking_compound_) {
    checking_compound_ = result.applied && !result.kept_word &&
                         result.value == prefix &&
                         result.protected_ranges.empty();
    if (checking_compound_) sentence_ = result.value;
    choices_.clear();
    phase_ = Phase::kVerifySentence;
    return;
  }
  if (result.kept_word) {
    // Keep the preceding sentence, including any earlier accepted fixes.
    Finish(Stop::kKeptWord);
    return;
  }
  if (result.applied && SameTextPrefix(result.value, prefix)) {
    seen_prefixes_.insert(prefix);
    ++fixes_;
    sentence_ = result.value;
    prefix_ = prefix;
    protected_ = result.protected_ranges;
    reading_digits_done_.clear();
    phase_ = Phase::kVerifySentence;
    return;
  }
  ++choice_;
  TryNextChoice();
}

}  // namespace mozc::session
