// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/zenz_verify_fixer.h"

#include <algorithm>
#include <cstddef>
#include <optional>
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
      return {Step::Kind::kVerify, pending_text_};
    case Phase::kConvert:
      return {Step::Kind::kConvert, pending_text_};
    case Phase::kDone:
      break;
  }
  return {};
}

std::string ZenzVerifyFixer::DictionarySpellingForCheck(
    bool short_without_context) const {
  // A margin of 3 corresponds to about 20:1 in token likelihood. Consider
  // the actual proposal, since the first choice may have had no path.
  constexpr float kStrongPreference = 3.0f;
  if (phase_ != Phase::kConvert ||
      (!short_without_context &&
       choices_[choice_].second >= kStrongPreference)) {
    return {};
  }
  return sentence_;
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
  if (phase_ != Phase::kVerifySentence) {
    return;
  }
  if (!tokens.has_value() || tokens->empty()) {
    // The sentence is not checked: only checked text is shown, and a fix
    // stands only if its own check finds it better. Mozc's sentence stays.
    sentence_ = original_;
    prefix_.clear();
    Finish(Stop::kFailed);
    return;
  }
  ++verifies_;
  const std::string checked =
      japanese::FullWidthAsciiToHalfWidthAscii(sentence_);
  const float total = ZenzVerifyTotal(*tokens);
  if (previous_.has_value() && total <= previous_->second) {
    // Zenz likes the fixed sentence less: keep the one before.
    sentence_ = previous_->first;
    prefix_ = previous_prefix_;
    protected_ = previous_protected_;
    Finish(Stop::kScoreWorse);
    return;
  }
  previous_ = {sentence_, total};
  previous_prefix_ = prefix_;
  previous_protected_ = protected_;
  const std::optional<ZenzVerifyDisagreement> found =
      FindZenzVerifyDisagreement(*tokens, checked, threshold_, protected_);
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
  Finish(Stop::kNoPath);
}

void ZenzVerifyFixer::OnConverted(const ConversionResult& result) {
  if (phase_ != Phase::kConvert || pending_text_.empty()) {
    return;
  }
  const std::string prefix = std::move(pending_text_);
  pending_text_.clear();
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
