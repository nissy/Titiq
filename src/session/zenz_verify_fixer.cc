// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/zenz_verify_fixer.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <optional>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include "absl/algorithm/container.h"
#include "absl/strings/match.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "base/strings/japanese.h"
#include "base/util.h"
#include "zenz/zenz_token_info.h"

namespace mozc::session {
namespace {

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

bool IsKatakana(absl::string_view text) {
  // IsScriptType takes ー in a katakana word, but not on its own.
  return text == "ー" ||
         (!text.empty() && Util::IsScriptType(text, Util::KATAKANA));
}

// Full and half width ASCII count as the same: the rewriters set the width.
bool SameTextPrefix(absl::string_view value, absl::string_view prefix) {
  return absl::StartsWith(Fold(value), Fold(prefix));
}

}  // namespace

std::optional<ZenzVerifyDisagreement> FindZenzVerifyDisagreement(
    const std::vector<zenz::ZenzTokenInfo>& tokens, absl::string_view sentence,
    float threshold, const ZenzProtectedRanges& protected_ranges) {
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
    // The sentence's own token, or less than the least likely reported.
    std::optional<float> seen;
    float least = 0.0f;
    for (const zenz::ZenzTokenAlternative& c : step.top) {
      least = std::min(least, c.logprob);
      if (Continues(c.bytes, rest)) {
        seen = std::max(seen.value_or(c.logprob), c.logprob);
      }
    }
    const float path = seen.value_or(least);
    const float margin = tops.front()->logprob - path;
    if (margin < threshold) {
      continue;
    }
    ZenzVerifyDisagreement found;
    found.offset = sentence.size() - rest.size();
    found.margin = margin;
    for (const zenz::ZenzTokenAlternative* c : tops) {
      if (Continues(c->bytes, rest) || c->logprob - path < threshold) {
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

float ZenzVerifyTotal(const std::vector<zenz::ZenzTokenInfo>& tokens) {
  float total = 0.0f;
  for (const zenz::ZenzTokenInfo& token : tokens) {
    total += token.logprob;
  }
  return total;
}

ZenzVerifyFixer::ZenzVerifyFixer(std::string sentence, float threshold,
                                 ZenzProtectedRanges protected_ranges)
    : original_(sentence),
      threshold_(threshold),
      sentence_(std::move(sentence)),
      protected_(std::move(protected_ranges)) {
  if (sentence_.empty()) {
    Finish(Stop::kPassed);
  }
}

ZenzVerifyFixer::Step ZenzVerifyFixer::NextStep() const {
  switch (phase_) {
    case Phase::kVerifySentence:
      // Zenz writes ASCII in half width.
      return {Step::Kind::kVerify,
              japanese::FullWidthAsciiToHalfWidthAscii(sentence_)};
    case Phase::kReadDigits:
    case Phase::kReadKatakana:
      return {Step::Kind::kVerify, pending_text_};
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
  constexpr float kStrongPreference = 3.0f;
  using Check = SurfacePrefixConstraint::SpellingCheck;
  auto words = katakana_words_;
  if (!katakana_prefix_.empty()) words.push_back(katakana_place_);
  const bool check_whole =
      short_without_context || choices_[choice_].second < kStrongPreference;
  return {.prefix = pending_text_,
          .keep_kanji_words = short_without_context,
          .katakana_words = std::move(words),
          .proposes_katakana_word = !katakana_prefix_.empty(),
          .purpose = SurfacePrefixConstraint::Purpose::kCheckSuggestion,
          .reviewed_value = sentence_,
          .spelling_check = check_whole ? Check::kBoth : Check::kWord};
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

struct Edit {
  float priority;
  size_t segment;
  std::string word;
};

// Compare at a token boundary inside both spellings of this segment.
// A differing byte inside a UTF-8 character is not a token boundary.
std::optional<float> LocalGain(const Tokens& tokens, absl::string_view original,
                               absl::string_view alternate, size_t end) {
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
        if (!alt.bytes.empty() && std::isfinite(gain) && gain >= 1.0f &&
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
                             const Tokens& tokens, const std::string& text) {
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
      for (size_t j = 1; j < group.size(); ++j) {
        if (group[j].empty()) continue;
        std::string alt = original;
        const auto word = Fold(group[j]);
        alt.replace(folded, folded_end - folded, word);
        if (!seen.insert(alt).second) continue;
        if (auto gain = LocalGain(tokens, original, alt,
                                  std::min(folded_end, folded + word.size()))) {
          edits.push_back({*gain - 0.15f * (j - 1), i, group[j]});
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
}  // namespace

void ZenzVerifyFixer::StartFocus(const std::string& baseline) {
  if (!done() || focus_started_ || stop_ == Stop::kFailed ||
      stop_ == Stop::kKeptWord)
    return;
  focus_started_ = true;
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
    break;
  }
  focus_inputs_.clear();
}

std::string ZenzVerifyFixer::FocusTarget() const {
  return focusing() ? Fold(focus_queue_[focus_index_].text) : std::string();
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

void ZenzVerifyFixer::AbortFocus() {
  focus_started_ = true;
  focus_queue_.clear();
  focus_winner_ = {};
}

void ZenzVerifyFixer::ScoreFocus(const Tokens& tokens) {
  if (!focusing() || !Spells(tokens, FocusTarget())) {
    AbortFocus();
    return;
  }
  const float score = ZenzVerifyTotal(tokens);
  if (score > focus_best_) {
    if (!FocusWinner().empty()) focus_runner_up_ = focus_best_;
    focus_best_ = score;
    focus_winner_ = std::move(focus_queue_[focus_index_]);
  } else {
    focus_runner_up_ = std::max(focus_runner_up_, score);
  }
  ++focus_index_;
}

void ZenzVerifyFixer::RestorePrevious() {
  sentence_ = previous_->sentence;
  prefix_ = previous_->prefix;
  protected_ = previous_->protected_ranges;
  katakana_words_ = previous_->katakana_words;
  readings_ = previous_->readings;
}

void ZenzVerifyFixer::Finish(Stop stop) {
  stop_ = stop;
  phase_ = Phase::kDone;
}

void ZenzVerifyFixer::OnVerified(
    std::optional<std::vector<zenz::ZenzTokenInfo>> tokens) {
  if (phase_ == Phase::kReadDigits) {
    // The next digit Zenz writes after the number so far, from what it
    // writes after the checked text.
    std::string next;
    if (tokens.has_value() && !tokens->empty()) {
      for (const zenz::ZenzTokenAlternative& c : tokens->back().top) {
        if (!c.bytes.empty()) {
          next = c.bytes;
          break;
        }
      }
    }
    if (IsAsciiDigitChar(next) &&
        static_cast<int>(digits_.size()) < kMaxNumberDigits) {
      digits_ += next;
      pending_text_ += next;
      return;  // Read on.
    }
    // The number ends: convert with all of it.
    choices_[choice_].first += digits_;
    digits_.clear();
    phase_ = Phase::kConvert;
    pending_text_.clear();
    TryNextChoice();
    return;
  }
  if (phase_ == Phase::kReadKatakana) {
    if (tokens.has_value()) OnKatakanaRead(*tokens);
    pending_text_.clear();
    phase_ = Phase::kConvert;
    TryNextChoice();
    return;
  }
  if (phase_ != Phase::kVerifySentence) {
    return;
  }
  if (!tokens.has_value() || tokens->empty()) {
    // The sentence is not checked: only checked text is shown, and a fix
    // stands only if its own check finds it better. Mozc's sentence stays.
    sentence_ = original_;
    prefix_.clear();
    katakana_words_.clear();
    Finish(Stop::kFailed);
    return;
  }
  ++verifies_;
  const float total = ZenzVerifyTotal(*tokens);
  if (!katakana_prefix_.empty()) {
    const float gain = total - previous_->total;
    if (gain <= kKatakanaWordGain) {
      // Not the whole word: go on with the character alone, as before it.
      // At the end of the reading both can spell the same prefix.
      seen_prefixes_.erase(katakana_prefix_);
      katakana_prefix_.clear();
      RestorePrevious();
      --fixes_;
      phase_ = Phase::kConvert;
      TryNextChoice();
      return;
    }
    katakana_prefix_.clear();
  }
  if (previous_.has_value() && total <= previous_->total) {
    // Zenz likes the fixed sentence less: keep the one before.
    RestorePrevious();
    Finish(Stop::kScoreWorse);
    return;
  }
  previous_ = {sentence_,  total,           prefix_,
               protected_, katakana_words_, readings_};
  focus_inputs_.push_back({sentence_,
                           std::move(focus_groups_),
                           {},
                           std::move(*tokens),
                           focus_source_});
  FindNextEdit();
}

void ZenzVerifyFixer::FindNextEdit() {
  auto& input = focus_inputs_.back();
  // Never carry a position into a different prefix. Keep these ranges
  // local to scoring, separate from user choices and dictionary entries.
  input.ranges = protected_;
  for (const auto& [prefix, pos] : kept_spellings_) {
    if (sentence_.starts_with(prefix)) input.ranges.emplace_back(pos, pos + 1);
  }
  const std::string checked = Fold(sentence_);
  const auto found = FindZenzVerifyDisagreement(input.tokens, checked,
                                                threshold_, input.ranges);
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
  katakana_done_.clear();
  katakana_prefix_.clear();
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
      phase_ = Phase::kReadDigits;
      pending_text_ = absl::StrCat(
          japanese::FullWidthAsciiToHalfWidthAscii(head_), ch);
      return;
    }
    if (IsKatakana(ch) && katakana_done_.insert(choice_).second) {
      // So is a katakana word. Show Zenz the rest of the reading in katakana
      // once: the word ends where Zenz would write something else.
      katakana_rest_ = KatakanaAfterHead();
      if (katakana_rest_.text.starts_with(ch)) {
        phase_ = Phase::kReadKatakana;
        pending_text_ = Fold(head_) + katakana_rest_.text;
        return;
      }
    }
    if (!katakana_prefix_.empty() &&
        !seen_prefixes_.contains(katakana_prefix_)) {
      pending_text_ = katakana_prefix_;
      phase_ = Phase::kConvert;
      return;
    }
    katakana_prefix_.clear();
    std::string prefix = head_ + ch;
    if (seen_prefixes_.contains(prefix)) {
      Finish(Stop::kSameConstraint);
      return;
    }
    pending_text_ = std::move(prefix);
    phase_ = Phase::kConvert;
    return;  // Ask for the conversion.
  }
  Finish(Stop::kNoPath);
}

ZenzVerifyFixer::KatakanaRest ZenzVerifyFixer::KatakanaAfterHead() const {
  absl::string_view head = head_;
  KatakanaRest rest;
  std::string reading;
  bool found = false;
  bool cut = false;
  for (const auto& [key, value, length] : readings_) {
    // Read as another word: places after it are not those of the reading.
    if (length != key.size()) {
      if (!found) return {};
      cut = true;
      break;
    }
    if (found) {
      reading += key;
      continue;
    }
    if (!head.empty() && head.starts_with(value)) {
      head.remove_prefix(value.size());
      rest.begin += length;
      continue;
    }
    // The edit is in this segment. Kana before it spells its own reading;
    // where kanji comes first the place is unknown.
    if (!absl::string_view(value).starts_with(head)) return {};
    const std::string kana = japanese::HiraganaToKatakana(head);
    const std::string key_kana = japanese::HiraganaToKatakana(key);
    if (!key_kana.starts_with(kana)) return {};
    reading = key_kana.substr(kana.size());
    rest.begin += kana.size();
    found = true;
  }
  if (!found) return {};
  const std::string kana = japanese::HiraganaToKatakana(reading);
  size_t end = 0;
  size_t chars = 0;
  // Punctuation, digits and letters end the word whatever Zenz says.
  while (end < kana.size()) {
    const size_t length = WholeCharLen(absl::string_view(kana).substr(end));
    if (length == 0 ||
        !IsKatakana(absl::string_view(kana).substr(end, length))) {
      cut = false;
      break;
    }
    if (chars == kMaxKatakanaWordChars) {
      cut = true;
      break;
    }
    end += length;
    ++chars;
  }
  rest.text = kana.substr(0, end);
  rest.goes_on = cut;
  return rest;
}

void ZenzVerifyFixer::OnKatakanaRead(const Tokens& tokens) {
  const absl::string_view text = pending_text_;
  if (!Spells(tokens, text)) return;
  const size_t begin = Fold(head_).size();
  size_t pos = 0;
  std::string next;
  for (const zenz::ZenzTokenInfo& token : tokens) {
    // The choice's own character is Zenz's already.
    if (pos > begin) {
      const zenz::ZenzTokenAlternative* top = nullptr;
      for (const zenz::ZenzTokenAlternative& c : token.top) {
        if (!c.bytes.empty()) {
          top = &c;
          break;
        }
      }
      if (pos == text.size()) break;
      if (top == nullptr) return;
      if (!Continues(top->bytes, text.substr(pos))) {
        next = FirstChar(top->bytes);
        break;
      }
    }
    pos += token.bytes.size();
  }
  const absl::string_view word = text.substr(begin, pos - begin);
  if (!IsKatakana(word)) return;
  // The katakana Mozc already had before it belongs to the word.
  size_t chars = Util::CharsLen(word);
  size_t before = 0;
  for (size_t i = Util::CharsLen(head_);
       i > 0 && IsKatakana(Util::Utf8SubString(head_, i - 1, 1)); --i) {
    ++chars;
    before += Util::Utf8SubString(head_, i - 1, 1).size();
  }
  if (chars < kMinKatakanaWordChars) return;
  if (pos == text.size()) {
    // Nothing in kana follows in the reading, or it was not all shown.
    if (katakana_rest_.goes_on) return;
  } else if (next.empty() || IsKatakana(next)) {
    // Zenz reads another katakana here: the word is not this reading.
    return;
  }
  katakana_prefix_ = absl::StrCat(head_, word, next);
  const size_t place = katakana_rest_.begin;
  katakana_place_ = {place - std::min(before, place), place + word.size()};
}

void ZenzVerifyFixer::OnKeptSpelling() {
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
  if (result.kept_word && !katakana_prefix_.empty()) {
    // Only the whole word is refused here; the character is judged alone.
    katakana_prefix_.clear();
    TryNextChoice();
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
    readings_ = result.readings;
    if (!katakana_prefix_.empty()) katakana_words_.push_back(katakana_place_);
    reading_digits_done_.clear();
    phase_ = Phase::kVerifySentence;
    return;
  }
  if (!katakana_prefix_.empty()) {
    // No path with the whole word: go on with the character alone.
    katakana_prefix_.clear();
  } else {
    ++choice_;
  }
  TryNextChoice();
}

}  // namespace mozc::session
