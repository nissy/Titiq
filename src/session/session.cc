// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

// Session class of Mozc server.

#include "session/session.h"

#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <initializer_list>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/strings/ascii.h"
#include "absl/strings/match.h"
#include "absl/strings/numbers.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "base/clock.h"
#include "base/strings/unicode.h"
#include "base/util.h"
#include "composer/composer.h"
#include "composer/english_input_exceptions.h"
#include "composer/key_event_util.h"
#include "composer/table.h"
#include "engine/engine_converter_interface.h"
#include "engine/engine_interface.h"
#include "engine/pinned_candidate_store.h"
#include "engine/zenz_rejection_store.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "session/ime_context.h"
#include "session/key_event_transformer.h"
#include "session/keymap.h"
#include "session/vertical_writing_key_transform.h"
#include "session/zenz_client_context.h"
#include "session/zenz_confidence_gate.h"
#include "session/zenz_client_factory.h"
#include "session/zenz_context_assembler.h"
#include "session/zenz_output_validator.h"
#include "session/zenz_prompt_builder.h"
#include "session/zenz_proper_noun_protection.h"
#include "session/zenz_text_privacy_analyzer.h"
#include "transliteration/transliteration.h"

#ifdef __APPLE__
#include <TargetConditionals.h>  // for TARGET_OS_IPHONE
#endif                           // __APPLE__

namespace mozc {
namespace session {
namespace {

using ::mozc::engine::ConversionPreferences;
using ::mozc::engine::EngineConverterInterface;

#if defined(TITIQ_VERIFY_INSTANCE)
// Checker builds only: the same lines, with the time in microseconds, go to
// the file TITIQ_VERIFY_ZENZ_TRACE names, for measuring when Zenz starts,
// what it is asked and what is dropped. The lines never carry typed text.
void ZenzDebugOutput(absl::string_view message) {
  static FILE* const file = [] {
    const char* const path = std::getenv("TITIQ_VERIFY_ZENZ_TRACE");
    return path != nullptr && path[0] == '/' ? std::fopen(path, "a") : nullptr;
  }();
  if (file == nullptr) {
    return;
  }
  const int64_t usec = std::chrono::duration_cast<std::chrono::microseconds>(
                           std::chrono::steady_clock::now().time_since_epoch())
                           .count();
  std::fprintf(file, "%lld %.*s\n", static_cast<long long>(usec),
               static_cast<int>(message.size()), message.data());
  std::fflush(file);
}
#else
void ZenzDebugOutput(absl::string_view) {}
#endif

std::string ZenzRedactedTextStats(absl::string_view label,
                                  absl::string_view text) {
  return absl::StrCat(
      label, "_bytes=", text.size(),
      " ", label, "_chars=", Util::CharsLen(text));
}

std::string ZenzBool(bool value) {
  return value ? "true" : "false";
}

// Debug-only: says why an eligible live conversion was not sent to Zenz, so
// that a measurement can tell it from a rejected Zenz result. The reason is a
// fixed symbolic string; it never carries the user's text.
void SetZenzNotSentReason(absl::string_view reason,
                          commands::Command* command) {
  if (command != nullptr) {
    command->mutable_output()->set_zenz_live_correction_debug(
        std::string(reason));
  }
}

// Maximum size of multiple undo stack.
const size_t kMultipleUndoMaxSize = 10;

// Avoid teaching one-character particles or accidental raw commits as strong
// user segment history when the user cancels a conversion and immediately
// commits the restored hiragana preedit.
constexpr size_t kMinRerankedPreeditCommitCharsAfterConvertCancel = 2;

// The keymap uses integer milliseconds, like the normal live conversion UI.
// Delay(0) is a no-op; all positive delays suspend the command sequence.
std::optional<uint32_t> ParseKeymapDelay(absl::string_view command) {
  if (!command.starts_with("Delay(") || !command.ends_with(")")) {
    return std::nullopt;
  }
  const absl::string_view digits = command.substr(6, command.size() - 7);
  if (digits.empty() || digits.size() > 4 ||
      !std::all_of(digits.begin(), digits.end(),
                   [](char c) { return c >= '0' && c <= '9'; })) {
    return std::nullopt;
  }
  uint32_t delay = 0;
  if (!absl::SimpleAtoi(digits, &delay) || delay > 5000) {
    return std::nullopt;
  }
  return delay;
}

// Default minimum composition length before live conversion is allowed.
// Single-character input is often a particle such as 「に」「を」「が」,
// and converting it to a kanji such as 「二」 too eagerly is noisy.
// The value is user-configurable via Config::live_conversion_min_key_length.
constexpr uint32_t kDefaultLiveConversionMinKeyLength = 2;
constexpr uint32_t kMinLiveConversionMinKeyLength = 1;
constexpr uint32_t kMaxLiveConversionMinKeyLength = 20;

// How long after live conversion shows Mozc's text Zenz is asked to check it:
// at once. A check takes a few milliseconds and the next key drops it, so
// waiting saves little and only delays the fix.
constexpr uint32_t kZenzLiveCorrectionDelayMsec = 0;
// How often the session asks for Zenz's answer while it waits: often, as a
// check answers in a few milliseconds and asking costs next to nothing.
constexpr uint32_t kDefaultZenzLiveCorrectionPollMsec = 4;
// Live conversion's text waits this long at most for Zenz's check; past it
// the scorer is taken as not answering and Mozc's text is shown. About twice
// the longest check measured on the CPU alone (144 ms).
constexpr uint32_t kZenzLiveHoldMaxMsec = 300;
// Space with live conversion off waits this long at most for Zenz's check
// before it shows Mozc's conversion, asking again every few milliseconds.
constexpr uint32_t kZenzVerifyOnSpaceWaitMsec = 80;
constexpr uint32_t kZenzVerifyOnSpacePollMsec = 4;
// Asked for the check's answer, the session waits for it this long at most
// before it answers: the answer is shown as soon as it is there, not at the
// next ask. Keys typed meanwhile wait as long, and none is lost.
constexpr uint32_t kZenzCheckAnswerWaitMsec = 10;
constexpr uint32_t kDefaultZenzLiveCorrectionMinKeyLength = 2;

bool IsLiveConversionTrailingDecorativeSymbol(char32_t c) {
  switch (c) {
    case 0x007E:  // ~
    case 0xFF5E:  // ～
    case 0x301C:  // 〜
    case 0x30FC:  // ー
    case 0x2015:  // ―
    case 0x2025:  // ‥
    case 0x2026:  // …
    case 0x0021:  // !
    case 0xFF01:  // ！
    case 0x003F:  // ?
    case 0xFF1F:  // ？
    case 0x3002:  // 。
    case 0x3001:  // 、
    case 0x002C:  // ,
    case 0xFF0C:  // ，
    case 0x002E:  // .
    case 0xFF0E:  // ．
      return true;
    default:
      return false;
  }
}

bool ContainsStringView(std::initializer_list<absl::string_view> values,
                        absl::string_view target) {
  for (absl::string_view value : values) {
    if (value == target) {
      return true;
    }
  }
  return false;
}

// A CANDIDATE_ONLY English surface is an explicit choice, even if Zenz's
// fix proposes it.
// Unlike the former guard, this does not prevent Japanese live conversion.
bool IsCandidateOnlyAutomaticEnglishValue(
    const ImeContext& context, absl::string_view automatic_value) {
  const config::Config& config = context.GetConfig();
  const composer::Composer& composer = context.composer();
  if (!config.enable_english_input_exceptions() ||
      config.preedit_method() != config::Config::ROMAN ||
      context.GetRequest().special_romanji_table() !=
          commands::Request::DEFAULT_TABLE ||
      composer.GetInputMode() != transliteration::HIRAGANA ||
      composer.suppress_language_aware_raw_input() ||
      composer.GetInputFieldType() == commands::Context::PASSWORD ||
      composer.GetCursor() != composer.GetLength()) {
    return false;
  }
  const auto* rule = composer::EnglishInputExceptions::Find(
      config, composer.GetRawString());
  return rule != nullptr &&
         rule->behavior() ==
             composer::EnglishInputExceptions::Entry::CANDIDATE_ONLY &&
         rule->preferred() == automatic_value;
}

bool ShouldSkipLiveConversionForCompositionKey(
    absl::string_view key, size_t min_key_length) {
  if (Util::CharsLen(key) < min_key_length) {
    return true;
  }

  absl::string_view core = key;
  bool has_decorative_tail = false;

  while (!core.empty()) {
    absl::string_view rest;
    char32_t last = 0;
    if (!Util::SplitLastChar32(core, &rest, &last)) {
      break;
    }
    if (!IsLiveConversionTrailingDecorativeSymbol(last)) {
      break;
    }
    has_decorative_tail = true;
    core = rest;
  }

  if (!has_decorative_tail) {
    return false;
  }

  // Pure symbol sequences such as "~~" do not need live conversion.
  if (core.empty()) {
    return true;
  }

  // "え~", "へー", "ん？" should stay as kana while typing.
  // But longer readings such as "きょう~" may still be live-converted.
  if (Util::CharsLen(core) >= min_key_length) {
    return false;
  }

  return Util::IsScriptType(core, Util::HIRAGANA);
}

bool ShouldKeepPendingLiveConversionForTransientSokuon(absl::string_view key) {
  if (key.empty() || !Util::IsScriptType(key, Util::HIRAGANA)) {
    return false;
  }

  absl::string_view rest;
  char32_t last = 0;
  if (!Util::SplitLastChar32(key, &rest, &last) || last != U'っ') {
    return false;
  }

  if (Util::CharsLen(rest) < 2) {
    return false;
  }

  absl::string_view before_rest;
  char32_t previous = 0;
  if (Util::SplitLastChar32(rest, &before_rest, &previous) &&
      previous == U'っ') {
    return false;
  }

  // This is aimed at transient sokuon forms that commonly recover on the
  // next kana, e.g. 「おもっ」→「おもって」 and 「くさっ」→「くさって」.
  // Keep this list narrow so expressive atoms such as 「やっっ」 and 「ふんっ」
  // continue to use the existing composition-only behavior.
  const auto has_transient_stem_suffix = [&](absl::string_view stem) {
    if (!absl::EndsWith(rest, stem)) {
      return false;
    }

    const absl::string_view prefix = rest.substr(0, rest.size() - stem.size());
    if (prefix.empty()) {
      return true;
    }

    // Allow common short functional prefixes within the same composition,
    // e.g. 「とおもっ」→「と思って」 and 「をさわっ」→「を触って」.
    return ContainsStringView({
        "と", "を", "に", "が", "は", "も", "で", "へ",
        "から", "まで", "より",
    }, prefix);
  };

  return has_transient_stem_suffix("おも") ||  // 思っ...
         has_transient_stem_suffix("くさ") ||  // 腐っ...
         has_transient_stem_suffix("さわ") ||  // 触っ...
         has_transient_stem_suffix("かえ") ||  // 帰っ...
         has_transient_stem_suffix("わら") ||  // 笑っ...
         has_transient_stem_suffix("おこ") ||  // 怒っ...
         has_transient_stem_suffix("まよ") ||  // 迷っ...
         has_transient_stem_suffix("のこ") ||  // 残っ...
         has_transient_stem_suffix("ひろ") ||  // 拾っ...
         has_transient_stem_suffix("ふと") ||  // 太っ...
         has_transient_stem_suffix("あた") ||  // 当たっ...
         has_transient_stem_suffix("あら") ||  // 洗っ...
         has_transient_stem_suffix("うつ") ||  // 打っ...
         has_transient_stem_suffix("うた") ||  // 歌っ...
         has_transient_stem_suffix("けず") ||  // 削っ...
         has_transient_stem_suffix("しぼ") ||  // 絞っ...
         has_transient_stem_suffix("すわ") ||  // 座っ...
         has_transient_stem_suffix("とま") ||  // 止まっ...
         has_transient_stem_suffix("なお") ||  // 直っ...
         has_transient_stem_suffix("のぼ") ||  // 登っ...
         has_transient_stem_suffix("はし") ||  // 走っ...
         has_transient_stem_suffix("まわ");    // 回っ...
}

size_t CountSurfaceOccurrences(absl::string_view value,
                               absl::string_view surface) {
  if (surface.empty()) {
    return 0;
  }

  size_t count = 0;
  size_t pos = 0;
  while ((pos = value.find(surface, pos)) != absl::string_view::npos) {
    ++count;
    pos += surface.size();
  }
  return count;
}

std::vector<engine::ZenzSegment> ZenzSegmentsOf(
    const engine::ConversionForCheck& conversion) {
  std::vector<engine::ZenzSegment> segments;
  segments.reserve(conversion.segments.size());
  for (const engine::ConversionForCheck::Segment& segment :
       conversion.segments) {
    segments.push_back({segment.key, segment.value, segment.content_key,
                        segment.content_value});
  }
  return segments;
}

// The reading of Mozc's own text: where Mozc fixed a typing or spelling
// mistake, the fixed reading (ふんいき for a typed ふいんき).
std::string ReadingOfConversion(const engine::ConversionForCheck& conversion) {
  std::string reading;
  for (const engine::ConversionForCheck::Segment& segment :
       conversion.segments) {
    reading += segment.reading.empty() ? segment.key : segment.reading;
  }
  return reading;
}

// The character ranges of Mozc's conversion that Zenz's check must leave as
// they are: the user's words, and the system dictionary's proper nouns that
// ShouldProtectSelectedSystemProperNoun() keeps.
// `conversion`'s proper nouns are placed in ReadingOfConversion(conversion).
std::vector<std::pair<size_t, size_t>> ZenzVerifyProtectedRanges(
    const engine::ConversionForCheck& conversion) {
  const std::string key = ReadingOfConversion(conversion);
  std::vector<std::pair<size_t, size_t>> ranges = conversion.user_ranges;
  for (const converter::ProperNounSpan& name : conversion.proper_nouns) {
    if (!kProtectSystemGeographicNames && name.is_geographic_name &&
        !name.verified_personal_full_name) {
      continue;
    }
    if (!ShouldProtectSelectedSystemProperNoun(
            name.key, name.value, name.token_readings,
            name.verified_personal_full_name)) {
      continue;
    }
    if (CountSurfaceOccurrences(conversion.value, name.value) != 1 ||
        name.value_offset > conversion.value.size() ||
        conversion.value.compare(name.value_offset, name.value.size(),
                                 name.value) != 0 ||
        name.key_offset > key.size() ||
        key.compare(name.key_offset, name.key.size(), name.key) != 0) {
      continue;
    }
    const size_t first = Util::CharsLen(
        absl::string_view(conversion.value).substr(0, name.value_offset));
    ranges.emplace_back(first, first + Util::CharsLen(name.value));
  }
  return ranges;
}

// ZenzVerifyProtectedRanges() as (where the word starts in
// ReadingOfConversion() (bytes), the word). A user's word is placed by its
// segment, and in the segment by its content word when it is not the whole
// segment (see UserWordRange()).
std::vector<std::pair<size_t, std::string>> ZenzVerifyProtectedWords(
    const engine::ConversionForCheck& conversion) {
  const std::vector<std::pair<size_t, size_t>> ranges =
      ZenzVerifyProtectedRanges(conversion);
  std::vector<std::pair<size_t, std::string>> words;
  words.reserve(ranges.size());
  for (size_t i = 0; i < ranges.size(); ++i) {
    const auto [first, second] = ranges[i];
    std::optional<size_t> key_offset;
    if (i < conversion.user_ranges.size()) {
      size_t chars = 0;
      size_t offset = 0;
      for (const engine::ConversionForCheck::Segment& segment :
           conversion.segments) {
        const absl::string_view reading =
            segment.reading.empty() ? segment.key : segment.reading;
        const size_t length = Util::CharsLen(segment.value);
        if (first < chars + length) {
          if (first > chars && !segment.content_key.empty()) {
            const size_t at = reading.find(segment.content_key);
            if (at != absl::string_view::npos) {
              offset += at;
            }
          }
          key_offset = offset;
          break;
        }
        chars += length;
        offset += reading.size();
      }
    } else {
      for (const converter::ProperNounSpan& name : conversion.proper_nouns) {
        if (name.value_offset <= conversion.value.size() &&
            Util::CharsLen(absl::string_view(conversion.value)
                               .substr(0, name.value_offset)) == first) {
          key_offset = name.key_offset;
          break;
        }
      }
    }
    if (key_offset.has_value()) {
      words.emplace_back(*key_offset,
                         std::string(Util::Utf8SubString(
                             conversion.value, first, second - first)));
    }
  }
  return words;
}

size_t GetLiveConversionMinKeyLength(const config::Config& config) {
  const uint32_t value = config.has_live_conversion_min_key_length()
                             ? config.live_conversion_min_key_length()
                             : kDefaultLiveConversionMinKeyLength;
  return static_cast<size_t>(
      std::clamp(value,
                 kMinLiveConversionMinKeyLength,
                 kMaxLiveConversionMinKeyLength));
}

bool ShouldExposePreLiveConversionReading(const ImeContext& context) {
  const config::Config& config = context.GetConfig();
  if (!config.use_live_conversion() ||
      context.state() != ImeContext::COMPOSITION) {
    return false;
  }

  if (context.composer().GetInputFieldType() == commands::Context::PASSWORD) {
    return false;
  }

  const transliteration::TransliterationType input_mode =
      context.composer().GetInputMode();
  if (input_mode == transliteration::HALF_ASCII ||
      input_mode == transliteration::FULL_ASCII) {
    return false;
  }

  const size_t length = context.composer().GetLength();
  if (length != context.composer().GetCursor()) {
    return false;
  }

  const std::string key = context.composer().GetQueryForConversion();
  const size_t configured_min_key_length =
      GetLiveConversionMinKeyLength(config);

  // This state exists only while the configured minimum length is the reason
  // live conversion is being skipped.  If the same composition would still be
  // skipped with the minimum supported value (1), do not expose the reading.
  if (!ShouldSkipLiveConversionForCompositionKey(
          key, configured_min_key_length)) {
    return false;
  }
  return !ShouldSkipLiveConversionForCompositionKey(
      key, kMinLiveConversionMinKeyLength);
}

uint32_t GetZenzLiveCorrectionMinKeyLength(const config::Config& config) {
  if (!config.has_zenz_live_correction_min_key_length()) {
    return kDefaultZenzLiveCorrectionMinKeyLength;
  }
  return std::max<uint32_t>(2, config.zenz_live_correction_min_key_length());
}

uint32_t GetZenzLiveCorrectionLeftContextLength(
    const config::Config& config) {
  return config.zenz_live_correction_left_context_length();
}

// Incognito prevents reading as well as writing persistent Zenz observations.
// Keep this independent from the three user-facing learning switches.
bool IsZenzPersistentPersonalizationContextAllowed(const ImeContext& context) {
  return !context.GetConfig().incognito_mode() &&
         !context.GetRequest().is_incognito_mode();
}

// Private input is read-only, whereas incognito cannot even read what the user
// turned down earlier. Password fields are never recorded.
bool CanPersistZenzLearningFromInput(const ImeContext& context) {
  return IsZenzPersistentPersonalizationContextAllowed(context) &&
         !context.client_context().is_private_input() &&
         context.composer().GetInputFieldType() != commands::Context::PASSWORD;
}

bool StartsWithString(absl::string_view text, absl::string_view prefix) {
  return text.size() >= prefix.size() &&
         text.substr(0, prefix.size()) == prefix;
}

// The longest reading and text Zenz checks, by characters (a token is about
// one character).  The scorer answers for at most 255 tokens of sentence
// (kMaxZenzTokenInfoTokens with the end), and fits the prompt and the
// sentence in its 512-token window, counting real tokens: first the text
// before the reading (the context) gives way from its start, then the
// conditions (at most 64 characters each) are left out, whole: settings,
// style, profile, topic.  The reading and the sentence never give way: only
// when they alone are over the window is the check skipped (192 + 248
// characters and the markers fit in it).
constexpr size_t kMaxZenzVerifyKeyChars = 192;
constexpr size_t kMaxZenzVerifyValueChars = 248;

struct ZenzTextPrivacyDecision {
  bool allow = false;
  const char* reason = "unspecified";
};

bool IsJapaneseScriptSignal(char32_t c) {
  // Hiragana
  if (0x3040 <= c && c <= 0x309F) {
    return true;
  }

  // Katakana
  if (0x30A0 <= c && c <= 0x30FF) {
    return true;
  }

  // Halfwidth Katakana
  if (0xFF66 <= c && c <= 0xFF9F) {
    return true;
  }

  // CJK Unified Ideographs
  if (0x4E00 <= c && c <= 0x9FFF) {
    return true;
  }

  // CJK Unified Ideographs Extension A
  if (0x3400 <= c && c <= 0x4DBF) {
    return true;
  }

  // CJK Compatibility Ideographs
  if (0xF900 <= c && c <= 0xFAFF) {
    return true;
  }

  // CJK extensions outside BMP.
  if ((0x20000 <= c && c <= 0x2A6DF) ||
      (0x2A700 <= c && c <= 0x2B73F) ||
      (0x2B740 <= c && c <= 0x2B81F) ||
      (0x2B820 <= c && c <= 0x2CEAF) ||
      (0x30000 <= c && c <= 0x3134F)) {
    return true;
  }

  return false;
}

bool ContainsJapaneseScriptSignal(
    absl::string_view text) {
  for (ConstChar32Iterator iter(text);
       !iter.Done();
       iter.Next()) {
    if (IsJapaneseScriptSignal(
            iter.Get())) {
      return true;
    }
  }

  return false;
}
ZenzTextPrivacyDecision EvaluateZenzLiveKeyPrivacy(
    absl::string_view key,
    const size_t max_chars = kMaxZenzVerifyKeyChars) {
  if (key.empty()) {
    return {false, "empty_key"};
  }

  if (!Util::IsValidUtf8(key)) {
    return {false, "invalid_utf8"};
  }

  for (const unsigned char c : key) {
    if (c < 0x20 ||
        c == 0x7f) {
      return {false, "control_char"};
    }
  }

  if (Util::CharsLen(key) > max_chars) {
    return {false, "key_too_long"};
  }

  // Preserve the existing live-key requirement exactly.
  if (!ContainsJapaneseScriptSignal(
          key)) {
    return {false, "no_japanese_signal"};
  }

  const ZenzTextPrivacyAnalysis privacy =
      ZenzTextPrivacyAnalyzer().Analyze(
          key,
          ZenzTextPrivacyPolicy::kLiveText);

  if (privacy.sensitive()) {
    return {
        false,
        privacy.reason(),
    };
  }

  return {true, "allow"};
}
ZenzTextPrivacyDecision EvaluateZenzLiveValuePrivacy(absl::string_view value,
                                                     const size_t max_chars) {
  if (value.empty()) {
    return {false, "empty_value"};
  }

  if (!Util::IsValidUtf8(value)) {
    return {false, "invalid_utf8"};
  }

  for (const unsigned char c : value) {
    if (c < 0x20 ||
        c == 0x7f) {
      return {false, "control_char"};
    }
  }

  if (Util::CharsLen(value) > max_chars) {
    return {false, "value_too_long"};
  }

  // Value intentionally does not require a Japanese-script signal.
  // Example: key=ぎっとはぶ, value=GitHub remains valid.
  const ZenzTextPrivacyAnalysis privacy =
      ZenzTextPrivacyAnalyzer().Analyze(
          value,
          ZenzTextPrivacyPolicy::kLiveText);

  if (privacy.sensitive()) {
    return {
        false,
        privacy.reason(),
    };
  }

  return {true, "allow"};
}
void AddPreeditSegment(absl::string_view key,
                       absl::string_view value,
                       commands::Preedit::Segment::Annotation annotation,
                       commands::Preedit* preedit) {
  commands::Preedit::Segment* segment = preedit->add_segment();
  segment->set_annotation(annotation);
  segment->set_key(std::string(key));
  segment->set_value(std::string(value));
  segment->set_value_length(Util::CharsLen(value));
}

void AddPreeditSegmentWithPendingRomanTail(
    absl::string_view key, absl::string_view value,
    size_t pending_roman_length, commands::Preedit* preedit) {
  const size_t value_length = Util::CharsLen(value);
  if (pending_roman_length == 0 || pending_roman_length > value_length) {
    AddPreeditSegment(key, value, commands::Preedit::Segment::UNDERLINE,
                      preedit);
    return;
  }

  const size_t stable_length = value_length - pending_roman_length;
  if (stable_length == 0) {
    AddPreeditSegment(key, value, commands::Preedit::Segment::UNDERLINE,
                      preedit);
    preedit->mutable_segment(preedit->segment_size() - 1)
        ->set_is_pending_roman(true);
    return;
  }

  const absl::string_view stable_value =
      Util::Utf8SubString(value, 0, stable_length);
  const absl::string_view pending_value =
      Util::Utf8SubString(value, stable_length, pending_roman_length);

  // This split is presentation-only, so it must never synthesize segment keys
  // from values. If the supplied key cannot preserve a non-empty stable prefix
  // plus the pending suffix exactly, keep the original segment unsplit.
  const size_t key_length = Util::CharsLen(key);
  if (key_length <= pending_roman_length) {
    AddPreeditSegment(key, value, commands::Preedit::Segment::UNDERLINE,
                      preedit);
    return;
  }

  const size_t stable_key_length = key_length - pending_roman_length;
  const absl::string_view stable_key =
      Util::Utf8SubString(key, 0, stable_key_length);
  const absl::string_view pending_key =
      Util::Utf8SubString(key, stable_key_length, pending_roman_length);

  AddPreeditSegment(stable_key, stable_value,
                    commands::Preedit::Segment::UNDERLINE, preedit);
  AddPreeditSegment(pending_key, pending_value,
                    commands::Preedit::Segment::UNDERLINE, preedit);
  preedit->mutable_segment(preedit->segment_size() - 1)
      ->set_is_pending_roman(true);
}

// |live|: the preedit is live conversion's. There a segment of its own made
// of the unresolved roman alone ("b" after "こうかいは") is marked even
// without the dimmed presentation, so that the reading over it can tell that
// it is not a word yet. Nothing is split for that: the text and the segments
// stay as the converter made them.
void MarkPendingRomanTailOnPreedit(const composer::Composer& composer,
                                   commands::Preedit* preedit,
                                   bool live = false) {
  if (preedit == nullptr || preedit->segment_size() == 0) {
    return;
  }

  size_t pending_length = composer.GetPendingRomanDisplayLength();
  bool split = true;
  if (pending_length == 0) {
    if (!live || composer.HasTrailingDisplayedAmbiguousRomanResult()) {
      return;
    }
    pending_length = composer.GetPendingRomanInputLength();
    split = false;
  }
  if (pending_length == 0) {
    return;
  }

  const std::string display = composer.GetStringForPreedit();
  const size_t display_length = Util::CharsLen(display);
  if (pending_length > display_length) {
    return;
  }

  const absl::string_view expected_display_suffix =
      Util::Utf8SubString(display, display_length - pending_length,
                          pending_length);

  const std::string query = composer.GetQueryForConversion();
  const size_t query_length = Util::CharsLen(query);
  if (pending_length > query_length) {
    return;
  }

  const absl::string_view expected_key_suffix =
      Util::Utf8SubString(query, query_length - pending_length,
                          pending_length);

  commands::Preedit::Segment* last =
      preedit->mutable_segment(preedit->segment_size() - 1);
  const size_t value_length = Util::CharsLen(last->value());
  const size_t key_length = Util::CharsLen(last->key());

  if (pending_length > value_length) {
    return;
  }

  const absl::string_view actual_value_suffix =
      Util::Utf8SubString(last->value(), value_length - pending_length,
                          pending_length);

  // A conversion candidate may preserve the unresolved roman either in the
  // visible preedit style (for example, full-width "ｔ") or in the conversion
  // query style (for example, ASCII "t").  Do not mark an unrelated converted
  // tail.
  if (actual_value_suffix != expected_display_suffix &&
      actual_value_suffix != expected_key_suffix) {
    return;
  }

  if (value_length == pending_length) {
    last->set_is_pending_roman(true);
    last->clear_corrected_reading();
    last->clear_reading_correction_type();
    return;
  }

  if (!split) {
    return;
  }

  // Splitting a conversion output segment is presentation-only.  Preserve the
  // concatenated key/value, cursor, highlighted position, annotation, and every
  // other segment field.  If the source key cannot be split at the same trailing
  // character count, leave the converter-owned presentation untouched.
  if (pending_length > key_length) {
    return;
  }

  const size_t stable_value_length = value_length - pending_length;
  const size_t stable_key_length = key_length - pending_length;

  const std::string stable_value(
      Util::Utf8SubString(last->value(), 0, stable_value_length));
  const std::string pending_value(actual_value_suffix);
  const std::string stable_key(
      Util::Utf8SubString(last->key(), 0, stable_key_length));
  const std::string pending_key(
      Util::Utf8SubString(last->key(), stable_key_length, pending_length));

  commands::Preedit::Segment pending_segment = *last;
  // The transient roman suffix is literal, never part of a reading fix.
  pending_segment.clear_corrected_reading();
  pending_segment.clear_reading_correction_type();
  if (last->has_corrected_reading()) {
    auto* reading = last->mutable_corrected_reading();
    if (reading->ends_with(pending_key)) {
      reading->resize(reading->size() - pending_key.size());
    } else {
      last->clear_corrected_reading();
      last->clear_reading_correction_type();
    }
  }

  last->set_key(stable_key);
  last->set_value(stable_value);
  last->set_value_length(stable_value_length);
  last->set_is_pending_roman(false);

  pending_segment.set_key(pending_key);
  pending_segment.set_value(pending_value);
  pending_segment.set_value_length(pending_length);
  pending_segment.set_is_pending_roman(true);
  *preedit->add_segment() = std::move(pending_segment);
}
void RestorePreeditSegmentKeysForSymbolStyle(
    absl::string_view symbol_style_source,
    commands::Preedit* preedit) {
  if (symbol_style_source.empty() || preedit == nullptr ||
      preedit->segment_size() == 0) {
    return;
  }

  // Restore only display keys.  The converter-owned internal key, candidate
  // value, and Zenz key remain unchanged.  Multi-segment preedit is handled
  // by restoring the concatenated display key and then distributing it back by
  // the original segment key character lengths.  This is safe for wave-dash
  // restoration because ASCII '~', FULLWIDTH TILDE '～', and WAVE DASH '〜' are
  // all single Unicode scalar values.
  std::string full_key;
  std::string full_value;
  std::vector<size_t> segment_key_char_lengths;
  segment_key_char_lengths.reserve(preedit->segment_size());

  for (int i = 0; i < preedit->segment_size(); ++i) {
    const commands::Preedit::Segment& segment = preedit->segment(i);
    const absl::string_view segment_key =
        segment.has_key() && !segment.key().empty()
            ? absl::string_view(segment.key())
            : absl::string_view(segment.value());

    full_key.append(segment_key.data(), segment_key.size());
    full_value.append(segment.value());
    segment_key_char_lengths.push_back(Util::CharsLen(segment_key));
  }

  const std::string restored_key =
      ZenzOutputValidator::RestoreUserVisibleSymbolStyle(
          symbol_style_source, full_value, full_key);

  if (restored_key == full_key ||
      Util::CharsLen(restored_key) != Util::CharsLen(full_key)) {
    return;
  }

  size_t offset = 0;
  for (int i = 0; i < preedit->segment_size(); ++i) {
    const size_t segment_chars = segment_key_char_lengths[i];
    preedit->mutable_segment(i)->set_key(
        std::string(Util::Utf8SubString(restored_key,
                                        offset,
                                        segment_chars)));
    offset += segment_chars;
  }
}

bool IsPlainBackspaceKey(const commands::KeyEvent& key) {
  return key.has_special_key() &&
         key.special_key() == commands::KeyEvent::BACKSPACE &&
         key.modifier_keys_size() == 0;
}

bool ShouldCommitLiveConversionBeforeShiftAsciiInput(
    const config::Config& config,
    const composer::Composer& composer,
    const commands::KeyEvent& key_event) {
  if (config.shift_key_mode_switch() !=
      config::Config::ASCII_INPUT_MODE) {
    return false;
  }

  if (key_event.input_style() != commands::KeyEvent::FOLLOW_MODE) {
    return false;
  }

  if (key_event.has_special_key()) {
    return false;
  }

  if (composer.GetInputFieldType() == commands::Context::PASSWORD) {
    return false;
  }

  const transliteration::TransliterationType input_mode =
      composer.GetInputMode();
  if (input_mode == transliteration::HALF_ASCII ||
      input_mode == transliteration::FULL_ASCII) {
    return false;
  }

  const size_t length = composer.GetLength();
  if (length == 0 || length != composer.GetCursor()) {
    return false;
  }

  std::string input;
  if (!key_event.key_string().empty()) {
    if (key_event.key_string().size() != 1) {
      return false;
    }
    input = key_event.key_string();
  } else if (key_event.has_key_code()) {
    if (key_event.key_code() > 0x7f) {
      return false;
    }
    input.push_back(static_cast<char>(key_event.key_code()));
  } else {
    return false;
  }

  const uint32_t modifiers = KeyEventUtil::GetModifiers(key_event);
  if (KeyEventUtil::HasCtrl(modifiers) ||
      KeyEventUtil::HasAlt(modifiers)) {
    return false;
  }

  const bool caps_locked = KeyEventUtil::HasCaps(modifiers);
  const char key = input[0];

  return (!caps_locked && ('A' <= key && key <= 'Z')) ||
         (caps_locked && ('a' <= key && key <= 'z'));
}

void ExtractPreeditKeyAndValue(const commands::Preedit& preedit,
                               std::string* key,
                               std::string* value) {
  key->clear();
  value->clear();

  for (int i = 0; i < preedit.segment_size(); ++i) {
    const commands::Preedit::Segment& segment = preedit.segment(i);
    value->append(segment.value());
    if (segment.has_key() && !segment.key().empty()) {
      key->append(segment.key());
    } else {
      key->append(segment.value());
    }
  }
}

// Set input mode if the current input mode is not the given mode.
void SwitchInputMode(const transliteration::TransliterationType mode,
                     composer::Composer* composer) {
  if (composer->GetInputMode() != mode) {
    composer->SetInputMode(mode);
  }
  composer->SetNewInput();
}

// Set input mode to the |composer| if the input mode of |composer| is not
// the given |mode|.
void ApplyCompositionMode(const commands::CompositionMode mode,
                          composer::Composer* composer) {
  switch (mode) {
    case commands::HIRAGANA:
      SwitchInputMode(transliteration::HIRAGANA, composer);
      break;
    case commands::FULL_KATAKANA:
      SwitchInputMode(transliteration::FULL_KATAKANA, composer);
      break;
    case commands::HALF_KATAKANA:
      SwitchInputMode(transliteration::HALF_KATAKANA, composer);
      break;
    case commands::FULL_ASCII:
      SwitchInputMode(transliteration::FULL_ASCII, composer);
      break;
    case commands::HALF_ASCII:
      SwitchInputMode(transliteration::HALF_ASCII, composer);
      break;
    default:
      LOG(DFATAL) << "ime on with invalid mode";
  }
}

// Return true if the specified key event consists of any modifier key only.
bool IsPureModifierKeyEvent(const commands::KeyEvent& key) {
  if (key.has_key_code()) {
    return false;
  }
  if (key.has_special_key()) {
    return false;
  }
  if (key.modifier_keys_size() == 0) {
    return false;
  }
  return true;
}

bool IsPureSpaceKey(const commands::KeyEvent& key) {
  if (key.has_key_code()) {
    return false;
  }
  if (key.modifier_keys_size() > 0) {
    return false;
  }
  if (!key.has_special_key()) {
    return false;
  }
  if (key.special_key() != commands::KeyEvent::SPACE) {
    return false;
  }
  return true;
}

// Set session state to the given state and also update related status.
void SetSessionState(const ImeContext::State state, ImeContext* context) {
  const ImeContext::State prev_state = context->state();
  context->set_state(state);
  switch (state) {
    case ImeContext::DIRECT:
    case ImeContext::PRECOMPOSITION:
      context->mutable_composer()->Reset();
      break;
    case ImeContext::CONVERSION:
      context->mutable_composer()->ResetInputMode();
      break;
    case ImeContext::COMPOSITION:
      if (prev_state == ImeContext::PRECOMPOSITION) {
        // Notify the start of composition to the converter so that internal
        // state can be refreshed by the client context (especially by
        // preceding text).
        context->mutable_converter()->OnStartComposition(
            context->client_context());
      }
      break;
    default:
      // Do nothing.
      break;
  }
}

void SetStateToPredompositionAndCancel(ImeContext* context) {
  SetSessionState(ImeContext::PRECOMPOSITION, context);
  // mutable_converter's internal state should be updated by calling Cancel().
  // Internal state contains:
  // - candidate list
  // - result text to commit
  if (!context->mutable_converter()->CheckState(
          EngineConverterInterface::COMPOSITION)) {
    context->mutable_converter()->Cancel();
  }
}

commands::CompositionMode ToCompositionMode(
    mozc::transliteration::TransliterationType type) {
  commands::CompositionMode mode = commands::HIRAGANA;
  switch (type) {
    case transliteration::HIRAGANA:
      mode = commands::HIRAGANA;
      break;
    case transliteration::FULL_KATAKANA:
      mode = commands::FULL_KATAKANA;
      break;
    case transliteration::HALF_KATAKANA:
      mode = commands::HALF_KATAKANA;
      break;
    case transliteration::FULL_ASCII:
      mode = commands::FULL_ASCII;
      break;
    case transliteration::HALF_ASCII:
      mode = commands::HALF_ASCII;
      break;
    default:
      LOG(ERROR) << "Unknown input mode: " << type;
      // use HIRAGANA as a default.
  }
  return mode;
}

ImeContext::State GetEffectiveStateForTestSendKey(const commands::KeyEvent& key,
                                                  ImeContext::State state) {
  if (!key.has_activated()) {
    return state;
  }
  if (state == ImeContext::DIRECT && key.activated()) {
    // Indirect IME On found.
    return ImeContext::PRECOMPOSITION;
  }
  if (state != ImeContext::DIRECT && !key.activated()) {
    // Indirect IME Off found.
    return ImeContext::DIRECT;
  }
  return state;
}

std::string AbbreviateCandidateActionKeyToken(absl::string_view token) {
  if (token == "Control" || token == "control" || token == "Ctrl" ||
      token == "ctrl") {
    return "Ctrl";
  }
  if (token == "Delete" || token == "delete") {
    return "Del";
  }
  if (token == "Backspace" || token == "backspace") {
    return "Bksp";
  }
  if (token == "Escape" || token == "escape") {
    return "Esc";
  }
  if (token == "Insert" || token == "insert") {
    return "Ins";
  }
  if (token == "PageUp" || token == "pageup") {
    return "PgUp";
  }
  if (token == "PageDown" || token == "pagedown") {
    return "PgDn";
  }
  return std::string(token);
}

std::string FormatCandidateActionKeyLabel(absl::string_view key_name) {
  std::string result;
  size_t begin = 0;
  while (begin < key_name.size()) {
    while (begin < key_name.size() && key_name[begin] == ' ') {
      ++begin;
    }
    if (begin == key_name.size()) {
      break;
    }

    size_t end = key_name.find(' ', begin);
    if (end == absl::string_view::npos) {
      end = key_name.size();
    }

    if (!result.empty()) {
      result.push_back('+');
    }
    result.append(
        AbbreviateCandidateActionKeyToken(key_name.substr(begin, end - begin)));
    begin = end + 1;
  }
  return result;
}

void MergeCommandResult(const commands::Result& step_result,
                        commands::Result* accumulated_result) {
  if (!accumulated_result->has_key() && !accumulated_result->has_value()) {
    *accumulated_result = step_result;
    return;
  }

  if (step_result.has_key()) {
    accumulated_result->set_key(
        absl::StrCat(accumulated_result->key(), step_result.key()));
  }
  if (step_result.has_value()) {
    accumulated_result->set_value(
        absl::StrCat(accumulated_result->value(), step_result.value()));
  }
}

void AccumulateCommandOutput(const commands::Output& step_output,
                             bool* consumed,
                             bool* has_accumulated_result,
                             commands::Result* accumulated_result,
                             commands::Output* final_output) {
  *consumed = *consumed || step_output.consumed();
  *final_output = step_output;

  if (step_output.has_result()) {
    MergeCommandResult(step_output.result(), accumulated_result);
    *has_accumulated_result = true;
  }

  final_output->set_consumed(*consumed);
  if (*has_accumulated_result) {
    *final_output->mutable_result() = *accumulated_result;
  }
}

// True when the reading of a reverse conversion is romaji: letters typed in
// the alphabet mode have no reading in the dictionary and come back as they
// are. Such a reading is typed into the composer key by key, so that the
// romaji table makes the kana as typing it in the kana mode would ("n" and a
// lone vowel included). A kana reading keeps the preedit path.
bool IsRomajiReadingForReverseConversion(const ImeContext& context,
                                         absl::string_view reading) {
  if (context.GetConfig().preedit_method() != config::Config::ROMAN ||
      context.GetRequest().special_romanji_table() !=
          commands::Request::DEFAULT_TABLE) {
    return false;
  }
  bool has_letter = false;
  for (const char c : reading) {
    if (absl::ascii_isalpha(static_cast<unsigned char>(c))) {
      has_letter = true;
    } else if (c != '-') {
      return false;
    }
  }
  return has_letter;
}

// The segments of `selected` that make up `committed` (all of them, or the
// first ones of a partial commit), and their reading's size; none where they
// do not.
std::vector<engine::ZenzSegment> ZenzCommittedSegments(
    const std::vector<engine::ZenzSegment>& selected,
    const std::string& committed, size_t* key_size) {
  std::vector<engine::ZenzSegment> segments;
  *key_size = 0;
  std::string value;
  for (const engine::ZenzSegment& segment : selected) {
    if (value.size() >= committed.size()) {
      break;
    }
    value += segment.value;
    *key_size += segment.key.size();
    segments.push_back(segment);
  }
  if (value != committed) {
    segments.clear();
    *key_size = 0;
  }
  return segments;
}

}  // namespace

Session::Session(const EngineInterface& engine)
    : context_(CreateContext(engine)) {}

std::unique_ptr<ImeContext> Session::CreateContext(
    const EngineInterface& engine) const {
  auto context = std::make_unique<ImeContext>(engine.CreateEngineConverter());
  context->set_create_time(Clock::GetAbslTime());

  context->set_state(ImeContext::PRECOMPOSITION);

  // TODO(team): Remove #if based behavior change for cascading window.
  // Tests for session layer (session_handler_scenario_test, etc) can be
  // unstable.
#if (defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE) || defined(__linux__) || \
    defined(__wasm__)
  context->mutable_converter()->set_use_cascading_window(false);
#endif  // TARGET_OS_IPHONE || __linux__ || __wasm__

  return context;
}

void Session::PushUndoContext() {
  UndoEntry entry;
  entry.context = std::make_unique<ImeContext>(*context_);

  undo_contexts_.push_back(std::move(entry));
  zenz_undo_entry_pushed_ = true;

  // If the stack size exceeds the limitation, purge the oldest entries.
  while (undo_contexts_.size() > kMultipleUndoMaxSize) {
    undo_contexts_.pop_front();
  }
  DCHECK_LE(undo_contexts_.size(), kMultipleUndoMaxSize);
}

void Session::PushDirectCommitUndoContext() {
  PushUndoContext();
  DCHECK(!undo_contexts_.empty());
  undo_contexts_.back().revert_converter_on_undo = false;
}

void Session::PopUndoContext() {
  if (!HasUndoContext()) {
    return;
  }

  UndoEntry entry = std::move(undo_contexts_.back());
  undo_contexts_.pop_back();
  zenz_undo_entry_pushed_ = false;
  context_ = std::move(entry.context);

  // Invalidate every callback issued before Undo.
  ClearLiveConversionState();
}

bool Session::ShouldRevertConverterOnUndo() const {
  return HasUndoContext() &&
         undo_contexts_.back().revert_converter_on_undo;
}

void Session::ClearUndoContext() {
  undo_contexts_.clear();
  zenz_undo_entry_pushed_ = false;
}

bool Session::HasUndoContext() const { return !undo_contexts_.empty(); }

bool Session::IsCancelKeyForCompositionOrConversion(
    const commands::KeyEvent& key) const {
  const keymap::KeyMapManager* keymap = &context_->GetKeyMapManager();

  keymap::CompositionState::Commands composition_command;
  if (keymap->GetCommandComposition(key, &composition_command) &&
      composition_command == keymap::CompositionState::CANCEL) {
    return true;
  }

  keymap::ConversionState::Commands conversion_command;
  if (keymap->GetCommandConversion(key, &conversion_command) &&
      conversion_command == keymap::ConversionState::CANCEL) {
    return true;
  }

  return false;
}

void Session::MaybeSetUndoStatus(commands::Command* command) const {
  if (HasUndoContext()) {
    command->mutable_output()->mutable_status()->set_undo_available(true);
  }
}

void Session::EnsureIMEIsOn() {
  if (context_->state() == ImeContext::DIRECT) {
    SetSessionState(ImeContext::PRECOMPOSITION, context_.get());
  }
}

bool Session::SendCommand(commands::Command* command) {
  // The Kana key pressed twice acts as a key: the path of Ctrl+J and Ctrl+K.
  if (command->input().has_command() &&
      command->input().command().type() ==
          commands::SessionCommand::TOGGLE_HIRAGANA_KATAKANA) {
    return SendKeyInternal(command, /*toggle_hiragana_katakana=*/true);
  }
  settled_zenz_check_output_.reset();
  zenz_dropped_shown_ = std::exchange(zenz_dropped_shown_next_, std::nullopt);
  // A command that uses or changes the conversion (a candidate clicked, and
  // the like): the text shown is chosen, or another one.
  if (!command->input().has_command() ||
      !ZenzCheckKeptByCommand(command->input().command().type())) {
    shown_not_chosen_ = false;
    character_kind_chosen_ = false;
  }
  NoteZenzInputField(command->input());
  // A command may come with no context: the Mac commits on a click elsewhere,
  // on a switch of apps or on a click on a candidate without one.  Text
  // typed in a password field is still that field's: it is not learned.
  if (!command->input().has_context() && zenz_password_input_) {
    command->mutable_input()->mutable_context()->set_input_field_type(
        commands::Context::PASSWORD);
  }
  // SUBMIT is the commit the Mac makes when the text loses the focus (a click
  // elsewhere, a switch of apps): the user did not choose this text, so it is
  // not learned, as in a private field.
  if (command->input().has_command() &&
      command->input().command().type() == commands::SessionCommand::SUBMIT) {
    command->mutable_input()->mutable_context()->set_is_private_input(true);
  }
  UpdateTime();
  UpdatePreferences(command);
  if (!command->input().has_command()) {
    return false;
  }
  TransformInput(command->mutable_input());

  const commands::SessionCommand& session_command = command->input().command();
  // The check's own timer shows the fix; any other command comes from the
  // user, who may not have seen a fix that arrives while it waits.
  zenz_key_fix_unseen_ = false;
  switch (session_command.type()) {
    case commands::SessionCommand::NONE:
    case commands::SessionCommand::GET_STATUS:
    case commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION:
    case commands::SessionCommand::RESUME_COMMAND_SEQUENCE:
      break;
    default:
      zenz_key_fix_unseen_ = IsZenzFixUnseen();
      break;
  }
  // SEND_COMMAND bypasses SendKey's generation invalidation. Candidate
  // selection/highlighting, cursor movement, and other client-side actions
  // must cancel a pending macro too, even when the reading stays unchanged.
  // Only query commands, timer callbacks, and the expected TSF reconversion
  // acknowledgement are allowed to preserve the suspended continuation.
  switch (session_command.type()) {
    case commands::SessionCommand::NONE:
    case commands::SessionCommand::GET_STATUS:
    case commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION:
    case commands::SessionCommand::RESUME_COMMAND_SEQUENCE:
      break;
    case commands::SessionCommand::CONVERT_REVERSE:
      if (command_sequence_waits_for_reconversion_) break;
      [[fallthrough]];
    default:
      ++command_sequence_generation_;
      pending_command_sequence_.clear();
      pending_command_sequence_key_.clear();
      command_sequence_waits_for_reconversion_ = false;
      break;
  }
  // The display held for deletion stays for a command that leaves the live
  // text as it is; another lets it go (see ReleaseLiveDisplayHeldForDeletion).
  if (IsLiveDisplayHeldForDeletion()) {
    switch (session_command.type()) {
      case commands::SessionCommand::NONE:
      case commands::SessionCommand::GET_STATUS:
      case commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION:
      case commands::SessionCommand::RESUME_COMMAND_SEQUENCE:
        break;
      // The list's commands: one that finds its candidate leaves the live
      // conversion itself; one that finds none leaves what is shown.
      case commands::SessionCommand::SELECT_CANDIDATE:
      case commands::SessionCommand::HIGHLIGHT_CANDIDATE:
      case commands::SessionCommand::SUBMIT_CANDIDATE:
      case commands::SessionCommand::DELETE_CANDIDATE_FROM_HISTORY:
      case commands::SessionCommand::REQUEST_NWP:
        break;
      case commands::SessionCommand::CONVERT_PREV_PAGE:
      case commands::SessionCommand::CONVERT_NEXT_PAGE:
        ReleaseLiveDisplayHeldForDeletion(/*check=*/true);
        break;
      default:
        if (!ZenzCheckKeptByCommand(session_command.type())) {
          ReleaseLiveDisplayHeldForDeletion(/*check=*/false);
        }
        break;
    }
  }
  // While Zenz checks, a command that acts on the conversion waits for the
  // check (see SettleZenzCheck).  Space's check is dropped by the others: the
  // kana shown is what they use.
  if (pending_zenz_live_.pending &&
      (live_conversion_active_ || pending_zenz_live_.space)) {
    if (ZenzCheckWaitsForCommand(session_command.type())) {
      SettleZenzCheck();
    } else if (pending_zenz_live_.space &&
               !ZenzCheckKeptByCommand(session_command.type())) {
      CancelPendingZenzLiveCorrection();
    }
  }
  // A command that leaves the live text as it is, while Zenz still checks
  // it, gives what is shown, not the converter's text that is not checked.
  // Not the queries, the check's timer and the list's own commands.
  bool output_shown_while_checking = false;
  switch (session_command.type()) {
    case commands::SessionCommand::NONE:
    case commands::SessionCommand::GET_STATUS:
    case commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION:
    case commands::SessionCommand::RESUME_COMMAND_SEQUENCE:
    case commands::SessionCommand::SELECT_CANDIDATE:
    case commands::SessionCommand::HIGHLIGHT_CANDIDATE:
    case commands::SessionCommand::SUBMIT_CANDIDATE:
    case commands::SessionCommand::DELETE_CANDIDATE_FROM_HISTORY:
    case commands::SessionCommand::REQUEST_NWP:
      break;
    default:
      output_shown_while_checking =
          !ZenzCheckWaitsForCommand(session_command.type());
      break;
  }
  HandlePendingDirectCommitLearningForSessionCommand(session_command.type());

  bool result = false;
  if (session_command.type() ==
      commands::SessionCommand::SWITCH_COMPOSITION_MODE) {
    if (!session_command.has_composition_mode()) {
      return false;
    }
    switch (session_command.composition_mode()) {
      case commands::DIRECT:
        // TODO(komatsu): Implement here.
        break;
      case commands::HIRAGANA:
        result = CompositionModeHiragana(command);
        break;
      case commands::FULL_KATAKANA:
        result = CompositionModeFullKatakana(command);
        break;
      case commands::HALF_ASCII:
        result = CompositionModeHalfASCII(command);
        break;
      case commands::FULL_ASCII:
        result = CompositionModeFullASCII(command);
        break;
      case commands::HALF_KATAKANA:
        result = CompositionModeHalfKatakana(command);
        break;
      default:
        LOG(ERROR) << "Unknown mode: " << session_command.composition_mode();
        break;
    }
    if (output_shown_while_checking) {
      OutputShownWhileZenzChecks(command);
    }
    OutputSettledZenzCheckIfNone(command);
    MaybeSetUndoStatus(command);
    return result;
  }

  DCHECK_EQ(false, result);
  switch (command->input().command().type()) {
    case commands::SessionCommand::NONE:
      result = DoNothing(command);
      break;
    case commands::SessionCommand::REVERT:
      result = Revert(command);
      break;
    case commands::SessionCommand::SUBMIT:
      result = Commit(command);
      break;
    case commands::SessionCommand::SELECT_CANDIDATE:
      result = SelectCandidate(command);
      break;
    case commands::SessionCommand::SUBMIT_CANDIDATE:
      result = CommitCandidate(command);
      break;
    case commands::SessionCommand::HIGHLIGHT_CANDIDATE:
      result = HighlightCandidate(command);
      break;
    case commands::SessionCommand::PIN_CANDIDATE:
      result = UpdatePinnedCandidate(command, true);
      break;
    case commands::SessionCommand::UNPIN_CANDIDATE:
      result = UpdatePinnedCandidate(command, false);
      break;
    case commands::SessionCommand::GET_STATUS:
      result = GetStatus(command);
      break;
    case commands::SessionCommand::CONVERT_REVERSE:
      result = ConvertReverse(command);
      break;
    case commands::SessionCommand::UNDO:
      result = Undo(command);
      break;
    case commands::SessionCommand::RESET_CONTEXT:
      result = ResetContext(command);
      break;
    case commands::SessionCommand::MOVE_CURSOR:
      result = MoveCursorTo(command);
      break;
    case commands::SessionCommand::SWITCH_INPUT_FIELD_TYPE:
      result = SwitchInputFieldType(command);
      break;
    case commands::SessionCommand::UNDO_OR_REWIND:
      result = UndoOrRewind(command);
      break;
    case commands::SessionCommand::COMMIT_RAW_TEXT:
      result = CommitRawText(command);
      break;
    case commands::SessionCommand::CONVERT_PREV_PAGE:
      PromoteLiveConversionForConversionCommand();
      result = ConvertPrevPage(command);
      break;
    case commands::SessionCommand::CONVERT_NEXT_PAGE:
      PromoteLiveConversionForConversionCommand();
      result = ConvertNextPage(command);
      break;
    case commands::SessionCommand::TURN_ON_IME:
      result = MakeSureIMEOn(command);
      break;
    case commands::SessionCommand::TURN_OFF_IME:
      result = MakeSureIMEOff(command);
      break;
    case commands::SessionCommand::DELETE_CANDIDATE_FROM_HISTORY:
      result = DeleteCandidateFromHistory(command);
      break;
    case commands::SessionCommand::STOP_KEY_TOGGLING:
      result = StopKeyToggling(command);
      break;
    case commands::SessionCommand::UPDATE_COMPOSITION:
      result = UpdateComposition(command);
      break;

    case commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION:
      result = ApplyZenzLiveCorrection(command);
      break;
    case commands::SessionCommand::RESUME_COMMAND_SEQUENCE:
      result = ResumeCommandSequence(command);
      break;

    case commands::SessionCommand::RECONVERT_SELECTION_OR_INSERT_SPACE:
      // This command is a client-side callback command.  It should normally be
      // handled by the TSF client from Output::Callback.  If it reaches the
      // server through SendCommand unexpectedly, consume it without changing the
      // current composition.
      result = DoNothing(command);
      break;

    case commands::SessionCommand::REQUEST_NWP: {
      ConversionPreferences conversion_preferences =
          context_->converter().conversion_preferences();
      conversion_preferences.request_suggestion =
          command->input().request_suggestion();
      // Resets converter's state (e.g. previous segments).
      // NWP will be generated from surrounding text given by the client.
      context_->mutable_converter()->Reset();
      result = context_->mutable_converter()->Suggest(
          context_->composer(), command->input().context(),
          conversion_preferences);
      if (result) {
        Output(command);
      }
      break;
    }
    default:
      LOG(WARNING) << "Unknown command" << *command;
      result = DoNothing(command);
      break;
  }
  UpdateZenzRejections(*command);
  if (context_->state() == ImeContext::PRECOMPOSITION) {
    zenz_reverted_changes_.clear();
  }
  ForgetTypedBeforeChosenPredictionIfLeft();
  if (context_->state() != ImeContext::COMPOSITION) {
    character_kind_chosen_ = false;
  }
  if (context_->state() != ImeContext::CONVERSION) {
    zenz_space_fix_.reset();
    live_conversion_active_ = false;
    shown_not_chosen_ = false;
    // Space with live conversion off waits for Zenz in the composition.
    if (!(pending_zenz_live_.space &&
          context_->state() == ImeContext::COMPOSITION)) {
      ClearZenzLiveCorrectionState();
    }
  }

  switch (session_command.type()) {
    // The list's commands: one that found no candidate in a list on screen
    // leaves the live conversion as it is, and what is shown stays (not
    // the converter's text, Mozc's, under Zenz's fix).
    case commands::SessionCommand::SELECT_CANDIDATE:
    case commands::SessionCommand::HIGHLIGHT_CANDIDATE:
    case commands::SessionCommand::SUBMIT_CANDIDATE:
      output_shown_while_checking = live_conversion_active_;
      break;
    default:
      break;
  }
  if (output_shown_while_checking) {
    OutputShownWhileZenzChecks(command);
  }
  OutputSettledZenzCheckIfNone(command);
  MaybeSetUndoStatus(command);
  KeepZenzDroppedShownUntilRedrawn(*command);
  return result;
}

bool Session::TestSendKey(commands::Command* command) {
  UpdateTime();
  UpdatePreferences(command);
  commands::KeyEvent numpad_key;
  TransformInput(command->mutable_input(), &numpad_key);
  const auto& binding_key =
      numpad_key.has_special_key() ? numpad_key : command->input().key();

  if (context_->state() == ImeContext::NONE) {
    // This must be an error.
    LOG(ERROR) << "Invalid state: NONE";
    return false;
  }

  const commands::KeyEvent& key = command->input().key();

  // TEST_SEND_KEY is a *probe* (notably on Windows TSF).  In particular,
  // EchoBack(), EchoBackAndClearUndoContext(), Revert(), and DoNothing() can
  // reset the converter or modify reversible learning.  Never call them here.
  // Only the matching SEND_KEY is allowed to perform those operations.
  const auto pass_through = [&]() {
    command->mutable_output()->set_consumed(false);
    OutputKey(command);
    return true;
  };
  const auto consume = [&]() {
    command->mutable_output()->set_consumed(true);
    OutputMode(command);
    // Preserve the existing TEST_SEND_KEY presentation contract (preedit and
    // candidate window) without consuming converter output.  PopOutput() is
    // intentionally avoided here: it clears converter result/command state.
    // FillOutput() is const and only populates the response protobuf.
    if (context_->state() == ImeContext::COMPOSITION ||
        context_->state() == ImeContext::CONVERSION) {
      context_->converter().FillOutput(context_->composer(),
                                       command->mutable_output());
      MaybeUpdateCandidateActionFooter(command->mutable_output());
    }
    return true;
  };

  // To support indirect IME on/off by using KeyEvent::activated, use effective
  // state instead of directly using context_->state().
  const ImeContext::State state =
      GetEffectiveStateForTestSendKey(key, context_->state());

  const keymap::KeyMapManager* keymap = &context_->GetKeyMapManager();

  // Direct input
  if (state == ImeContext::DIRECT) {
    keymap::DirectInputState::Commands key_command;
    if (!keymap->GetCommandDirect(binding_key, &key_command) ||
        key_command == keymap::DirectInputState::NONE) {
      return pass_through();
    }
    return consume();
  }

  // Precomposition
  if (state == ImeContext::PRECOMPOSITION) {
    keymap::PrecompositionState::Commands key_command;
    const bool is_suggestion =
        context_->converter().CheckState(EngineConverterInterface::SUGGESTION);
    const bool result =
        is_suggestion ? keymap->GetCommandZeroQuerySuggestion(binding_key, &key_command)
                      : keymap->GetCommandPrecomposition(binding_key, &key_command);
    if (!result) {
      // Whether the unbound key represents a cross-state Cancel fallback is
      // irrelevant to this probe: every such action passes through.  The
      // matching SendKey() alone decides whether to cancel pending learning.
      return pass_through();
    }
    if (key_command == keymap::PrecompositionState::NONE) {
      return pass_through();
    }
    // If the input_style is DIRECT_INPUT, KeyEvent is not consumed
    // and done echo back.  It works only when key_string is equal to
    // key_code.  We should fix this limitation when the as_is flag is
    // used for rather than numpad characters.
    if (key_command == keymap::PrecompositionState::INSERT_CHARACTER &&
        key.input_style() == commands::KeyEvent::DIRECT_INPUT) {
      return pass_through();
    }

    // TODO(komatsu): This is a hack to work around the problem with
    // the inconsistency between TestSendKey and SendKey.
    switch (key_command) {
      case keymap::PrecompositionState::INSERT_SPACE:
        if (!IsFullWidthInsertSpace(command->input()) && IsPureSpaceKey(key)) {
          return pass_through();
        }
        return consume();
      case keymap::PrecompositionState::RECONVERT_SELECTION_OR_INSERT_SPACE:
        // TestSendKey reserves Space so the TSF client can inspect selection.
        // SendKey then prepares an explicit Space fallback that the client
        // applies only when reconversion is unavailable.
        return consume();
      case keymap::PrecompositionState::INSERT_ALTERNATE_SPACE:
        if (IsFullWidthInsertSpace(command->input()) && IsPureSpaceKey(key)) {
          return pass_through();
        }
        return consume();
      case keymap::PrecompositionState::INSERT_HALF_SPACE:
        if (IsPureSpaceKey(key)) {
          return pass_through();
        }
        return consume();
      case keymap::PrecompositionState::INSERT_FULL_SPACE:
        return consume();
      default:
        // Do nothing.
        break;
    }

    if (key_command == keymap::PrecompositionState::REVERT) {
      return pass_through();
    }
    // CancelLastLearning, like other bound commands, is merely reserved here.
    // Its learning rollback is performed only by SendKey().
    if (key_command == keymap::PrecompositionState::CANCEL_LAST_LEARNING) {
      return consume();
    }

    // If undo context is empty, echoes back the key event so that it can be
    // handled by the application. b/5553298
    if (key_command == keymap::PrecompositionState::UNDO && !HasUndoContext()) {
      return pass_through();
    }

    return consume();
  }

  // Do nothing.
  return consume();
}

bool Session::SendKey(commands::Command* command) {
  return SendKeyInternal(command, /*toggle_hiragana_katakana=*/false);
}

bool Session::SendKeyInternal(commands::Command* command,
                              const bool toggle_hiragana_katakana) {
  ZenzDebugOutput("[key]");
  settled_zenz_check_output_.reset();
  zenz_dropped_shown_ = std::exchange(zenz_dropped_shown_next_, std::nullopt);
  NoteZenzInputField(command->input());
  zenz_key_fix_unseen_ = IsZenzFixUnseen();
  // A new physical key always invalidates a suspended macro, including a
  // reconversion continuation that has not reached the TSF callback yet.
  ++command_sequence_generation_;
  pending_command_sequence_.clear();
  pending_command_sequence_key_.clear();
  command_sequence_waits_for_reconversion_ = false;
  bool space_check_settled = false;
  if (pending_zenz_live_.space) {
    // A key while Space waits for Zenz acts on Space's conversion: it waits
    // for the check (see SettleZenzCheck).
    SettleZenzCheck();
    space_check_settled = true;
  }
  UpdateTime();
  UpdatePreferences(command);
  commands::KeyEvent numpad_key;
  TransformInput(command->mutable_input(), &numpad_key);
  const auto& binding_key =
      numpad_key.has_special_key() ? numpad_key : command->input().key();
  // To support indirect IME on/off by using KeyEvent::activated, use effective
  // state instead of directly using context_->state().
  HandleIndirectImeOnOff(command);

  // Live conversion off: the key waited for Space's check, whose conversion
  // was not shown yet.  Nobody saw it, let alone chose it.
  if (space_check_settled && context_->state() == ImeContext::CONVERSION &&
      !live_conversion_active_) {
    shown_not_chosen_ = true;
  }

  bool result = false;
  if (toggle_hiragana_katakana &&
             context_->state() != ImeContext::COMPOSITION &&
             context_->state() != ImeContext::CONVERSION) {
    // Nothing is composed: there is nothing to turn.
    result = DoNothing(command);
  } else {
    switch (context_->state()) {
      case ImeContext::DIRECT:
        result = SendKeyDirectInputState(binding_key, command);
        break;

      case ImeContext::PRECOMPOSITION:
        result = SendKeyPrecompositionState(binding_key, command);
        break;

      case ImeContext::COMPOSITION:
        result = SendKeyCompositionState(binding_key, command,
                                         toggle_hiragana_katakana);
        break;

      case ImeContext::CONVERSION:
        result = SendKeyConversionState(binding_key, command,
                                        toggle_hiragana_katakana);
        break;

      case ImeContext::NONE:
        result = false;
        break;
    }
  }

  UpdateZenzRejections(*command);
  if (context_->state() == ImeContext::PRECOMPOSITION) {
    zenz_reverted_changes_.clear();
  }
  ForgetTypedBeforeChosenPredictionIfLeft();
  if (context_->state() != ImeContext::COMPOSITION) {
    character_kind_chosen_ = false;
  }
  if (context_->state() != ImeContext::CONVERSION) {
    zenz_space_fix_.reset();
    live_conversion_active_ = false;
    shown_not_chosen_ = false;
    // Space with live conversion off waits for Zenz in the composition.
    if (!(pending_zenz_live_.space &&
          context_->state() == ImeContext::COMPOSITION)) {
      ClearZenzLiveCorrectionState();
    }
  }

  OutputSettledZenzCheckIfNone(command);
  MaybeSetUndoStatus(command);
  KeepZenzDroppedShownUntilRedrawn(*command);
  return result;
}

bool Session::UpdateCompositionInternal(commands::Command* command) {
  command->mutable_output()->set_consumed(true);

  context_->mutable_composer()->Reset();
  // Use the top entry for now.
  context_->mutable_composer()->SetCompositionsForHandwriting(
      command->input().command().composition_events());
  ClearUndoContext();
  SetSessionState(ImeContext::COMPOSITION, context_.get());

  if (Suggest(command->input())) {
    Output(command);
    return true;
  }

  OutputComposition(command);
  return true;
}

bool Session::UpdateComposition(commands::Command* command) {
  bool result = false;
  switch (context_->state()) {
    case ImeContext::DIRECT:
      result = EchoBackAndClearUndoContext(command);
      break;

    case ImeContext::PRECOMPOSITION:
      [[fallthrough]];
    case ImeContext::COMPOSITION:
      result = UpdateCompositionInternal(command);
      break;

    case ImeContext::CONVERSION:
      result = false;
      break;

    case ImeContext::NONE:
      result = false;
      break;
  }
  return result;
}

bool Session::ExecuteCommandSequence(
    const keymap::CommandSequence& command_sequence,
    commands::Command* command) {
  return ExecuteCommandSequenceWithInitialOutput(command_sequence, nullptr,
                                                 command);
}

bool Session::ExecuteCommandSequenceWithInitialOutput(
    const keymap::CommandSequence& command_sequence,
    const commands::Output* initial_output,
    commands::Command* command) {
  bool executed = false;
  bool consumed = false;
  bool has_accumulated_result = false;
  commands::Result accumulated_result;
  commands::Output final_output;

  if (initial_output != nullptr) {
    AccumulateCommandOutput(*initial_output,
                            &consumed,
                            &has_accumulated_result,
                            &accumulated_result,
                            &final_output);
    executed = true;
  }

  for (size_t i = 0; i < command_sequence.size(); ++i) {
    const std::string& command_name = command_sequence[i];
    if (command_name.empty()) continue;

    const std::optional<uint32_t> delay = ParseKeymapDelay(command_name);
    if (delay.has_value()) {
      if (*delay == 0 || i + 1 == command_sequence.size()) continue;
      // An earlier command may already have installed an asynchronous
      // callback (live conversion, Zenz, undo, etc.). Never overwrite it with
      // RESUME_COMMAND_SEQUENCE: preserving that callback is more important
      // than running unsupported chained steps. Malformed imported keymaps
      // can reach here even if the normal keymap validator rejects them.
      if (final_output.has_callback()) {
        LOG(WARNING) << "Skipping keymap Delay after asynchronous callback";
        final_output.set_consumed(consumed);
        if (has_accumulated_result) {
          *final_output.mutable_result() = accumulated_result;
        }
        *command->mutable_output() = final_output;
        return true;
      }
      pending_command_sequence_.assign(command_sequence.begin() + i + 1,
                                       command_sequence.end());
      command_sequence_waits_for_reconversion_ = false;
      pending_command_sequence_key_ = context_->composer().GetQueryForConversion();
      commands::Output::Callback* callback =
          final_output.mutable_callback();
      callback->mutable_session_command()->set_type(
          commands::SessionCommand::RESUME_COMMAND_SEQUENCE);
      callback->mutable_session_command()->set_command_sequence_generation(
          ++command_sequence_generation_);
      callback->set_delay_millisec(*delay);
      // Delaying the remainder must not change the original key's
      // pass-through semantics (e.g. a half-width Space).
      final_output.set_consumed(consumed);
      if (has_accumulated_result) {
        *final_output.mutable_result() = accumulated_result;
      }
      *command->mutable_output() = final_output;
      return true;
    }

    command->mutable_output()->Clear();

    if (!ExecuteCommandName(command_name, command)) {
      if (!executed) {
        return DoNothing(command);
      }

      final_output.set_consumed(consumed);
      if (has_accumulated_result) {
        *final_output.mutable_result() = accumulated_result;
      }
      *command->mutable_output() = final_output;
      return true;
    }

    executed = true;

    const commands::Output step_output = command->output();
    AccumulateCommandOutput(step_output,
                            &consumed,
                            &has_accumulated_result,
                            &accumulated_result,
                            &final_output);

    // Reconvert and selected-text reconversion both need the TSF client to
    // create and apply a new preedit. Running subsequent commands before that
    // acknowledgement would resolve them in PRECOMPOSITION (or DIRECT) rather
    // than CONVERSION. Neither callback's fallback resumes the sequence.
    if (i + 1 < command_sequence.size() && step_output.has_callback() &&
        step_output.callback().has_session_command()) {
      const commands::SessionCommand::CommandType callback_type =
          step_output.callback().session_command().type();
      const bool is_regular_reconversion = false;
      if (is_regular_reconversion ||
          (command_name == "ReconvertSelectionOrInsertSpace" &&
           callback_type ==
               commands::SessionCommand::RECONVERT_SELECTION_OR_INSERT_SPACE)) {
        pending_command_sequence_.assign(command_sequence.begin() + i + 1,
                                         command_sequence.end());
        command_sequence_waits_for_reconversion_ = true;
        pending_command_sequence_key_.clear();
        ++command_sequence_generation_;
        final_output.set_consumed(consumed);
        *command->mutable_output() = final_output;
        return true;
      }
    }
  }

  if (!executed) {
    return DoNothing(command);
  }

  final_output.set_consumed(consumed);
  if (has_accumulated_result) {
    *final_output.mutable_result() = accumulated_result;
  }
  *command->mutable_output() = final_output;
  return true;
}

bool Session::ResumeCommandSequence(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  const commands::SessionCommand& resume = command->input().command();
  if (!resume.has_command_sequence_generation() ||
      resume.command_sequence_generation() != command_sequence_generation_ ||
      pending_command_sequence_.empty()) {
    return OutputShownLiveConversion(command);
  }
  if (!command_sequence_waits_for_reconversion_ &&
      context_->composer().GetQueryForConversion() !=
          pending_command_sequence_key_) {
    pending_command_sequence_.clear();
    pending_command_sequence_key_.clear();
    return OutputShownLiveConversion(command);
  }
  if (command_sequence_waits_for_reconversion_) {
    // Never resume client reconversion until TSF has made a real preedit.
    if (context_->state() != ImeContext::CONVERSION) {
      pending_command_sequence_.clear();
      command_sequence_waits_for_reconversion_ = false;
      return OutputShownLiveConversion(command);
    }
  }
  keymap::CommandSequence remaining = std::move(pending_command_sequence_);
  pending_command_sequence_.clear();
  command_sequence_waits_for_reconversion_ = false;
  pending_command_sequence_key_.clear();
  ++command_sequence_generation_;
  // A continuation may only install a new callback, not emit fresh preedit.
  // The baseline output must be carried forward, or the Windows TSF client
  // will interpret an empty output as EndComposition.
  OutputFromState(command);
  const commands::Output initial = command->output();
  return ExecuteCommandSequenceWithInitialOutput(remaining, &initial, command);
}

bool Session::ExecuteCommandName(const std::string& command_name,
                                 commands::Command* command) {
  const keymap::KeyMapManager* keymap = &context_->GetKeyMapManager();

  switch (context_->state()) {
    case ImeContext::DIRECT: {
      keymap::DirectInputState::Commands key_command;
      if (!keymap->ResolveDirectCommandName(command_name, &key_command)) {
        return false;
      }
      return ExecuteDirectInputCommand(key_command, command);
    }

    case ImeContext::PRECOMPOSITION: {
      keymap::PrecompositionState::Commands key_command;
      if (!keymap->ResolvePrecompositionCommandName(command_name,
                                                    &key_command)) {
        return false;
      }
      return ExecutePrecompositionCommand(key_command, command);
    }

    case ImeContext::COMPOSITION: {
      keymap::CompositionState::Commands key_command;
      if (!keymap->ResolveCompositionCommandName(command_name, &key_command)) {
        return false;
      }
      return ExecuteCompositionCommand(key_command, command);
    }

    case ImeContext::CONVERSION: {
      keymap::ConversionState::Commands key_command;
      if (!keymap->ResolveConversionCommandName(command_name, &key_command)) {
        return false;
      }
      return ExecuteConversionCommand(key_command, command);
    }

    case ImeContext::NONE:
      return false;
  }

  return false;
}

bool Session::ExecuteDirectInputCommand(
    keymap::DirectInputState::Commands key_command,
    commands::Command* command) {
  switch (key_command) {
    case keymap::DirectInputState::IME_ON:
      return IMEOn(command);
    case keymap::DirectInputState::COMPOSITION_MODE_HIRAGANA:
      return CompositionModeHiragana(command);
    case keymap::DirectInputState::COMPOSITION_MODE_FULL_KATAKANA:
      return CompositionModeFullKatakana(command);
    case keymap::DirectInputState::COMPOSITION_MODE_HALF_KATAKANA:
      return CompositionModeHalfKatakana(command);
    case keymap::DirectInputState::COMPOSITION_MODE_FULL_ALPHANUMERIC:
      return CompositionModeFullASCII(command);
    case keymap::DirectInputState::COMPOSITION_MODE_HALF_ALPHANUMERIC:
      return CompositionModeHalfASCII(command);
    case keymap::DirectInputState::NONE:
      return EchoBackAndClearUndoContext(command);
    case keymap::DirectInputState::RECONVERT:
      return RequestConvertReverse(command);
  }

  return false;
}

bool Session::ExecutePrecompositionCommand(
    keymap::PrecompositionState::Commands key_command,
    commands::Command* command) {
  switch (key_command) {
    case keymap::PrecompositionState::INSERT_CHARACTER:
      return InsertCharacter(command);
    case keymap::PrecompositionState::INSERT_SPACE:
      return InsertSpace(command);
    case keymap::PrecompositionState::INSERT_ALTERNATE_SPACE:
      return InsertSpaceToggled(command);
    case keymap::PrecompositionState::INSERT_HALF_SPACE:
      return InsertSpaceHalfWidth(command);
    case keymap::PrecompositionState::INSERT_FULL_SPACE:
      return InsertSpaceFullWidth(command);
    case keymap::PrecompositionState::TOGGLE_ALPHANUMERIC_MODE:
      return ToggleAlphanumericMode(command);
    case keymap::PrecompositionState::REVERT:
      return Revert(command);
    case keymap::PrecompositionState::CANCEL_LAST_LEARNING:
      return CancelLastLearning(command);
    case keymap::PrecompositionState::UNDO:
      return RequestUndo(command);
    case keymap::PrecompositionState::IME_OFF:
      return IMEOff(command);
    case keymap::PrecompositionState::IME_ON:
      return IMEOnWhenAlreadyOn(command);

    case keymap::PrecompositionState::COMPOSITION_MODE_HIRAGANA:
      return CompositionModeHiragana(command);
    case keymap::PrecompositionState::COMPOSITION_MODE_FULL_KATAKANA:
      return CompositionModeFullKatakana(command);
    case keymap::PrecompositionState::COMPOSITION_MODE_HALF_KATAKANA:
      return CompositionModeHalfKatakana(command);
    case keymap::PrecompositionState::COMPOSITION_MODE_FULL_ALPHANUMERIC:
      return CompositionModeFullASCII(command);
    case keymap::PrecompositionState::COMPOSITION_MODE_HALF_ALPHANUMERIC:
      return CompositionModeHalfASCII(command);
    case keymap::PrecompositionState::COMPOSITION_MODE_SWITCH_KANA_TYPE:
      return CompositionModeSwitchKanaType(command);

    case keymap::PrecompositionState::LAUNCH_CONFIG_DIALOG:
      return LaunchConfigDialog(command);
    case keymap::PrecompositionState::LAUNCH_DICTIONARY_TOOL:
      return LaunchDictionaryTool(command);
    case keymap::PrecompositionState::LAUNCH_WORD_REGISTER_DIALOG:
      return LaunchWordRegisterDialog(command);

    case keymap::PrecompositionState::CANCEL:
      return EditCancel(command);
    case keymap::PrecompositionState::CANCEL_AND_IME_OFF:
      return EditCancelAndIMEOff(command);
    case keymap::PrecompositionState::COMMIT_FIRST_SUGGESTION:
      return CommitFirstSuggestion(command);
    case keymap::PrecompositionState::PREDICT_AND_CONVERT:
      return PredictAndConvert(command);

    case keymap::PrecompositionState::NONE:
      // The caller already resolved an explicit precomposition binding.
      // Do not reinterpret its physical key as a different state's Cancel.
      return EchoBackAndClearUndoContext(command);
    case keymap::PrecompositionState::RECONVERT:
      return RequestConvertReverse(command);
    case keymap::PrecompositionState::RECONVERT_SELECTION_OR_INSERT_SPACE:
      return RequestReconvertSelectionOrInsertSpace(command);

    case keymap::PrecompositionState::IME_ACTION:
      return ImeAction(command);
  }

  return false;
}

bool Session::ExecuteCompositionCommand(
    keymap::CompositionState::Commands key_command,
    commands::Command* command) {
  switch (key_command) {
    case keymap::CompositionState::INSERT_CHARACTER:
      return InsertCharacter(command);

    case keymap::CompositionState::COMMIT:
      return Commit(command);

    case keymap::CompositionState::COMMIT_FIRST_SUGGESTION:
      return CommitFirstSuggestion(command);

    case keymap::CompositionState::CONVERT:
      return Convert(command);

    case keymap::CompositionState::CONVERT_WITHOUT_HISTORY:
      return ConvertWithoutHistory(command);

    case keymap::CompositionState::PREDICT_AND_CONVERT:
      return PredictAndConvert(command);

    case keymap::CompositionState::DEL:
      return Delete(command);

    case keymap::CompositionState::BACKSPACE:
      return Backspace(command);

    case keymap::CompositionState::INSERT_SPACE:
      return InsertSpace(command);

    case keymap::CompositionState::INSERT_ALTERNATE_SPACE:
      return InsertSpaceToggled(command);

    case keymap::CompositionState::INSERT_HALF_SPACE:
      return InsertSpaceHalfWidth(command);

    case keymap::CompositionState::INSERT_FULL_SPACE:
      return InsertSpaceFullWidth(command);

    case keymap::CompositionState::MOVE_CURSOR_LEFT:
      return MoveCursorLeft(command);

    case keymap::CompositionState::MOVE_CURSOR_RIGHT:
      return MoveCursorRight(command);

    case keymap::CompositionState::MOVE_CURSOR_TO_BEGINNING:
      return MoveCursorToBeginning(command);

    case keymap::CompositionState::MOVE_MOVE_CURSOR_TO_END:
      return MoveCursorToEnd(command);

    case keymap::CompositionState::CANCEL:
      return EditCancel(command);

    case keymap::CompositionState::CANCEL_AND_IME_OFF:
      return EditCancelAndIMEOff(command);

    case keymap::CompositionState::UNDO:
      return RequestUndo(command);

    case keymap::CompositionState::IME_OFF:
      return IMEOff(command);

    case keymap::CompositionState::IME_ON:
      return IMEOnWhenAlreadyOn(command);

    case keymap::CompositionState::CONVERT_TO_HIRAGANA:
      return ConvertToHiragana(command);

    case keymap::CompositionState::CONVERT_TO_FULL_KATAKANA:
      return ConvertToFullKatakana(command);

    case keymap::CompositionState::CONVERT_TO_HALF_KATAKANA:
      return ConvertToHalfKatakana(command);

    case keymap::CompositionState::CONVERT_TO_HALF_WIDTH:
      return ConvertToHalfWidth(command);

    case keymap::CompositionState::CONVERT_TO_FULL_ALPHANUMERIC:
      return ConvertToFullASCII(command);

    case keymap::CompositionState::CONVERT_TO_HALF_ALPHANUMERIC:
      return ConvertToHalfASCII(command);

    case keymap::CompositionState::SWITCH_KANA_TYPE:
      return SwitchKanaType(command);

    case keymap::CompositionState::DISPLAY_AS_HIRAGANA:
      return DisplayAsHiragana(command);

    case keymap::CompositionState::DISPLAY_AS_FULL_KATAKANA:
      return DisplayAsFullKatakana(command);

    case keymap::CompositionState::DISPLAY_AS_HALF_KATAKANA:
      return DisplayAsHalfKatakana(command);

    case keymap::CompositionState::TRANSLATE_HALF_WIDTH:
      return TranslateHalfWidth(command);

    case keymap::CompositionState::TRANSLATE_FULL_ASCII:
      return TranslateFullASCII(command);

    case keymap::CompositionState::TRANSLATE_HALF_ASCII:
      return TranslateHalfASCII(command);

    case keymap::CompositionState::TOGGLE_ALPHANUMERIC_MODE:
      return ToggleAlphanumericMode(command);

    case keymap::CompositionState::COMPOSITION_MODE_HIRAGANA:
      return CompositionModeHiragana(command);

    case keymap::CompositionState::COMPOSITION_MODE_FULL_KATAKANA:
      return CompositionModeFullKatakana(command);

    case keymap::CompositionState::COMPOSITION_MODE_HALF_KATAKANA:
      return CompositionModeHalfKatakana(command);

    case keymap::CompositionState::COMPOSITION_MODE_FULL_ALPHANUMERIC:
      return CompositionModeFullASCII(command);

    case keymap::CompositionState::COMPOSITION_MODE_HALF_ALPHANUMERIC:
      return CompositionModeHalfASCII(command);

    case keymap::CompositionState::NONE:
      return DoNothing(command);
  }

  return false;
}

bool Session::ExecuteConversionCommand(
    keymap::ConversionState::Commands key_command,
    commands::Command* command) {
  switch (key_command) {
    case keymap::ConversionState::REVERT_ZENZ_TO_MOZC:
      return RevertShownZenzFix(command);
    case keymap::ConversionState::BACKSPACE:
      // Backspace() edits the composer, not the visible kanji surface. An
      // ordinary (non-live) conversion must first return to composition.
      if (!live_conversion_active_ &&
          context_->state() == ImeContext::CONVERSION) {
        if (!ConvertCancel(command)) {
          return false;
        }
        // Report only the edited composition. Otherwise the preedit of the
        // cancelled conversion and the edited one are both appended to this
        // key's output, as separate steps of a command sequence are not.
        command->mutable_output()->Clear();
      }
      return Backspace(command);
    case keymap::ConversionState::INSERT_CHARACTER:
      return InsertCharacter(command);

    case keymap::ConversionState::INSERT_SPACE:
      return InsertSpace(command);

    case keymap::ConversionState::INSERT_ALTERNATE_SPACE:
      return InsertSpaceToggled(command);

    case keymap::ConversionState::INSERT_HALF_SPACE:
      return InsertSpaceHalfWidth(command);

    case keymap::ConversionState::INSERT_FULL_SPACE:
      return InsertSpaceFullWidth(command);

    case keymap::ConversionState::COMMIT:
      return Commit(command);

    case keymap::ConversionState::COMMIT_FIRST_SUGGESTION:
      return CommitFirstSuggestion(command);

    case keymap::ConversionState::COMMIT_SEGMENT:
      return CommitSegment(command);

    case keymap::ConversionState::CONVERT_NEXT:
      return ConvertNext(command);

    case keymap::ConversionState::CONVERT_PREV:
      return ConvertPrev(command);

    case keymap::ConversionState::CONVERT_NEXT_PAGE:
      return ConvertNextPage(command);

    case keymap::ConversionState::CONVERT_PREV_PAGE:
      return ConvertPrevPage(command);

    case keymap::ConversionState::PREDICT_AND_CONVERT:
      return PredictAndConvert(command);

    case keymap::ConversionState::SEGMENT_FOCUS_LEFT:
      return SegmentFocusLeft(command);

    case keymap::ConversionState::SEGMENT_FOCUS_RIGHT:
      return SegmentFocusRight(command);

    case keymap::ConversionState::SEGMENT_FOCUS_FIRST:
      return SegmentFocusLeftEdge(command);

    case keymap::ConversionState::SEGMENT_FOCUS_LAST:
      return SegmentFocusLast(command);

    case keymap::ConversionState::SEGMENT_WIDTH_EXPAND:
      return SegmentWidthExpand(command);

    case keymap::ConversionState::SEGMENT_WIDTH_SHRINK:
      return SegmentWidthShrink(command);

    case keymap::ConversionState::CANCEL:
      return ConvertCancel(command);

    case keymap::ConversionState::CANCEL_AND_IME_OFF:
      return EditCancelAndIMEOff(command);

    case keymap::ConversionState::UNDO:
      return RequestUndo(command);

    case keymap::ConversionState::IME_OFF:
      return IMEOff(command);

    case keymap::ConversionState::IME_ON:
      return IMEOnWhenAlreadyOn(command);

    case keymap::ConversionState::CONVERT_TO_HIRAGANA:
      return ConvertToHiragana(command);

    case keymap::ConversionState::CONVERT_TO_FULL_KATAKANA:
      return ConvertToFullKatakana(command);

    case keymap::ConversionState::CONVERT_TO_HALF_KATAKANA:
      return ConvertToHalfKatakana(command);

    case keymap::ConversionState::CONVERT_TO_HALF_WIDTH:
      return ConvertToHalfWidth(command);

    case keymap::ConversionState::CONVERT_TO_FULL_ALPHANUMERIC:
      return ConvertToFullASCII(command);

    case keymap::ConversionState::CONVERT_TO_HALF_ALPHANUMERIC:
      return ConvertToHalfASCII(command);

    case keymap::ConversionState::SWITCH_KANA_TYPE:
      return SwitchKanaType(command);

    case keymap::ConversionState::DISPLAY_AS_HIRAGANA:
      return DisplayAsHiragana(command);

    case keymap::ConversionState::DISPLAY_AS_FULL_KATAKANA:
      return DisplayAsFullKatakana(command);

    case keymap::ConversionState::DISPLAY_AS_HALF_KATAKANA:
      return DisplayAsHalfKatakana(command);

    case keymap::ConversionState::TRANSLATE_HALF_WIDTH:
      return TranslateHalfWidth(command);

    case keymap::ConversionState::TRANSLATE_FULL_ASCII:
      return TranslateFullASCII(command);

    case keymap::ConversionState::TRANSLATE_HALF_ASCII:
      return TranslateHalfASCII(command);

    case keymap::ConversionState::TOGGLE_ALPHANUMERIC_MODE:
      return ToggleAlphanumericMode(command);

    case keymap::ConversionState::COMPOSITION_MODE_HIRAGANA:
      return CompositionModeHiragana(command);

    case keymap::ConversionState::COMPOSITION_MODE_FULL_KATAKANA:
      return CompositionModeFullKatakana(command);

    case keymap::ConversionState::COMPOSITION_MODE_HALF_KATAKANA:
      return CompositionModeHalfKatakana(command);

    case keymap::ConversionState::COMPOSITION_MODE_FULL_ALPHANUMERIC:
      return CompositionModeFullASCII(command);

    case keymap::ConversionState::COMPOSITION_MODE_HALF_ALPHANUMERIC:
      return CompositionModeHalfASCII(command);

    case keymap::ConversionState::REPORT_BUG:
      return ReportBug(command);

    case keymap::ConversionState::DELETE_SELECTED_CANDIDATE:
      return DeleteSelectedCandidate(command);

    case keymap::ConversionState::NONE:
      return DoNothing(command);
  }

  return false;
}

bool Session::SendKeyDirectInputState(const commands::KeyEvent& binding_key,
                                      commands::Command* command) {
  keymap::CommandSequence command_sequence;
  const keymap::KeyMapManager* keymap = &context_->GetKeyMapManager();
  if (!keymap->GetCommandSequenceDirect(binding_key, &command_sequence)) {
    return EchoBackAndClearUndoContext(command);
  }

  return ExecuteCommandSequence(command_sequence, command);
}

bool Session::SendKeyPrecompositionState(const commands::KeyEvent& binding_key,
                                         commands::Command* command) {
  keymap::CommandSequence command_sequence;
  const keymap::KeyMapManager* keymap = &context_->GetKeyMapManager();
  const bool result =
      context_->converter().CheckState(EngineConverterInterface::SUGGESTION)
          ? keymap->GetCommandSequenceZeroQuerySuggestion(
                binding_key, &command_sequence)
          : keymap->GetCommandSequencePrecomposition(binding_key,
                                                     &command_sequence);

  if (!result) {
    if (HasUndoContext() &&
        IsCancelKeyForCompositionOrConversion(binding_key)) {
      return Revert(command);
    }

    if (pending_direct_commit_learning_.pending &&
        IsCancelKeyForCompositionOrConversion(binding_key)) {
      // A direct-commit punctuation/symbol may have already sent text to the
      // application without creating Mozc's undo context. A cancel-like key
      // such as Ctrl+Z should still cancel the pending learning, while the
      // key itself is echoed back so that the application can undo the
      // visible text.
      DiscardPendingDirectCommitLearning(
          "precomposition_cancel_key_after_direct_commit_learning");
      return EchoBackAndClearUndoContext(command);
    }
    return EchoBackAndClearUndoContext(command);
  }

  // Update the client context (if any) for later use. Note that the client
  // context is updated only here. In other words, we will stop updating the
  // client context once a conversion starts (mainly for performance reasons).
  if (command->has_input() && command->input().has_context()) {
    *context_->mutable_client_context() = command->input().context();

  } else {
    context_->mutable_client_context()->Clear();

  }

  return ExecuteCommandSequence(command_sequence, command);
}

namespace {
bool IsPassiveLiveSuggestionCandidateWindow(
    const commands::CandidateWindow& candidate_window);
bool HaveSamePassiveSuggestionCandidates(
    const commands::CandidateWindow& lhs,
    const commands::CandidateWindow& rhs);

// The keys that change the kind of characters (F6 to F10, Ctrl+J and the
// like).  While typing with live conversion they work on the last segment,
// the word just typed; once a segment is chosen, on that segment.
bool ChangesCharacterKind(keymap::ConversionState::Commands key_command) {
  switch (key_command) {
    case keymap::ConversionState::CONVERT_TO_HIRAGANA:
    case keymap::ConversionState::DISPLAY_AS_HIRAGANA:
    case keymap::ConversionState::CONVERT_TO_FULL_KATAKANA:
    case keymap::ConversionState::DISPLAY_AS_FULL_KATAKANA:
    case keymap::ConversionState::CONVERT_TO_HALF_KATAKANA:
    case keymap::ConversionState::DISPLAY_AS_HALF_KATAKANA:
    case keymap::ConversionState::CONVERT_TO_HALF_WIDTH:
    case keymap::ConversionState::TRANSLATE_HALF_WIDTH:
    case keymap::ConversionState::CONVERT_TO_FULL_ALPHANUMERIC:
    case keymap::ConversionState::TRANSLATE_FULL_ASCII:
    case keymap::ConversionState::CONVERT_TO_HALF_ALPHANUMERIC:
    case keymap::ConversionState::TRANSLATE_HALF_ASCII:
    case keymap::ConversionState::SWITCH_KANA_TYPE:
      return true;
    default:
      return false;
  }
}
}  // namespace

bool Session::SendKeyCompositionState(const commands::KeyEvent& binding_key,
                                      commands::Command* command,
                                      const bool toggle_hiragana_katakana) {
  if (toggle_hiragana_katakana) {
    return ExecuteCommandSequence({HiraganaKatakanaToggleCommand()}, command);
  }
  keymap::CommandSequence command_sequence;
  const keymap::KeyMapManager* keymap = &context_->GetKeyMapManager();
  const bool has_visible_suggestion =
      context_->converter().CheckState(EngineConverterInterface::SUGGESTION);
  const bool result =
      has_visible_suggestion
          ? keymap->GetCommandSequenceSuggestion(binding_key,
                                                 &command_sequence)
          : keymap->GetCommandSequenceComposition(binding_key,
                                                  &command_sequence);

  // The kind of characters was chosen while composing: the keys that go to
  // the next or the previous candidate once converted (↓, ↑, Shift+Space)
  // convert as Space does, and open the list on the text shown.  Keys bound
  // while composing (Tab and the like) keep their own command.
  keymap::CommandSequence composition_sequence;
  if (character_kind_chosen_ &&
      !keymap->GetCommandSequenceComposition(binding_key,
                                             &composition_sequence) &&
      MovesToAnotherCandidate(*keymap, binding_key)) {
    return Convert(command);
  }

  if (!result) {
    return DoNothing(command);
  }

  // An edit of the composition: the text shown is no longer the kind of
  // characters chosen alone (see character_kind_chosen_).
  keymap::CompositionState::Commands key_command;
  if (!command_sequence.empty() &&
      keymap->ResolveCompositionCommandName(command_sequence.front(),
                                            &key_command) &&
      EditsComposition(key_command)) {
    character_kind_chosen_ = false;
  }
  return ExecuteCommandSequence(command_sequence, command);
}

bool Session::BackspaceInConversion(commands::Command* command) {
  // The text chosen by Space on a prediction is what is cut, not what was
  // typed before it (Esc goes back to that).
  typed_before_chosen_prediction_.reset();
  chosen_prediction_reading_.clear();
  if (context_->GetConfig().use_live_conversion()) {
    return BackspaceKeepingShown(command);
  }
  if (!ConvertCancel(command)) {
    return false;
  }
  // Only the edited reading is reported.
  command->mutable_output()->Clear();
  context_->mutable_composer()->MoveCursorToEnd();
  return Backspace(command);
}

bool Session::BackspaceKeepingShown(commands::Command* command) {
  // What is shown, chosen candidates and kinds included, is the live text
  // that Backspace cuts: the words whose reading is left stay, the word cut
  // shows its reading in kana, as Backspace while typing does.
  commands::Output shown;
  context_->converter().FillOutput(context_->composer(), &shown);
  live_conversion_key_ = context_->composer().GetQueryForConversion();
  live_conversion_preedit_ = context_->composer().GetStringForPreedit();
  live_conversion_preedit_output_ = shown.preedit();
  std::string unused_key;
  ExtractPreeditKeyAndValue(shown.preedit(), &unused_key,
                            &live_conversion_value_);
  live_conversion_active_ = true;
  context_->mutable_composer()->MoveCursorToEnd();
  return Backspace(command);
}

bool Session::ToggleKindOfChosenPrediction(commands::Command* command) {
  // In English (ASCII) input, the prediction is left as it is.
  const transliteration::TransliterationType input_mode =
      context_->composer().GetInputMode();
  if (input_mode == transliteration::HALF_ASCII ||
      input_mode == transliteration::FULL_ASCII) {
    return false;
  }
  const std::string key = context_->converter().GetSelectedPredictionKey();
  if (key.empty()) {
    return false;
  }
  // Which way to turn is decided on the prediction shown; the whole of it
  // is turned, not only what was typed: its reading becomes the text, one
  // segment shown in that kana, as after the key on a segment.  Esc goes
  // back to what was typed, as after Space on a chosen prediction.
  const transliteration::TransliterationType kind =
      HiraganaKatakanaToggleCommand() == "DisplayAsFullKatakana"
          ? transliteration::FULL_KATAKANA
          : transliteration::HIRAGANA;
  composer::Composer typed = context_->composer();
  ClearLiveConversionState();
  context_->mutable_converter()->Cancel();
  SetSessionState(ImeContext::COMPOSITION, context_.get());
  context_->mutable_composer()->EditErase();
  context_->mutable_composer()->InsertCharacterPreedit(key);
  command->mutable_output()->set_consumed(true);
  if (!context_->mutable_converter()->ConvertToTransliteration(
          context_->composer(), kind)) {
    LOG(ERROR) << "Transliteration of the prediction failed.";
    *context_->mutable_composer() = std::move(typed);
    OutputComposition(command);
    return true;
  }
  SetSessionState(ImeContext::CONVERSION, context_.get());
  context_->mutable_converter()->SetCandidateListVisible(false);
  typed_before_chosen_prediction_ = std::move(typed);
  chosen_prediction_reading_ = context_->composer().GetQueryForConversion();
  Output(command);
  // Nobody chose it from a list: the next Space opens the list on it.
  shown_not_chosen_ = true;
  return true;
}

bool Session::MovesToAnotherCandidate(const keymap::KeyMapManager& keymap,
                                      const commands::KeyEvent& binding_key) {
  keymap::CommandSequence sequence;
  keymap::ConversionState::Commands key_command;
  if (!keymap.GetCommandSequenceConversion(binding_key, &sequence) ||
      sequence.size() != 1 ||
      !keymap.ResolveConversionCommandName(sequence.front(), &key_command)) {
    return false;
  }
  return IsNextOrPrevCandidate(keymap, binding_key, key_command);
}

bool Session::IsNextOrPrevCandidate(
    const keymap::KeyMapManager& keymap,
    const commands::KeyEvent& binding_key,
    const keymap::ConversionState::Commands key_command) {
  switch (key_command) {
    case keymap::ConversionState::CONVERT_NEXT:
    case keymap::ConversionState::CONVERT_PREV:
      return true;
    // ↓ in some key maps (Kotoeri, the default on the Mac): in a conversion
    // it goes to the next candidate.  A key that predicts while composing
    // (Tab) is a prediction key, not a candidate key.
    case keymap::ConversionState::PREDICT_AND_CONVERT: {
      keymap::CommandSequence composition_sequence;
      return !keymap.GetCommandSequenceComposition(binding_key,
                                                   &composition_sequence);
    }
    default:
      return false;
  }
}

bool Session::EditsComposition(
    const keymap::CompositionState::Commands key_command) {
  switch (key_command) {
    case keymap::CompositionState::INSERT_CHARACTER:
    case keymap::CompositionState::DEL:
    case keymap::CompositionState::BACKSPACE:
    case keymap::CompositionState::INSERT_SPACE:
    case keymap::CompositionState::INSERT_ALTERNATE_SPACE:
    case keymap::CompositionState::INSERT_HALF_SPACE:
    case keymap::CompositionState::INSERT_FULL_SPACE:
    case keymap::CompositionState::UNDO:
    case keymap::CompositionState::MOVE_CURSOR_LEFT:
    case keymap::CompositionState::MOVE_CURSOR_RIGHT:
    case keymap::CompositionState::MOVE_CURSOR_TO_BEGINNING:
    case keymap::CompositionState::MOVE_MOVE_CURSOR_TO_END:
      return true;
    default:
      return false;
  }
}

bool Session::SendKeyConversionState(const commands::KeyEvent& binding_key,
                                     commands::Command* command,
                                     const bool toggle_hiragana_katakana) {
  keymap::CommandSequence command_sequence;
  const keymap::KeyMapManager* keymap = &context_->GetKeyMapManager();
  const bool is_prediction =
      context_->converter().CheckState(EngineConverterInterface::PREDICTION);
  const bool live_keymap_active = live_conversion_active_ &&
      context_->GetConfig().use_live_conversion();
  const bool zenz_visible = HasVisibleZenzLiveCorrection();
  // Set by the last key only: any other key ends it (see below).
  const bool shown_not_chosen = std::exchange(shown_not_chosen_, false);
  bool specialized_override = false;
  bool result = false;
  if (toggle_hiragana_katakana && is_prediction &&
      ToggleKindOfChosenPrediction(command)) {
    return true;
  }
  if (toggle_hiragana_katakana) {
    // Both kana commands take the same path up to the command itself, which
    // is chosen at the end, on the segment that path chooses.
    command_sequence = {"DisplayAsHiragana"};
    result = true;
  } else if (is_prediction) {
    result = keymap->GetCommandSequencePrediction(binding_key, &command_sequence);
  } else if (zenz_visible && live_keymap_active) {
    result = keymap->GetCommandSequenceZenzLiveConversion(
        binding_key, &command_sequence, &specialized_override);
  } else if (zenz_visible || IsZenzSpaceFixShown()) {
    result = keymap->GetCommandSequenceZenzConversion(
        binding_key, &command_sequence, &specialized_override);
  } else if (live_keymap_active) {
    result = keymap->GetCommandSequenceLiveConversion(
        binding_key, &command_sequence, &specialized_override);
  } else {
    result = keymap->GetCommandSequenceConversion(binding_key, &command_sequence);
  }

  // Resolve keys against the visible interaction target, not merely the
  // underlying CONVERSION state.  A specialized LiveConversion/ZenzConversion
  // rule still wins; a passive Suggestion action overrides the ordinary
  // Conversion fallback while that suggestion is visible.
  //
  // Only single-step, suggestion-specific actions cross this state boundary.
  // Other keys (including Space and Backspace), and custom multi-step macros,
  // keep their ordinary conversion semantics.
  if (live_keymap_active && !is_prediction && !specialized_override &&
      !toggle_hiragana_katakana &&
      IsPassiveLiveSuggestionCandidateWindow(
          live_conversion_suggestion_candidate_window_)) {
    keymap::CommandSequence suggestion_sequence;
    if (keymap->GetCommandSequenceExplicitSuggestion(
            binding_key, &suggestion_sequence) &&
        suggestion_sequence.size() == 1 &&
        (suggestion_sequence.front() == "CommitFirstSuggestion" ||
         suggestion_sequence.front() == "PredictAndConvert")) {
      command_sequence = std::move(suggestion_sequence);
      // With live conversion the text shown is the conversion, not the
      // first suggestion: the key that commits the suggestion commits what
      // is shown, as Enter does.
      if (command_sequence.front() == "CommitFirstSuggestion") {
        command_sequence = {"Commit"};
      }
      result = true;
    }
  }

  if (!result || command_sequence.empty()) {
    return DoNothing(command);
  }

  keymap::ConversionState::Commands key_command;
  if (!keymap->ResolveConversionCommandName(command_sequence.front(),
                                            &key_command)) {
    return DoNothing(command);
  }

  const commands::KeyEvent& input_key = command->input().key();

  // Space on a prediction chosen opens the conversion candidates of its
  // reading, as Space does on what was typed.  ↓ and Tab still move among the
  // predictions.
  if (is_prediction && key_command == keymap::ConversionState::CONVERT_NEXT &&
      input_key.has_special_key() &&
      input_key.special_key() == commands::KeyEvent::SPACE &&
      input_key.modifier_keys_size() == 0 &&
      ConvertChosenPredictionReading(command)) {
    return true;
  }

  // The display held for deletion stays while the reading is cut or typed
  // (Backspace, letters).  Another key acts on the live conversion:
  // a commit commits the display, the other keys that wait for a check act
  // on the text Zenz checks now, the rest leave the conversion.
  if (IsLiveDisplayHeldForDeletion()) {
    const bool edits_reading =
        key_command == keymap::ConversionState::BACKSPACE ||
        (key_command == keymap::ConversionState::CANCEL && live_keymap_active &&
         IsPlainBackspaceKey(input_key) && !specialized_override) ||
        (key_command == keymap::ConversionState::INSERT_CHARACTER &&
         !ShouldCommitLiveConversionBeforeShiftAsciiInput(
             context_->GetConfig(), context_->composer(), input_key));
    if (!edits_reading) {
      bool commits = false;
      switch (key_command) {
        case keymap::ConversionState::COMMIT:
        case keymap::ConversionState::COMMIT_SEGMENT:
        case keymap::ConversionState::IME_OFF:
        case keymap::ConversionState::INSERT_SPACE:
        case keymap::ConversionState::INSERT_ALTERNATE_SPACE:
        case keymap::ConversionState::INSERT_HALF_SPACE:
        case keymap::ConversionState::INSERT_FULL_SPACE:
        case keymap::ConversionState::INSERT_CHARACTER:
          commits = true;
          break;
        default:
          break;
      }
      ReleaseLiveDisplayHeldForDeletion(
          /*check=*/!commits && ZenzCheckWaitsForKey(key_command, input_key));
    }
  }

  // While Zenz checks the live text, an operation on the conversion waits
  // for the check first (see SettleZenzCheck).
  if (live_conversion_active_ && pending_zenz_live_.pending &&
      ZenzCheckWaitsForKey(key_command, input_key)) {
    SettleZenzCheck();
  }

  ZenzDebugOutput(absl::StrCat(
      "[zenz] SendKeyConversionState"
      " key_command=", static_cast<int>(key_command),
      " live_conversion_active=", ZenzBool(live_conversion_active_),
      " ", ZenzRedactedTextStats("live_key", live_conversion_key_),
      " ", ZenzRedactedTextStats("live_value", live_conversion_value_),
      " pending_zenz_pending=", ZenzBool(pending_zenz_live_.pending),
      " pending_zenz_gen=", pending_zenz_live_.generation,
      " pending_context_class=", pending_zenz_live_.context_class,
      " ", ZenzRedactedTextStats("pending_key", pending_zenz_live_.key),
      " ", ZenzRedactedTextStats("pending_value",
                                  pending_zenz_live_.mozc_value),
      " ", ZenzRedactedTextStats("zenz_key", zenz_live_key_),
      " ", ZenzRedactedTextStats("zenz_value", zenz_live_value_),
      " state=", static_cast<int>(context_->state()),
      " has_special_key=", ZenzBool(input_key.has_special_key()),
      " special_key=",
      input_key.has_special_key()
          ? static_cast<int>(input_key.special_key())
          : -1,
      " has_key_code=", ZenzBool(input_key.has_key_code()),
      " key_code=", input_key.has_key_code() ? input_key.key_code() : 0,
      " has_key_string=", ZenzBool(input_key.has_key_string()),
      " key_string_bytes=",
      input_key.has_key_string() ? input_key.key_string().size() : 0,
      " modifier_count=", input_key.modifier_keys_size(),
      " has_mode=", ZenzBool(input_key.has_mode()),
      " mode=", input_key.has_mode() ? static_cast<int>(input_key.mode()) : -1,
      " input_style=", static_cast<int>(input_key.input_style())));

  // Explicit user-selected return to the baseline. Handle before the
  // generic live-conversion promotion clears the visible Zenz snapshot.
  // Ordinary Conversion is preserved if the command is not applicable.
  if (key_command == keymap::ConversionState::REVERT_ZENZ_TO_MOZC) {
    return RevertShownZenzFix(command);
  }

  // Backspace in a conversion, where the key map says so (the Mac's maps):
  // the last character of the reading goes, as in the Mac's own input; Esc
  // goes back to the whole reading.  Live conversion keeps the words shown
  // (see BackspaceKeepingShown); off, the reading is shown in kana.  A
  // reconversion of a selected text is left as it was: its reading comes
  // from the text replaced.
  if (key_command == keymap::ConversionState::BACKSPACE && !is_prediction &&
      !live_conversion_active_ &&
      context_->state() == ImeContext::CONVERSION &&
      context_->composer().source_text().empty() &&
      command_sequence.size() == 1) {
    return BackspaceInConversion(command);
  }

  // Honor an explicit editing command on any bound key. Keep the command
  // sequence dispatcher responsible for executing macro continuations.
  // This must precede generic live-conversion promotion.
  if (key_command == keymap::ConversionState::BACKSPACE) {
    return ExecuteCommandSequence(command_sequence, command);
  }

  // The first Space, ↓, Shift+Space or ↑ on a text nobody chose opens its
  // list with it chosen.
  if (OpensListOnShownText(*keymap, binding_key, key_command,
                           command_sequence, is_prediction,
                           shown_not_chosen)) {
    return OpenListOnShownText(command);
  }

  if (live_conversion_active_) {
    // Backward compatibility with older CUSTOM tables lacking a specialized
    // Backspace row. Built-in maps now express this behavior explicitly in
    // LiveConversion, and custom explicit overrides always win.
    if (live_keymap_active && IsPlainBackspaceKey(input_key) &&
        key_command == keymap::ConversionState::CANCEL &&
        !specialized_override) {
      return Backspace(command);
    }

    // If a zenz correction is visible, Enter should commit the zenz value
    // immediately. Do not route this through normal Commit(), because some client
    // paths may promote the live conversion state before Commit() observes the
    // zenz state.
    if (key_command == keymap::ConversionState::COMMIT &&
        HasVisibleZenzLiveCorrection()) {
      if (!CommitZenzLiveCorrectionResult(command)) {
        return false;
      }

      if (command_sequence.size() == 1) {
        return true;
      }

      const commands::Output zenz_commit_output = command->output();

      keymap::CommandSequence remaining_sequence(
          command_sequence.begin() + 1, command_sequence.end());
      return ExecuteCommandSequenceWithInitialOutput(
          remaining_sequence, &zenz_commit_output, command);
    }

    // IME-off commits the current user-visible presentation before switching
    // to direct input.  Do not let the generic conversion-command path clear a
    // visible Zenz presentation first; Commit() already knows how to commit it.
    if (key_command == keymap::ConversionState::IME_OFF &&
        HasVisibleZenzLiveCorrection()) {
      return ExecuteCommandSequence(command_sequence, command);
    }

    // Commit the exact passive suggestion snapshot before the generic
    // promotion clears live provenance.  The snapshot commit also preserves
    // ordinary suggestion learning and Undo semantics.
    if (key_command == keymap::ConversionState::COMMIT_FIRST_SUGGESTION) {
      return ExecuteCommandSequence(command_sequence, command);
    }

    // A prediction key such as Tab should focus prediction candidates even while
    // live conversion is active.  Do this before the generic live-conversion
    // promotion below, otherwise PredictAndConvert() would see an ordinary
    // CONVERSION state and fall back to ConvertNext().  Other conversion
    // commands still follow their existing keymap-defined conversion path.
    if (key_command == keymap::ConversionState::PREDICT_AND_CONVERT) {
      if (!PredictAndConvertFromLiveConversion(command)) {
        return false;
      }

      if (command_sequence.size() == 1) {
        return true;
      }

      const commands::Output prediction_output = command->output();
      keymap::CommandSequence remaining_sequence(
          command_sequence.begin() + 1, command_sequence.end());
      return ExecuteCommandSequenceWithInitialOutput(
          remaining_sequence, &prediction_output, command);
    }

    // While typing with live conversion no candidate has been chosen: the
    // text shown is what the conversion gives for now.  Ctrl+Delete takes no
    // word out of the candidates then, unseen.  (On a fix of Zenz's it turns
    // the fix down; that key is bound in the Zenz keymap, not here.)
    // A check of Zenz's under way is dropped, as Mozc's Ctrl+Delete did: the
    // text Mozc shows stays.
    if (key_command == keymap::ConversionState::DELETE_SELECTED_CANDIDATE &&
        !HasVisibleZenzLiveCorrection()) {
      // The display and the list stay as they are.
      CancelPendingZenzLiveCorrection();
      return OutputShownLiveConversion(command);
    }

    // Explicit conversion operations such as Space, candidate movement, or Cancel
    // promote live conversion back to normal conversion behavior.  When a visible
    // zenz layer exists, plain Space is consumed above to peel off that layer first.
    if (key_command != keymap::ConversionState::INSERT_CHARACTER) {
      if (key_command != keymap::ConversionState::COMMIT) {
        // Moving among the segments and candidates, or committing the first
        // segment, works on the checked text: the fix shown is kept.
        if (ZenzCheckWaitsForKey(key_command, input_key) &&
            !PromoteVisibleZenzFixToConversion() &&
            CommitShownZenzFixForKey(key_command, command_sequence,
                                     command)) {
          return true;
        }
        ClearZenzLiveCorrectionState();
      }
      live_conversion_active_ = false;
      context_->mutable_converter()->SetCandidateListVisible(true);
      // No segment was chosen while typing: a key that changes the kind of
      // characters works on the word just typed, the last segment.  The
      // other segments keep the text shown.
      if (command_sequence.size() == 1 && ChangesCharacterKind(key_command)) {
        context_->mutable_converter()->SegmentFocusLast();
      }
    }
  }

  if (toggle_hiragana_katakana) {
    command_sequence = {HiraganaKatakanaToggleCommand()};
  }
  const bool executed = ExecuteCommandSequence(command_sequence, command);
  // Live conversion on or off.
  shown_not_chosen_ =
      command_sequence.size() == 1 &&
      (KeepsShownForConvertNext(key_command) ||
       ChangesCharacterKind(key_command)) &&
      context_->state() == ImeContext::CONVERSION &&
      !context_->converter().IsCandidateListVisible();
  return executed;
}

bool Session::OpensListOnShownText(
    const keymap::KeyMapManager& keymap, const commands::KeyEvent& binding_key,
    const keymap::ConversionState::Commands key_command,
    const keymap::CommandSequence& sequence, const bool is_prediction,
    const bool shown_not_chosen) const {
  if (!IsNextOrPrevCandidate(keymap, binding_key, key_command) ||
      sequence.size() != 1 || is_prediction ||
      context_->state() != ImeContext::CONVERSION) {
    return false;
  }
  // While typing with live conversion, the text shown is what the
  // conversion gives for now, or Zenz's fix of it.  There ↓ is the next
  // candidate by its own row, and PredictAndConvert picks a suggestion
  // (Ctrl+N on a list of suggestions).
  if (live_conversion_active_) {
    return key_command != keymap::ConversionState::PREDICT_AND_CONVERT;
  }
  return shown_not_chosen;
}

bool Session::OpenListOnShownText(commands::Command* command) {
  if (live_conversion_active_) {
    // A fix of Zenz's on screen (or one the check that the key waited for
    // gave) is made the conversion, as the arrows do: Mozc's text is among
    // its candidates.  Picking it corrects this text only; Ctrl+Delete on
    // the fix is what turns it down.  When Mozc cannot write the fix, the
    // fix stays shown as it is: the key does not put another text in its
    // place.  Pressed again on that fix, the key opens Mozc's list, at its
    // head, so that it never stays without a list.
    //
    // Without a fix (none was found, the check ended without one, or Zenz
    // was dropped with its text on screen: the field turned a password's, or
    // Zenz was turned off), Mozc's text is shown as the conversion.
    if (HasVisibleZenzLiveCorrection() &&
        zenz_fix_kept_by_convert_next_ != zenz_live_visible_generation_ &&
        !PromoteVisibleZenzFixToConversion()) {
      zenz_fix_kept_by_convert_next_ = zenz_live_visible_generation_;
      return OutputShownLiveConversion(command);
    }
    ClearZenzLiveCorrectionState();
    live_conversion_active_ = false;
  }
  command->mutable_output()->set_consumed(true);
  // A kind of characters chosen is in the list's last entry, the other
  // kinds: the list opens on the same text among the candidates when it is
  // there (hiragana, katakana), else on that entry, as it is.
  context_->mutable_converter()->FocusShownCandidateOnTopLevel();
  context_->mutable_converter()->SetCandidateListVisible(true);
  Output(command);
  return true;
}

namespace {

// Hiragana, with no katakana or kanji: letters, digits and symbols go with
// either kana.  ー and ・ are in the katakana block but used in both.
bool IsHiraganaTarget(absl::string_view text) {
  bool has_hiragana = false;
  for (const char32_t c : Utf8AsChars32(text)) {
    if (c == 0x30FC || c == 0x30FB) {
      continue;
    }
    switch (Util::GetScriptType(c)) {
      case Util::HIRAGANA:
        has_hiragana = true;
        break;
      case Util::KATAKANA:
      case Util::KANJI:
        return false;
      default:
        break;
    }
  }
  return has_hiragana;
}

}  // namespace

std::string Session::HiraganaKatakanaToggleCommand() const {
  commands::Preedit preedit;
  if (context_->state() == ImeContext::CONVERSION) {
    commands::Output output;
    context_->converter().FillOutput(context_->composer(), &output);
    preedit = output.preedit();
  } else {
    context_->converter().FillPreedit(context_->composer(), &preedit);
  }
  std::string target;
  for (const commands::Preedit::Segment& segment : preedit.segment()) {
    if (segment.annotation() == commands::Preedit::Segment::HIGHLIGHT) {
      target = segment.value();
      break;
    }
  }
  if (target.empty()) {
    for (const commands::Preedit::Segment& segment : preedit.segment()) {
      target += segment.value();
    }
  }
  return IsHiraganaTarget(target) ? "DisplayAsFullKatakana"
                                  : "DisplayAsHiragana";
}

bool Session::KeepsShownForConvertNext(
    const keymap::ConversionState::Commands key_command) {
  switch (key_command) {
    // Moving to another segment shows no other text.
    case keymap::ConversionState::SEGMENT_FOCUS_LEFT:
    case keymap::ConversionState::SEGMENT_FOCUS_RIGHT:
    case keymap::ConversionState::SEGMENT_FOCUS_FIRST:
    case keymap::ConversionState::SEGMENT_FOCUS_LAST:
    // A segment made longer or shorter shows its first candidate, and the
    // first segment committed leaves the rest as they were shown: nobody
    // chose those either.
    case keymap::ConversionState::SEGMENT_WIDTH_EXPAND:
    case keymap::ConversionState::SEGMENT_WIDTH_SHRINK:
    case keymap::ConversionState::COMMIT_SEGMENT:
      return true;
    default:
      return false;
  }
}

void Session::UpdatePreferences(commands::Command* command) {
  DCHECK(command);
  const config::Config& config = command->input().config();
  if (command->input().has_capability()) {
    *context_->mutable_client_capability() = command->input().capability();
  }

  // Update config values modified temporarily.
  // TODO(team): Stop using config for temporary modification.
  if (config.has_selection_shortcut()) {
    context_->mutable_converter()->set_selection_shortcut(
        config.selection_shortcut());
  }

#if (defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE) || defined(__linux__) || \
    defined(__wasm__)
  context_->mutable_converter()->set_use_cascading_window(false);
#else   // TARGET_OS_IPHONE || __linux__ || __wasm__
  if (config.has_use_cascading_window()) {
    context_->mutable_converter()->set_use_cascading_window(
        config.use_cascading_window());
  }
#endif  // TARGET_OS_IPHONE || __linux__ || __wasm__
}

bool Session::IMEOn(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  ClearUndoContext();

  SetSessionState(ImeContext::PRECOMPOSITION, context_.get());
  if (command->input().has_key() && command->input().key().has_mode()) {
    ApplyCompositionMode(command->input().key().mode(),
                         context_->mutable_composer());
  }
  OutputMode(command);
  return true;
}

bool Session::IMEOnWhenAlreadyOn(commands::Command* command) {
  const composer::Composer& composer = context_->composer();
  // Shift-triggered ASCII mode is temporary.  Restore Japanese input without
  // committing the existing preedit, which may contain both ASCII and kana.
  // An explicitly selected HALF_ASCII mode has no distinct comeback mode.
  if (composer.GetInputMode() == transliteration::HALF_ASCII &&
      composer.GetComebackInputMode() != composer.GetInputMode()) {
    return CompositionModeHiragana(command);
  }
  return DoNothing(command);
}

bool Session::IMEOff(commands::Command* command) {
  ConfirmPendingDirectCommitLearning("ime_off_after_direct_commit_learning");

  command->mutable_output()->set_consumed(true);
  ClearUndoContext();

  Commit(command);

  // Reset the context.
  context_->mutable_converter()->Reset();

  SetSessionState(ImeContext::DIRECT, context_.get());
  OutputMode(command);
  return true;
}

bool Session::MakeSureIMEOn(mozc::commands::Command* command) {
  if (command->input().has_command() &&
      command->input().command().has_composition_mode() &&
      (command->input().command().composition_mode() == commands::DIRECT)) {
    // This is invalid and unsupported usage.
    return false;
  }

  command->mutable_output()->set_consumed(true);
  if (context_->state() == ImeContext::DIRECT) {
    ClearUndoContext();
    SetSessionState(ImeContext::PRECOMPOSITION, context_.get());
  }
  if (command->input().has_command() &&
      command->input().command().has_composition_mode()) {
    ApplyCompositionMode(command->input().command().composition_mode(),
                         context_->mutable_composer());
  }
  OutputMode(command);
  return true;
}

bool Session::MakeSureIMEOff(mozc::commands::Command* command) {
  ConfirmPendingDirectCommitLearning(
      "make_sure_ime_off_after_direct_commit_learning");

  if (command->input().has_command() &&
      command->input().command().has_composition_mode() &&
      (command->input().command().composition_mode() == commands::DIRECT)) {
    // This is invalid and unsupported usage.
    return false;
  }

  command->mutable_output()->set_consumed(true);
  if (context_->state() != ImeContext::DIRECT) {
    ClearUndoContext();
    Commit(command);
    // Reset the context.
    context_->mutable_converter()->Reset();
    SetSessionState(ImeContext::DIRECT, context_.get());
  }
  if (command->input().has_command() &&
      command->input().command().has_composition_mode()) {
    ApplyCompositionMode(command->input().command().composition_mode(),
                         context_->mutable_composer());
  }
  OutputMode(command);
  return true;
}

bool Session::EchoBack(commands::Command* command) {
  command->mutable_output()->set_consumed(false);
  context_->mutable_converter()->Reset();
  OutputKey(command);
  return true;
}

bool Session::EchoBackAndClearUndoContext(commands::Command* command) {
  command->mutable_output()->set_consumed(false);

  // Don't clear undo context when KeyEvent has a modifier key only.
  // TODO(hsumita): A modifier key may be assigned to another functions.
  //                ex) InsertSpace
  //                We need to check it outside of this function.
  const commands::KeyEvent& key_event = command->input().key();

  // Learning cancellation is decided by the executed keymap command (Revert,
  // Undo, or CancelLastLearning), not the physical Backspace/Escape key.
  // Pass-through keys end the short reversible window. Cancel-like fallbacks
  // are handled before reaching this method in SendKeyPrecompositionState().
  if (!IsPureModifierKeyEvent(key_event)) {
    ConfirmPendingDirectCommitLearning("echo_back_after_direct_commit");
    ClearUndoContext();
  }

  return EchoBack(command);
}

bool Session::DoNothing(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  // With live conversion, what is shown may not be the converter's own
  // output (a display held while the reading is cut, a fix of Zenz's, the
  // list of suggestions): a key that does nothing shows it again as it is.
  if (live_conversion_active_ && context_->state() == ImeContext::CONVERSION) {
    return OutputShownLiveConversion(command);
  }
  // Quick hack for zero query suggestion.
  // Caveats: Resetting converter causes b/8703702 on Windows.
  // Basically we should not *do* something in DoNothing.
  // TODO(komatsu): Fix this.
  if (context_->GetRequest().zero_query_suggestion() &&
      context_->converter().IsActive() &&
      (context_->state() == ImeContext::PRECOMPOSITION)) {
    context_->mutable_converter()->Reset();
    Output(command);
  }
  if (context_->state() & (ImeContext::COMPOSITION | ImeContext::CONVERSION)) {
    Output(command);
  }
  return true;
}

bool Session::CancelLastLearning(commands::Command* command) {
  if (context_->state() != ImeContext::PRECOMPOSITION) {
    return DoNothing(command);
  }

  // Bypass the retention preference only for this explicit command.  Preserve
  // the Undo snapshot so the user may still restore the text independently.
  DiscardPendingDirectCommitLearning("explicit_cancel_last_learning", true);
  if (ShouldRevertConverterOnUndo()) {
    context_->mutable_converter()->Revert();
    // A subsequent text Undo must not revert the same learning a second time.
    undo_contexts_.back().revert_converter_on_undo = false;
  }

  command->mutable_output()->set_consumed(true);
  Output(command);
  return true;
}

bool Session::Revert(commands::Command* command) {
  DiscardPendingDirectCommitLearning(
      "revert_after_direct_commit_learning");

  ClearPendingRerankedPreeditCommitAfterConvertCancel();

  if (context_->state() == ImeContext::PRECOMPOSITION) {
    if (context_->GetConfig().preserve_learning_on_commit_undo()) {
      context_->mutable_converter()->ConfirmLastCommitLearning();
    } else {
      context_->mutable_converter()->Revert();
    }
    return EchoBackAndClearUndoContext(command);
  }

  if (!(context_->state() &
        (ImeContext::COMPOSITION | ImeContext::CONVERSION))) {
    return DoNothing(command);
  }

  command->mutable_output()->set_consumed(true);
  ClearUndoContext();

  SetStateToPredompositionAndCancel(context_.get());
  ClearLiveConversionState();
  Output(command);
  return true;
}

bool Session::ResetContext(commands::Command* command) {
  ConfirmPendingDirectCommitLearning(
      "reset_context_after_direct_commit_learning");

  ClearPendingRerankedPreeditCommitAfterConvertCancel();

  if (context_->state() == ImeContext::PRECOMPOSITION) {
    context_->mutable_converter()->Reset();
    return EchoBackAndClearUndoContext(command);
  }

  command->mutable_output()->set_consumed(true);
  ClearUndoContext();

  context_->mutable_converter()->Reset();

  SetStateToPredompositionAndCancel(context_.get());
  ClearLiveConversionState();
  Output(command);
  return true;
}

void Session::SetTable(std::shared_ptr<const composer::Table> table) {
  if (!table) {
    return;
  }
  ClearUndoContext();
  context_->mutable_composer()->SetTable(std::move(table));
}

void Session::SetConfig(std::shared_ptr<const config::Config> config) {
  DCHECK(config);
  ClearUndoContext();
  const config::Config& old_config = context_->GetConfig();
  const bool zenz_turned_off =
      old_config.use_zenz_live_correction() &&
      !config->use_zenz_live_correction();
  // Live conversion as it works, not as saved: it is off in apps that
  // suppress it and with auto conversion (the old config is already
  // normalized so below), and saving another setting there changes nothing.
  const auto live_in_effect = [this](const config::Config& c) {
    return c.use_live_conversion() && !c.use_auto_conversion() &&
           !suppress_live_conversion_;
  };
  const bool live_turned_off =
      live_in_effect(old_config) && !live_in_effect(*config);
  const bool zenz_switch_changed =
      old_config.use_zenz_live_correction() !=
          config->use_zenz_live_correction() ||
      live_in_effect(old_config) != live_in_effect(*config);
  // Zenz's text on screen (a fix, or the display held while a check runs),
  // which stays there until the next command: dropped below.
  std::string zenz_shown_text;
  if (zenz_switch_changed && live_conversion_active_ &&
      context_->state() == ImeContext::CONVERSION &&
      (pending_zenz_live_.pending || HasVisibleZenzLiveCorrection())) {
    zenz_shown_text = ShownLiveConversionText();
  }
  if (zenz_switch_changed) {
    // A check asked under the old setting is not for the new one: its answer
    // is dropped, and a fix on screen gives way to Mozc's text, shown from
    // the next command. A check of Space's waits no more: the reading stays
    // and the next Space converts it.
    if (live_conversion_active_ && live_turned_off) {
      CancelLiveConversionForEditing();
      ClearLiveConversionState();
    }
    CancelPendingZenzLiveCorrection();
    ClearZenzLiveCorrectionState();
  }
  if (zenz_turned_off) {
    // Nothing Zenz offered is turned down while Zenz is off.  (The undo
    // entries, with their turn-downs, went with ClearUndoContext() above, as
    // on any SetConfig() in upstream Mozc.)
    zenz_rejection_reverted_.reset();
    zenz_rejection_withheld_.clear();
  }
  if (config->use_auto_conversion() || suppress_live_conversion_) {
    // Keep the shared user config unchanged. Also protect callers that
    // supply a Config directly instead of using ConfigHandler's normalization.
    if (config->use_live_conversion()) {
      auto normalized = std::make_shared<config::Config>(*config);
      normalized->set_use_live_conversion(false);
      config = std::move(normalized);
    }
    // A settings change must invalidate existing automatic live work, not
    // just prevent scheduling new work. Keep ordinary conversion.
    if (live_conversion_active_) {
      CancelLiveConversionForEditing();
      ClearLiveConversionState();
    }
  }
  context_->SetConfig(std::move(config));
  if (!zenz_shown_text.empty()) {
    // The next command was pressed on the text still on screen: a commit by
    // it commits that (see zenz_dropped_shown_), unless it is what Mozc
    // shows now (the kana, when live conversion is off).
    const std::string mozc_text =
        context_->state() == ImeContext::CONVERSION
            ? ShownLiveConversionText()
            : context_->composer().GetStringForPreedit();
    if (zenz_shown_text != mozc_text) {
      zenz_dropped_shown_next_.emplace(context_->composer().GetQueryForConversion(),
                                 std::move(zenz_shown_text));
    }
  }
}

void Session::SetRequest(std::shared_ptr<const commands::Request> request) {
  DCHECK(request);
  ClearUndoContext();
  context_->SetRequest(std::move(request));
}

void Session::SetKeyMapManager(
    std::shared_ptr<const mozc::keymap::KeyMapManager> key_map_manager) {
  DCHECK(key_map_manager);
  context_->SetKeyMapManager(key_map_manager);
}

bool Session::GetStatus(commands::Command* command) {
  OutputMode(command);
  return true;
}

bool Session::RequestConvertReverse(commands::Command* command) {
  if (context_->state() != ImeContext::PRECOMPOSITION &&
      context_->state() != ImeContext::DIRECT) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);
  Output(command);

  // Fill callback message.
  commands::SessionCommand* session_command =
      command->mutable_output()->mutable_callback()->mutable_session_command();
  session_command->set_type(commands::SessionCommand::CONVERT_REVERSE);
  return true;
}

bool Session::RequestReconvertSelectionOrInsertSpace(
    commands::Command* command) {
  if (context_->state() != ImeContext::PRECOMPOSITION) {
    return DoNothing(command);
  }

  // The TSF client applies this output only when reconversion is unavailable.
  // A half-width fallback must be committed by Titiq: once OnTestKey reserves
  // the physical Space, some clients will not deliver a pass-through key.
  // Normal InsertSpaceHalfWidth behavior remains unchanged elsewhere.
  const bool inserted =
      IsFullWidthInsertSpace(command->input())
          ? InsertSpaceFullWidth(command)
          : InsertSpaceHalfWidth(command, /*allow_pass_through=*/false);
  if (!inserted) {
    return false;
  }

  commands::SessionCommand* session_command =
      command->mutable_output()->mutable_callback()->mutable_session_command();
  session_command->set_type(
      commands::SessionCommand::RECONVERT_SELECTION_OR_INSERT_SPACE);
  return true;
}

bool Session::ConvertReverse(commands::Command* command) {
  if (context_->state() != ImeContext::PRECOMPOSITION &&
      context_->state() != ImeContext::DIRECT) {
    return DoNothing(command);
  }

  const std::string& composition = command->input().command().text();

  // Validate before requesting reverse conversion
  if (!Util::IsValidUtf8(composition)) {
    DLOG(INFO) << "Input is not valid text as utf8";
    return DoNothing(command);
  }
  for (ConstChar32Iterator iter(composition); !iter.Done(); iter.Next()) {
    if (!Util::IsAcceptableCharacterAsCandidate(iter.Get())) {
      DLOG(INFO)
          << "Input contains characters not suitable for reverse conversion";
      return DoNothing(command);
    }
  }

  std::string reading;
  if (!context_->mutable_converter()->GetReadingText(composition, &reading)) {
    LOG(ERROR) << "Failed to get reading text";
    return DoNothing(command);
  }

  state_before_reconversion_ = context_->state();
  // Only the text the client sends with the reconversion is read before the
  // selection.  The context kept from where the user typed last is about
  // another place, so without one sent nothing is read before it.
  *context_->mutable_client_context() = command->input().context();
  composer::Composer* composer = context_->mutable_composer();
  composer->Reset();
  ClearUndoContext();
  if (IsRomajiReadingForReverseConversion(*context_, reading)) {
    for (const char c : reading) {
      composer->InsertCharacter(std::string(1, c));
    }
  } else {
    composer->InsertCharacterPreedit(reading);
  }
  composer->set_source_text(composition);
  // Zenz checks the conversion as on Space, before it is shown.  The
  // selected text is replaced by the conversion in one step, so the check is
  // waited for here (at most as long as Space waits), not shown in kana.
  SetSessionState(ImeContext::COMPOSITION, context_.get());
  if (MaybeStartZenzVerifyOnSpace(
          command, context_->converter().conversion_preferences(),
          /*show_candidate_window=*/true, /*reconversion=*/true)) {
    // FinishZenzVerifyOnSpace() gives the output: the conversion, or the
    // selection left as it is.
    SettleZenzCheck(command);
    return true;
  }
  // start conversion here, with the text before the selection as on Space.
  if (!context_->mutable_converter()->Convert(
          *composer, context_->client_context(),
          context_->converter().conversion_preferences())) {
    LOG(ERROR) << "Failed to start conversion for reverse conversion";
    return LeaveTheSelectionOnFailedReconversion(command);
  }

  command->mutable_output()->set_consumed(true);

  SetSessionState(ImeContext::CONVERSION, context_.get());
  context_->mutable_converter()->SetCandidateListVisible(true);
  Output(command);
  ResumeCommandSequenceAfterReconversion(command);
  return true;
}

// A reconversion that cannot convert leaves the selected text as it is:
// nothing replaces it, with Zenz or without.
bool Session::LeaveTheSelectionOnFailedReconversion(
    commands::Command* command) {
  context_->mutable_composer()->Reset();
  SetSessionState(state_before_reconversion_, context_.get());
  return DoNothing(command);
}

void Session::ResumeCommandSequenceAfterReconversion(
    commands::Command* command) const {
  if (command_sequence_waits_for_reconversion_ &&
      !pending_command_sequence_.empty()) {
    command->mutable_output()->set_command_sequence_resume_generation(
        command_sequence_generation_);
  }
}

bool Session::RequestUndo(commands::Command* command) {
  // This only requests a platform callback.  The platform may decline or be
  // unable to delete committed text, so reversible learning is left intact
  // until Undo() actually accepts the request.
  if (!(context_->state() &
        (ImeContext::PRECOMPOSITION | ImeContext::CONVERSION |
         ImeContext::COMPOSITION))) {
    return DoNothing(command);
  }

  // If undo context is empty, echoes back the key event so that it can be
  // handled by the application. b/5553298
  if (context_->state() == ImeContext::PRECOMPOSITION && !HasUndoContext()) {
    return EchoBack(command);
  }

  command->mutable_output()->set_consumed(true);
  Output(command);

  // Fill callback message.
  commands::SessionCommand* session_command =
      command->mutable_output()->mutable_callback()->mutable_session_command();
  session_command->set_type(commands::SessionCommand::UNDO);
  return true;
}

bool Session::Undo(commands::Command* command) {
  if (!(context_->state() &
        (ImeContext::PRECOMPOSITION | ImeContext::CONVERSION |
         ImeContext::COMPOSITION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);

  // Check the undo context
  if (!HasUndoContext()) {
    // Preserve the preedit/candidate presentation for a redundant Undo, but
    // do not reset the converter or any reversible learning state.  Unlike
    // DoNothing(), FillOutput() does not consume the converter's output.
    OutputMode(command);
    if (context_->state() == ImeContext::COMPOSITION ||
        context_->state() == ImeContext::CONVERSION) {
      context_->converter().FillOutput(context_->composer(),
                                       command->mutable_output());
      MaybeUpdateCandidateActionFooter(command->mutable_output());
    }
    return true;
  }

  size_t result_size = 0;
  int32_t cursor_offset = 0;
  if (context_->output().has_result()) {
    // Check the client's capability
    if (!(context_->client_capability().text_deletion() &
          commands::Capability::DELETE_PRECEDING_TEXT)) {
      // DoNothing() may reset an active zero-query converter; do not touch
      // reversible learning when the client cannot delete the committed text.
      OutputMode(command);
      return true;
    }
    result_size = Util::CharsLen(context_->output().result().value());
    cursor_offset = context_->output().result().cursor_offset();
  }

  // Validate before mutating any of the learning ledgers or undo snapshots.
  // A failed Undo (e.g. DELETE_PRECEDING_TEXT not supported by the client)
  // must not leave the committed text visible with its learning deleted.
  DiscardPendingDirectCommitLearning(
      "undo_command_after_direct_commit_learning");
  UndoZenzRejections();
  ClearPendingRerankedPreeditCommitAfterConvertCancel();

  // Roll back converter learning only for commit paths that actually used the
  // converter. Pending-display Submit commits a visible string directly and
  // therefore has no converter learning to revert.
  if (ShouldRevertConverterOnUndo()) {
    if (context_->GetConfig().preserve_learning_on_commit_undo()) {
      context_->mutable_converter()->ConfirmLastCommitLearning();
    } else {
      context_->mutable_converter()->Revert();
    }
  }

  PopUndoContext();

  if (result_size > 0) {
    commands::DeletionRange* range =
        command->mutable_output()->mutable_deletion_range();
    range->set_offset(-(static_cast<int32_t>(result_size) + cursor_offset));
    range->set_length(result_size);
  }

  Output(command);
  return true;
}

bool Session::SelectCandidateInternal(commands::Command* command) {
  // If the current state is not conversion, composition or
  // precomposition, the candidate window should not be shown.  (On
  // composition or precomposition, the window is able to be shown as
  // a suggestion window).
  if (!(context_->state() & (ImeContext::CONVERSION | ImeContext::COMPOSITION |
                             ImeContext::PRECOMPOSITION))) {
    return false;
  }
  if (!command->input().has_command() || !command->input().command().has_id()) {
    LOG(WARNING) << "input.command or input.command.id did not exist.";
    return false;
  }
  // Passive live suggestions belong to a cloned ImeContext, not the real
  // converter.  Candidate IDs are local to their owning candidate list.  Never
  // resolve a displayed suggestion ID against the hidden real converter.
  if (live_conversion_active_) {
    const commands::CandidateWindow& window =
        live_conversion_suggestion_candidate_window_;
    const ImeContext* suggestion_context =
        live_conversion_suggestion_context_.get();

    if (!IsPassiveLiveSuggestionCandidateWindow(window) ||
        suggestion_context == nullptr ||
        suggestion_context->composer().GetQueryForConversion() !=
            context_->composer().GetQueryForConversion()) {
      return false;
    }

    commands::Output snapshot_output;
    suggestion_context->converter().FillOutput(
        suggestion_context->composer(), &snapshot_output);
    if (!snapshot_output.has_candidate_window() ||
        !HaveSamePassiveSuggestionCandidates(
            window, snapshot_output.candidate_window())) {
      return false;
    }

    bool id_is_visible = false;
    for (const auto& candidate : window.candidate()) {
      if (candidate.has_id() &&
          candidate.id() == command->input().command().id()) {
        id_is_visible = true;
        break;
      }
    }
    if (!id_is_visible) {
      return false;
    }

    auto focused_context = std::make_unique<ImeContext>(*suggestion_context);
    if (!focused_context->mutable_converter()
             ->FocusSuggestionCandidateWithoutPrediction(
                 command->input().command().id())) {
      return false;
    }
    ClearLiveConversionState();
    context_ = std::move(focused_context);
    command->mutable_output()->set_consumed(true);
    SetSessionState(ImeContext::CONVERSION, context_.get());
    return true;
  }

  if (!context_->converter().IsActive()) {
    LOG(WARNING) << "converter is not active. (no candidates)";
    return false;
  }

  // A candidate ID from the visible SUGGESTION list must be resolved
  // against that very list, not against a newly generated PREDICTION list.
  // FocusSuggestionCandidateWithoutPrediction also retains the provenance
  // needed when the later commit uses EngineConverter::Commit().
  if (context_->converter().CheckState(EngineConverterInterface::SUGGESTION)) {
    if (!context_->mutable_converter()
             ->FocusSuggestionCandidateWithoutPrediction(
                 command->input().command().id())) {
      return false;
    }
  } else {
    context_->mutable_converter()->CandidateMoveToId(
        command->input().command().id(), context_->composer());
  }
  command->mutable_output()->set_consumed(true);
  SetSessionState(ImeContext::CONVERSION, context_.get());

  return true;
}

bool Session::UpdatePinnedCandidate(commands::Command* command, bool pin) {
  const commands::SessionCommand& action = command->input().command();
  if (context_->state() != ImeContext::CONVERSION ||
      !context_->converter().CheckState(EngineConverterInterface::CONVERSION) ||
      !action.has_id() || !action.has_text() || action.text().empty() ||
      !action.has_pin_reading() || context_->GetConfig().incognito_mode() ||
      context_->composer().GetInputFieldType() == commands::Context::PASSWORD ||
      live_conversion_active_) {
    LOG(WARNING) << "[titiq-pin] rejected: unsupported session state";
    return DoNothing(command);
  }

  // Do not infer the reading from a candidate ID. IDs are transient and
  // detached Zenz suggestions can reuse the same integer in another context.
  std::vector<std::string> keys;
  if (!context_->converter().GetConversionSegmentKeys(&keys) ||
      keys.size() != 1 || keys[0].empty() ||
      keys[0] != action.pin_reading()) {
    LOG(WARNING) << "[titiq-pin] rejected: reading or segmentation mismatch";
    return DoNothing(command);
  }

  commands::Output snapshot;
  context_->converter().FillOutput(context_->composer(), &snapshot);
  if (!snapshot.has_candidate_window() ||
      snapshot.candidate_window().category() != commands::CONVERSION) {
    LOG(WARNING) << "[titiq-pin] rejected: no visible conversion list";
    return DoNothing(command);
  }

  bool matches_visible_candidate = false;
  for (const auto& candidate : snapshot.candidate_window().candidate()) {
    if (candidate.has_id() && candidate.id() == action.id() &&
        candidate.value() == action.text()) {
      matches_visible_candidate = true;
      break;
    }
  }
  if (!matches_visible_candidate) {
    LOG(WARNING) << "[titiq-pin] rejected: stale candidate identity";
    return DoNothing(command);
  }

  // The renderer's identity match alone cannot distinguish normal, meta,
  // command, or multi-segment candidates. Reject ineligible pins BEFORE any
  // persistent write; leave a previous valid pin for this reading intact.
  if (pin && !context_->converter().CanPinCandidate(
                 action.id(), keys[0], action.text())) {
    LOG(WARNING) << "[titiq-pin] rejected: candidate is not promotable";
    return DoNothing(command);
  }

  engine::PinnedCandidateStore& store =
      engine::PinnedCandidateStore::Instance();
  const bool saved = pin ? store.Pin(keys[0], action.text())
                         : store.Unpin(keys[0], action.text());
  if (!saved) {
    LOG(WARNING) << "[titiq-pin] rejected: store write or conditional unpin failed";
    return DoNothing(command);
  }
  // A successful pin should be visible immediately. Move the in-memory
  // candidate to the top without issuing a new conversion (or changing the
  // user's stored history). On unpin, clear its marker now and let the next
  // conversion compute ordinary ranking again.
  if (pin && !context_->mutable_converter()->PromotePinnedCandidate(
                 action.id(), keys[0], action.text())) {
    LOG(WARNING) << "[titiq-pin] persisted but in-place promotion unavailable";
  }
  command->mutable_output()->set_consumed(true);
  Output(command);
  return true;
}

bool Session::SelectCandidate(commands::Command* command) {
  if (!SelectCandidateInternal(command)) {
    return DoNothing(command);
  }
  Output(command);
  return true;
}

bool Session::CommitCandidate(commands::Command* command) {
  if (!(context_->state() & (ImeContext::COMPOSITION | ImeContext::CONVERSION |
                             ImeContext::PRECOMPOSITION))) {
    return false;
  }
  const commands::Input& input = command->input();
  if (!input.has_command() || !input.command().has_id()) {
    LOG(WARNING) << "input.command or input.command.id did not exist.";
    return false;
  }

  // Live conversion deliberately keeps the real converter in CONVERSION while
  // rendering a passive SUGGESTION list generated from a cloned ImeContext.
  // Therefore an ID from the visible suggestion window must never be resolved
  // against the real converter: the same integer can identify an unrelated
  // normal-conversion candidate.
  const commands::CandidateWindow* passive_suggestion_window = nullptr;
  std::unique_ptr<ImeContext>* passive_suggestion_context_owner = nullptr;

  if (live_conversion_active_ &&
      live_conversion_suggestion_candidate_window_.has_category() &&
      live_conversion_suggestion_candidate_window_.category() ==
          commands::SUGGESTION &&
      live_conversion_suggestion_candidate_window_.candidate_size() > 0 &&
      !live_conversion_suggestion_candidate_window_.has_focused_index()) {
    passive_suggestion_window = &live_conversion_suggestion_candidate_window_;
    passive_suggestion_context_owner =
        &live_conversion_suggestion_context_;
  }

  const commands::CandidateWindow::Candidate* passive_suggestion = nullptr;
  if (passive_suggestion_window != nullptr) {
    for (const auto& candidate : passive_suggestion_window->candidate()) {
      if (candidate.has_id() && candidate.id() == input.command().id()) {
        passive_suggestion = &candidate;
        break;
      }
    }
  }

  // Even if an integer ID exists in the hidden converter, it must not be
  // treated as a match for an absent/stale passive live suggestion.
  if (live_conversion_active_ && passive_suggestion == nullptr) {
    return DoNothing(command);
  }

  bool submit_passive_live_suggestion = false;
  if (passive_suggestion != nullptr) {
    if (passive_suggestion_context_owner == nullptr ||
        *passive_suggestion_context_owner == nullptr) {
      LOG(ERROR) << "passive suggestion context is missing";
      return DoNothing(command);
    }

    ImeContext& passive_suggestion_context =
        **passive_suggestion_context_owner;

    // Verify that the stored semantic context still owns exactly the candidate
    // the renderer displayed. If it does not, failing closed is safer than
    // aliasing the ID into another converter state.
    commands::Output suggestion_snapshot;
    passive_suggestion_context.converter().FillOutput(
        passive_suggestion_context.composer(), &suggestion_snapshot);

    const commands::CandidateWindow::Candidate* snapshot_candidate = nullptr;
    if (suggestion_snapshot.has_candidate_window() &&
        suggestion_snapshot.candidate_window().category() ==
            commands::SUGGESTION &&
        !suggestion_snapshot.candidate_window().has_focused_index()) {
      for (const auto& candidate :
           suggestion_snapshot.candidate_window().candidate()) {
        if (candidate.has_id() && candidate.id() == input.command().id()) {
          snapshot_candidate = &candidate;
          break;
        }
      }
    }

    if (snapshot_candidate == nullptr ||
        snapshot_candidate->value() != passive_suggestion->value() ||
        passive_suggestion_context.composer().GetQueryForConversion() !=
            context_->composer().GetQueryForConversion()) {
      LOG(ERROR) << "passive suggestion semantic snapshot mismatch";
      return DoNothing(command);
    }

    submit_passive_live_suggestion = true;
  }

  if (!submit_passive_live_suggestion &&
      !context_->converter().IsActive()) {
    LOG(WARNING) << "converter is not active. (no candidates)";
    return false;
  }
  command->mutable_output()->set_consumed(true);

  PushUndoContext();

  if (submit_passive_live_suggestion) {
    // Clicking a passive suggestion is an explicit override of the speculative
    // live-conversion/Zenz presentation.  Switch to the exact cloned suggestion
    // context that produced the displayed ID, then reuse the ordinary
    // CommitSuggestionById path below.
    std::unique_ptr<ImeContext> suggestion_context =
        std::move(*passive_suggestion_context_owner);
    ClearLiveConversionState();
    context_ = std::move(suggestion_context);
  }

  if (context_->state() & ImeContext::CONVERSION) {
    // There is a focused candidate so just select a candidate based on
    // input message and commit first segment.
    context_->mutable_converter()->CandidateMoveToId(input.command().id(),
                                                     context_->composer());
    CommitHeadToFocusedSegmentsInternal(command->input().context());
  } else {
    // No candidate is focused.
    size_t consumed_key_size = 0;
    if (context_->mutable_converter()->CommitSuggestionById(
            input.command().id(), context_->composer(),
            command->input().context(), &consumed_key_size)) {
      if (consumed_key_size < context_->composer().GetLength()) {
        // partial suggestion was committed.
        context_->mutable_composer()->DeleteRange(0, consumed_key_size);
        // Don't clear the undo context, which we've just updated.
        MoveCursorToEndInternal(command, false);
        // Copy the previous output for Undo.
        *context_->mutable_output() = command->output();
        return true;
      }
    }
  }

  if (!context_->converter().IsActive()) {
    // If the converter is not active (ie. the segment size was one.),
    // the state should be switched to precomposition.
    SetSessionState(ImeContext::PRECOMPOSITION, context_.get());

    // Get suggestion if zero_query_suggestion is set.
    // zero_query_suggestion is usually set where the client is a
    // mobile.
    if (context_->GetRequest().zero_query_suggestion()) {
      Suggest(command->input());
    }
  }
  Output(command);
  // Copy the previous output for Undo.
  *context_->mutable_output() = command->output();
  return true;
}

bool Session::HighlightCandidate(commands::Command* command) {
  if (!SelectCandidateInternal(command)) {
    return false;
  }
  context_->mutable_converter()->SetCandidateListVisible(true);
  Output(command);
  return true;
}

bool Session::MaybeSelectCandidate(commands::Command* command) {
  if (context_->state() != ImeContext::CONVERSION) {
    return false;
  }
  // When using special romaji table (== The key event is from a virtual
  // keyboard), don't consume it as a shortcut selection operation.
  if (context_->GetRequest().special_romanji_table() !=
      commands::Request::DEFAULT_TABLE) {
    return false;
  }

  // Note that SHORTCUT_ASDFGHJKL should be handled even when the CapsLock is
  // enabled. This is why we need to normalize the key event here.
  // See b/5655743.
  commands::KeyEvent normalized_keyevent;
  KeyEventUtil::NormalizeModifiers(command->input().key(),
                                   &normalized_keyevent);

  // Check if the input character is in the shortcut.
  // TODO(komatsu): Support non ASCII characters such as Unicode and
  // special keys.
  const char shortcut = static_cast<char>(normalized_keyevent.key_code());
  return context_->mutable_converter()->CandidateMoveToShortcut(shortcut);
}

void Session::ClearLiveConversionState() {
  live_conversion_active_ = false;

  live_conversion_suggestion_candidate_window_.Clear();
  live_conversion_suggestion_context_.reset();
  live_conversion_holds_passive_suggestion_ = false;

  live_conversion_key_.clear();
  live_conversion_preedit_.clear();
  live_conversion_value_.clear();
  live_conversion_preedit_output_.Clear();
  pending_live_conversion_presentation_.reset();
  ClearZenzLiveCorrectionState();
}

void Session::CancelLiveConversionForEditing() {
  RestoreHeldLiveConversionDisplay();
  pending_live_conversion_presentation_.reset();
  CancelPendingZenzLiveCorrection();
  ClearZenzLiveCorrectionState();

  if (!live_conversion_active_) {
    return;
  }

  live_conversion_active_ = false;

  SetSessionState(ImeContext::COMPOSITION, context_.get());
  context_->mutable_converter()->Cancel();
}

namespace {
bool IsPassiveLiveSuggestionCandidateWindow(
    const commands::CandidateWindow& candidate_window) {
  return candidate_window.has_category() &&
         candidate_window.category() == commands::SUGGESTION &&
         candidate_window.candidate_size() > 0 &&
         !candidate_window.has_focused_index();
}

constexpr size_t kMaxPendingRomanLengthForSuggestionRefresh = 2;

bool ShouldHoldSuggestionForPendingRoman(
    const composer::Composer& composer) {
  const size_t pending_length = composer.GetPendingRomanInputLength();
  if (pending_length == 0) {
    return false;
  }

  // Only the first unresolved Roman sequence of a fresh composition is allowed
  // to refresh suggestion, and only through two characters (e.g. "s" -> "sh",
  // "k" -> "ky"). Once a fixed reading exists before the suffix, even the
  // first pending character holds the previously displayed suggestion.
  if (!composer.IsPendingRomanInputAtCompositionStart()) {
    return true;
  }

  return pending_length > kMaxPendingRomanLengthForSuggestionRefresh;
}

// A reading that ends in one unresolved "n" after a fixed reading (にほ + n).
// Live conversion converts it as ん (日本), so the suggestions must come from
// the same reading; a list held from にほ would offer 二歩 under 日本, and
// Space would walk into it. Returns the composer with that "n" resolved to
// ん, to generate suggestions from; the composer being edited keeps its "n",
// so a following vowel still makes な.
std::optional<composer::Composer> ResolveLoneTrailingN(
    const composer::Composer& composer) {
  if (composer.GetPendingRomanInputLength() != 1 ||
      composer.IsPendingRomanInputAtCompositionStart()) {
    return std::nullopt;
  }
  const std::string raw = composer.GetRawString();
  if (raw.empty() || raw.back() != 'n') {
    return std::nullopt;
  }
  composer::Composer resolved = composer;
  resolved.InsertCharacter("n");
  // Only when the table really turns "nn" into the ん the conversion uses.
  if (resolved.GetPendingRomanInputLength() != 0 ||
      resolved.GetQueryForPrediction() != composer.GetQueryForConversion()) {
    return std::nullopt;
  }
  return resolved;
}

bool IsPendingRomanSuggestionHoldKey(const commands::KeyEvent& key) {
  if (!key.has_key_code() || key.has_key_string() ||
      key.input_style() != commands::KeyEvent::FOLLOW_MODE ||
      key.modifier_keys_size() != 0 ||
      (key.has_modifiers() && key.modifiers() != 0)) {
    return false;
  }

  // Only an unmodified physical lower-case Roman key is eligible.  Modifier
  // combinations such as Ctrl+a can preserve a lower-case key_code while also
  // carrying modifier_keys, so they must be excluded explicitly rather than
  // inferred from key_code casing.
  const uint32_t key_code = key.key_code();
  return key_code >= static_cast<uint32_t>('a') &&
         key_code <= static_cast<uint32_t>('z');
}

bool HaveSamePassiveSuggestionCandidates(
    const commands::CandidateWindow& lhs,
    const commands::CandidateWindow& rhs) {
  if (!IsPassiveLiveSuggestionCandidateWindow(lhs) ||
      !IsPassiveLiveSuggestionCandidateWindow(rhs) ||
      lhs.candidate_size() != rhs.candidate_size()) {
    return false;
  }

  for (int i = 0; i < lhs.candidate_size(); ++i) {
    const commands::CandidateWindow::Candidate& lhs_candidate =
        lhs.candidate(i);
    const commands::CandidateWindow::Candidate& rhs_candidate =
        rhs.candidate(i);

    if (lhs_candidate.has_id() != rhs_candidate.has_id() ||
        (lhs_candidate.has_id() &&
         lhs_candidate.id() != rhs_candidate.id()) ||
        lhs_candidate.value() != rhs_candidate.value()) {
      return false;
    }
  }
  return true;
}

// Pending-Roman HOLD must not retain a raw-input rescue with an obsolete
// value. This detects the actual displayed candidate, not merely a change in
// keystrokes: unrelated Japanese suggestions keep their stable candidate IDs.
bool HasStaleRawInputRescue(const composer::Composer& before,
                            const composer::Composer& after,
                            const commands::CandidateWindow& window) {
  const std::string raw = before.GetRawString();
  if (raw.size() <= 3 || raw == before.GetStringForPreedit() ||
      raw == after.GetRawString() ||
      !IsPassiveLiveSuggestionCandidateWindow(window)) {
    return false;
  }
  for (const auto& candidate : window.candidate()) {
    if (candidate.value() == raw) {
      return true;
    }
  }
  return false;
}

bool ShouldSuppressShiftedAsciiAutoSuggestion(
    const config::Config& config,
    const composer::Composer& composer);
}  // namespace

bool Session::MaybeStartLiveConversion(commands::Command* command) {
  return MaybeStartLiveConversionInternal(command,
                                          /*held_suggestion=*/nullptr);
}

bool Session::MaybeStartLiveConversionWhileDeleting(
    commands::Command* command) {
  return MaybeStartLiveConversionInternal(command,
                                          /*held_suggestion=*/nullptr,
                                          /*deleting=*/true);
}

bool Session::IsLiveDisplayHeldForDeletion() const {
  return held_live_conversion_display_.has_value() &&
         held_live_conversion_display_->deleting && live_conversion_active_ &&
         context_->state() == ImeContext::CONVERSION;
}

std::optional<Session::PendingLiveConversionPresentation>
Session::TakeShownLiveConversionPresentationForEditing(
    const bool without_zenz) {
  if (held_live_conversion_display_.has_value() &&
      held_live_conversion_display_->deleting) {
    // The words shown before the kana: the next cut or the next letter goes
    // on from them, not from the conversion nobody saw.
    std::optional<PendingLiveConversionPresentation> shown =
        held_live_conversion_display_->presentation;
    RestoreHeldLiveConversionDisplay();
    return shown;
  }
  RestoreHeldLiveConversionDisplay();
  return CaptureShownLiveConversionPresentationForEditing(without_zenz);
}

void Session::ReleaseLiveDisplayHeldForDeletion(const bool check) {
  if (!IsLiveDisplayHeldForDeletion()) {
    return;
  }
  const std::string reading = context_->composer().GetQueryForConversion();
  const std::string shown = ShownLiveConversionText();
  std::optional<HeldLiveConversionDisplay> held =
      std::move(held_live_conversion_display_);
  held_live_conversion_display_.reset();
  held->deleting = false;
  commands::Command scratch;
  if (check && MaybeScheduleZenzLiveCorrection(&scratch)) {
    // As after typing: the display stays while Zenz checks the new text.
    held->since = Clock::GetAbslTime();
    held_live_conversion_display_ = std::move(held);
    ZenzDebugOutput("[zenz] display held for deletion: checked now");
    return;
  }
  // Mozc's text of the reading stands; a commit by this operation commits
  // what was on the screen.
  if (!shown.empty() && shown != ShownLiveConversionText()) {
    zenz_dropped_shown_.emplace(reading, shown);
  }
}

bool Session::MaybeStartLiveConversionInternal(
    commands::Command* command, PassiveSuggestionSnapshot* held_suggestion,
    const bool deleting) {
  if (!context_->GetConfig().use_live_conversion()) {
    return false;
  }
  held_live_conversion_display_.reset();

  if (context_->state() != ImeContext::COMPOSITION) {
    return false;
  }

  if (context_->composer().GetInputFieldType() == commands::Context::PASSWORD) {
    return false;
  }

  const transliteration::TransliterationType input_mode =
      context_->composer().GetInputMode();
  if (input_mode == transliteration::HALF_ASCII ||
      input_mode == transliteration::FULL_ASCII) {
    return false;
  }

  const size_t length = context_->composer().GetLength();
  const std::string live_conversion_key =
      context_->composer().GetQueryForConversion();

  if (ShouldSkipLiveConversionForCompositionKey(
          live_conversion_key,
          GetLiveConversionMinKeyLength(context_->GetConfig())) ||
      length != context_->composer().GetCursor()) {
    return false;
  }

  // Capture the raw composition before Convert(). These strings are the stable
  // source for the next pending-suffix display.
  const std::string live_conversion_preedit =
      context_->composer().GetStringForPreedit();

  // The display on the screen now, to keep while Zenz checks the new text.
  std::optional<HeldLiveConversionDisplay> held;
  if (deleting) {
    // The words shown whose reading is left, and the rest of the reading as
    // kana: it stays until the next operation (see HeldLiveConversionDisplay).
    commands::Command shown;
    PendingLiveConversionPresentation stable;
    if (!OutputPendingLiveConversionWithPresentation(
            &shown,
            pending_live_conversion_presentation_.has_value()
                ? &*pending_live_conversion_presentation_
                : nullptr,
            &stable) ||
        !shown.output().has_preedit()) {
      shown.Clear();
      stable = PendingLiveConversionPresentation();
      OutputComposition(&shown);
      if (shown.output().has_preedit()) {
        RestorePreeditSegmentKeysForSymbolStyle(
            live_conversion_preedit, shown.mutable_output()->mutable_preedit());
      }
    }
    if (shown.output().has_preedit()) {
      held.emplace();
      held->preedit = shown.output().preedit();
      held->deleting = true;
      // What the display was built from is what the next cut, the next
      // letter or the check goes on from.
      if (!stable.key.empty() && !stable.raw_preedit.empty() &&
          !stable.value.empty() && stable.preedit_output.segment_size() > 0) {
        held->key = stable.key;
        held->raw_preedit = stable.raw_preedit;
        held->value = stable.value;
        held->preedit_output = stable.preedit_output;
        held->presentation = std::move(stable);
      }
    }
  } else if (context_->GetConfig().use_zenz_live_correction()) {
    commands::Command shown;
    if (!OutputPendingLiveConversion(&shown) ||
        !shown.output().has_preedit()) {
      // No converted text before it can stay: the reading as typed stays
      // until the check ends, as newly typed kana do.
      shown.Clear();
      OutputComposition(&shown);
      if (shown.output().has_preedit()) {
        RestorePreeditSegmentKeysForSymbolStyle(
            live_conversion_preedit, shown.mutable_output()->mutable_preedit());
      }
    }
    if (shown.output().has_preedit()) {
      held.emplace();
      held->preedit = shown.output().preedit();
      held->presentation = pending_live_conversion_presentation_;
      held->key = live_conversion_key_;
      held->raw_preedit = live_conversion_preedit_;
      held->value = live_conversion_value_;
      held->preedit_output = live_conversion_preedit_output_;
    }
  }

  const commands::Input live_conversion_suggestion_input = command->input();
  const bool should_hold_pending_roman_suggestion = held_suggestion != nullptr;

  // Keep ZIP lookup enabled during live conversion, while keeping the
  // numeric literal first. Space can then navigate the SAME candidate set.
  const ConversionPreferences live_preferences = LiveConversionPreferences();
  // Use the same client context as ordinary conversion.  The compatibility
  // ConvertWithPreferences wrapper supplies an empty Context, which discards
  // preceding_text needed by the contextual particle reranker in live mode.
  if (!context_->mutable_converter()->Convert(
          context_->composer(), context_->client_context(),
          live_preferences)) {
    if (ShouldKeepPendingLiveConversionForTransientSokuon(live_conversion_key) &&
        OutputPendingLiveConversion(command)) {
      ClearZenzLiveCorrectionState();
      return true;
    }

    pending_live_conversion_presentation_.reset();
    OutputComposition(command);
    return true;
  }

  // Live conversion is a temporary view of the same ongoing composition.
  // SetSessionState(CONVERSION) also calls Composer::ResetInputMode(), which
  // marks the next key as a new input. That separates a pending roman suffix
  // from a following symbol without its own table rule (e.g. n + ')'), even
  // when the custom table contains a combined rule such as n) -> ん）.
  // Preserve the composer input mode and chunk continuity for further typing.
  context_->set_state(ImeContext::CONVERSION);
  live_conversion_active_ = true;
  shown_not_chosen_ = false;

  // Keep the candidate list visible internally so that the Windows renderer is
  // updated.
  context_->mutable_converter()->SetCandidateListVisible(true);

  Output(command);

  if (command->output().has_preedit()) {
    RestorePreeditSegmentKeysForSymbolStyle(
        live_conversion_preedit,
        command->mutable_output()->mutable_preedit());
  }

  command->mutable_output()->set_live_conversion(true);
  command->mutable_output()->set_live_conversion_pending(false);

  live_conversion_key_ = live_conversion_key;
  live_conversion_preedit_ = live_conversion_preedit;

  if (command->output().has_preedit()) {
    live_conversion_preedit_output_ = command->output().preedit();

    std::string unused_key;
    ExtractPreeditKeyAndValue(command->output().preedit(),
                              &unused_key,
                              &live_conversion_value_);
  } else {
    live_conversion_preedit_output_.Clear();
    live_conversion_value_ = context_->composer().GetStringForSubmission();
  }

  pending_live_conversion_presentation_.reset();

  ClearZenzLiveCorrectionState();

  // Passive suggestion belongs to the current composer query.
  const bool should_suppress_shifted_ascii_suggestion =
      ShouldSuppressShiftedAsciiAutoSuggestion(context_->GetConfig(),
                                               context_->composer());

  live_conversion_holds_passive_suggestion_ = false;

  if (should_suppress_shifted_ascii_suggestion) {
    live_conversion_suggestion_candidate_window_.Clear();
    live_conversion_suggestion_context_.reset();
    command->mutable_output()->clear_candidate_window();
  } else if (should_hold_pending_roman_suggestion) {
    PassiveSuggestionSnapshot fallback_snapshot;
    PassiveSuggestionSnapshot* snapshot = held_suggestion;

    if ((snapshot == nullptr || snapshot->context == nullptr) &&
        IsPassiveLiveSuggestionCandidateWindow(
            live_conversion_suggestion_candidate_window_) &&
        live_conversion_suggestion_context_ != nullptr) {
      fallback_snapshot.candidate_window =
          std::move(live_conversion_suggestion_candidate_window_);
      fallback_snapshot.context =
          std::move(live_conversion_suggestion_context_);
      snapshot = &fallback_snapshot;
    }

    live_conversion_suggestion_candidate_window_.Clear();
    live_conversion_suggestion_context_.reset();

    if (snapshot != nullptr &&
        AttachPassiveSuggestionSnapshot(
            live_conversion_suggestion_input, snapshot,
            command->mutable_output())) {
      live_conversion_suggestion_candidate_window_ =
          snapshot->candidate_window;
      live_conversion_suggestion_context_ =
          std::move(snapshot->context);
      live_conversion_holds_passive_suggestion_ = true;
    } else {
      command->mutable_output()->clear_candidate_window();
    }
  } else {
    AttachLiveConversionSuggestionCandidateWindow(
        live_conversion_suggestion_input, command->mutable_output());
  }

  if (deleting) {
    if (held.has_value()) {
      // Mozc's text of the shorter reading is not shown, nor checked.
      commands::Output* output = command->mutable_output();
      *output->mutable_preedit() = held->preedit;
      output->set_live_conversion_pending(true);
      held->since = Clock::GetAbslTime();
      held_live_conversion_display_ = std::move(held);
      ZenzDebugOutput("[zenz] live text held for deletion");
    }
    return true;
  }
  if (MaybeScheduleZenzLiveCorrection(command) && held.has_value()) {
    // Mozc's text is not shown before Zenz has checked it.
    commands::Output* output = command->mutable_output();
    *output->mutable_preedit() = held->preedit;
    output->set_live_conversion_pending(true);
    held->since = Clock::GetAbslTime();
    held_live_conversion_display_ = std::move(held);
    ZenzDebugOutput("[zenz] live text held");
  }
  return true;
}

void Session::RestoreHeldLiveConversionDisplay() {
  if (!held_live_conversion_display_.has_value()) {
    return;
  }
  HeldLiveConversionDisplay held = std::move(*held_live_conversion_display_);
  held_live_conversion_display_.reset();
  pending_live_conversion_presentation_ = std::move(held.presentation);
  live_conversion_key_ = std::move(held.key);
  live_conversion_preedit_ = std::move(held.raw_preedit);
  live_conversion_value_ = std::move(held.value);
  live_conversion_preedit_output_ = std::move(held.preedit_output);
}

bool Session::OutputPendingLiveConversion(commands::Command* command) const {
  const PendingLiveConversionPresentation* presentation =
      pending_live_conversion_presentation_.has_value()
          ? &*pending_live_conversion_presentation_
          : nullptr;
  return OutputPendingLiveConversionWithPresentation(
      command, presentation, nullptr);
}

bool Session::OutputPendingLiveConversionWithPresentation(
    commands::Command* command,
    const PendingLiveConversionPresentation* presentation,
    PendingLiveConversionPresentation* stable_presentation) const {
  if (stable_presentation != nullptr) {
    *stable_presentation = PendingLiveConversionPresentation();
  }

  const std::string current_key = context_->composer().GetQueryForConversion();
  const std::string raw_preedit = context_->composer().GetStringForPreedit();

  const std::string* stable_key = &live_conversion_key_;
  const std::string* stable_raw_preedit = &live_conversion_preedit_;
  const std::string* stable_value = &live_conversion_value_;
  const commands::Preedit* stable_preedit_output =
      &live_conversion_preedit_output_;
  const std::vector<StablePresentationSpan>* stable_spans = nullptr;
  bool selected_visible_presentation = false;

  // A visible Zenz presentation is synthetic and may later cease to be a
  // textual prefix when the trailing romaji chunk is rewritten in place.  Do
  // not ask the *new* Mozc segmentation to rediscover the old display
  // boundary.  First reuse the leading key/value spans that were already
  // proven by the Mozc result that existed when the visible presentation was
  // captured.  Each span is indivisible: a character-level common prefix is
  // never treated as a reading/value correspondence.
  std::optional<PendingLiveConversionPresentation>
      safe_common_prefix_presentation;

  if (presentation != nullptr) {
    if (StartsWithString(current_key, presentation->key) &&
        StartsWithString(raw_preedit, presentation->raw_preedit)) {
      stable_key = &presentation->key;
      stable_raw_preedit = &presentation->raw_preedit;
      stable_value = &presentation->value;
      stable_preedit_output = &presentation->preedit_output;
      stable_spans = &presentation->stable_spans;
      selected_visible_presentation = true;
    } else if (!presentation->stable_spans.empty()) {
      PendingLiveConversionPresentation prefix;
      std::string prefix_key;
      std::string prefix_raw_preedit;
      std::string prefix_value;

      for (const StablePresentationSpan& span : presentation->stable_spans) {
        const std::string next_key = absl::StrCat(prefix_key, span.key);
        const std::string next_raw_preedit =
            absl::StrCat(prefix_raw_preedit, span.raw_preedit);
        const std::string next_value = absl::StrCat(prefix_value, span.value);

        if (!StartsWithString(presentation->key, next_key) ||
            !StartsWithString(presentation->raw_preedit, next_raw_preedit) ||
            !StartsWithString(presentation->value, next_value) ||
            !StartsWithString(current_key, next_key) ||
            !StartsWithString(raw_preedit, next_raw_preedit)) {
          break;
        }

        prefix_key = next_key;
        prefix_raw_preedit = next_raw_preedit;
        prefix_value = next_value;
        prefix.key = prefix_key;
        prefix.raw_preedit = prefix_raw_preedit;
        prefix.value = prefix_value;
        *prefix.preedit_output.add_segment() = span.preedit_segment;
        prefix.stable_spans.push_back(span);
      }

      if (!prefix.key.empty() && !prefix.raw_preedit.empty() &&
          !prefix.value.empty() && prefix.preedit_output.segment_size() > 0) {
        prefix.preedit_output.set_cursor(Util::CharsLen(prefix.value));
        safe_common_prefix_presentation = std::move(prefix);

        stable_key = &safe_common_prefix_presentation->key;
        stable_raw_preedit =
            &safe_common_prefix_presentation->raw_preedit;
        stable_value = &safe_common_prefix_presentation->value;
        stable_preedit_output =
            &safe_common_prefix_presentation->preedit_output;
        stable_spans = &safe_common_prefix_presentation->stable_spans;
        selected_visible_presentation = true;
      }
    }

    // Older presentations do not necessarily have stable spans yet.  Keep the
    // post-Convert outer-segment salvage as a conservative fallback, but only
    // when no previously proven span survived.  This fallback never splits a
    // converter segment and therefore cannot invent a key/value boundary.
    if (!selected_visible_presentation && !presentation->value.empty() &&
        !live_conversion_key_.empty() && !live_conversion_preedit_.empty() &&
        live_conversion_preedit_output_.segment_size() > 0) {
      PendingLiveConversionPresentation prefix;
      std::string prefix_value;
      std::string prefix_raw_preedit;
      size_t prefix_key_chars = 0;

      const size_t live_key_chars = Util::CharsLen(live_conversion_key_);
      for (int i = 0; i < live_conversion_preedit_output_.segment_size(); ++i) {
        const commands::Preedit::Segment& segment =
            live_conversion_preedit_output_.segment(i);
        if (!segment.has_key() || segment.key().empty() ||
            segment.value().empty()) {
          break;
        }

        const std::string next_value =
            absl::StrCat(prefix_value, segment.value());
        if (!StartsWithString(presentation->value, next_value)) {
          break;
        }

        const std::string next_raw_preedit =
            absl::StrCat(prefix_raw_preedit, segment.key());
        const size_t segment_key_chars = Util::CharsLen(segment.key());
        const size_t next_key_chars = prefix_key_chars + segment_key_chars;
        if (next_key_chars > live_key_chars) {
          break;
        }

        const std::string next_key = std::string(
            Util::Utf8SubString(live_conversion_key_, 0, next_key_chars));

        if (!StartsWithString(live_conversion_preedit_, next_raw_preedit) ||
            !StartsWithString(presentation->key, next_key) ||
            !StartsWithString(presentation->raw_preedit, next_raw_preedit) ||
            !StartsWithString(current_key, next_key) ||
            !StartsWithString(raw_preedit, next_raw_preedit)) {
          break;
        }

        StablePresentationSpan span;
        span.key = std::string(Util::Utf8SubString(
            live_conversion_key_, prefix_key_chars, segment_key_chars));
        span.raw_preedit = segment.key();
        span.value = segment.value();
        span.preedit_segment = segment;

        prefix.key = next_key;
        prefix.raw_preedit = next_raw_preedit;
        prefix.value = next_value;
        *prefix.preedit_output.add_segment() = segment;
        prefix.stable_spans.push_back(std::move(span));

        prefix_value = next_value;
        prefix_raw_preedit = next_raw_preedit;
        prefix_key_chars = next_key_chars;
      }

      if (!prefix.key.empty() && !prefix.raw_preedit.empty() &&
          !prefix.value.empty() && prefix.preedit_output.segment_size() > 0) {
        prefix.preedit_output.set_cursor(Util::CharsLen(prefix.value));
        safe_common_prefix_presentation = std::move(prefix);

        stable_key = &safe_common_prefix_presentation->key;
        stable_raw_preedit =
            &safe_common_prefix_presentation->raw_preedit;
        stable_value = &safe_common_prefix_presentation->value;
        stable_preedit_output =
            &safe_common_prefix_presentation->preedit_output;
        stable_spans = &safe_common_prefix_presentation->stable_spans;
        selected_visible_presentation = true;
      }
    }
  }

  const bool has_stable_live_conversion =
      !stable_key->empty() && !stable_raw_preedit->empty() &&
      !stable_value->empty() && stable_preedit_output->segment_size() > 0;

  // First composition after starting IME has no stable converted prefix yet.
  // In that case, the raw composition is shown.
  if (!has_stable_live_conversion) {
    OutputComposition(command);

    if (command->output().has_preedit()) {
      RestorePreeditSegmentKeysForSymbolStyle(
          raw_preedit, command->mutable_output()->mutable_preedit());
    }

    commands::Output* output = command->mutable_output();
    output->clear_candidate_window();
    output->set_live_conversion(true);
    output->set_live_conversion_pending(true);
    return true;
  }

  // If stable-prefix composition cannot be built safely, do not fall back to
  // raw hiragana. The caller should immediately run live conversion instead.
  if (!StartsWithString(current_key, *stable_key) ||
      !StartsWithString(raw_preedit, *stable_raw_preedit)) {
    return false;
  }

  const std::string suffix_key = current_key.substr(stable_key->size());
  const std::string suffix_value =
      raw_preedit.substr(stable_raw_preedit->size());

  OutputComposition(command);

  commands::Output* output = command->mutable_output();
  output->clear_candidate_window();
  output->set_live_conversion(true);
  output->set_live_conversion_pending(true);

  commands::Preedit* preedit = output->mutable_preedit();
  preedit->Clear();

  // Reuse the exact segment structure and annotations from the presentation
  // that proved this prefix. This avoids flickering between UNDERLINE and
  // HIGHLIGHT display attributes.
  for (int i = 0; i < stable_preedit_output->segment_size(); ++i) {
    *preedit->add_segment() = stable_preedit_output->segment(i);
  }

  if (!suffix_value.empty()) {
    AddPreeditSegmentWithPendingRomanTail(
        suffix_key.empty() ? suffix_value : suffix_key, suffix_value,
        context_->composer().GetPendingRomanDisplayLength(), preedit);
  }

  RestorePreeditSegmentKeysForSymbolStyle(raw_preedit, preedit);

  preedit->set_cursor(Util::CharsLen(*stable_value) +
                      Util::CharsLen(suffix_value));

  if (stable_presentation != nullptr) {
    stable_presentation->key = *stable_key;
    stable_presentation->raw_preedit = *stable_raw_preedit;
    stable_presentation->value = *stable_value;
    stable_presentation->preedit_output = *stable_preedit_output;
    if (stable_spans != nullptr) {
      stable_presentation->stable_spans = *stable_spans;
    } else {
      stable_presentation->stable_spans =
          BuildStablePresentationSpans(*stable_value);
    }
  }

  return true;
}

std::vector<Session::StablePresentationSpan>
Session::BuildStablePresentationSpans(absl::string_view visible_value) const {
  return MergeStablePresentationSpans(visible_value, {});
}

std::vector<Session::StablePresentationSpan>
Session::MergeStablePresentationSpans(
    absl::string_view visible_value,
    const std::vector<StablePresentationSpan>& previous_spans) const {
  std::vector<StablePresentationSpan> spans;
  if (visible_value.empty() || live_conversion_key_.empty() ||
      live_conversion_preedit_.empty() ||
      live_conversion_preedit_output_.segment_size() == 0) {
    return spans;
  }

  std::string prefix_key;
  std::string prefix_raw_preedit;
  std::string prefix_value;
  size_t prefix_key_chars = 0;

  // Keep the longest leading sequence of previously proven spans that still
  // matches both the current reading and the newly visible Zenz value.  The
  // spans are indivisible: if a span changes anywhere, discard that span and
  // everything after it instead of taking a character-level common prefix.
  for (const StablePresentationSpan& span : previous_spans) {
    if (span.key.empty() || span.raw_preedit.empty() || span.value.empty() ||
        !span.preedit_segment.has_key() ||
        span.preedit_segment.key() != span.raw_preedit ||
        span.preedit_segment.value() != span.value) {
      break;
    }

    const std::string next_key = absl::StrCat(prefix_key, span.key);
    const std::string next_raw_preedit =
        absl::StrCat(prefix_raw_preedit, span.raw_preedit);
    const std::string next_value = absl::StrCat(prefix_value, span.value);
    if (!StartsWithString(live_conversion_key_, next_key) ||
        !StartsWithString(live_conversion_preedit_, next_raw_preedit) ||
        !StartsWithString(visible_value, next_value)) {
      break;
    }

    spans.push_back(span);
    prefix_key = next_key;
    prefix_raw_preedit = next_raw_preedit;
    prefix_value = next_value;
    prefix_key_chars += Util::CharsLen(span.key);
  }

  // The latest Mozc result may be more coarsely segmented than the retained
  // spans.  It must never coarsen or replace a still-valid old span.  New Mozc
  // segments are therefore used only to extend the proven prefix when one of
  // their boundaries lands exactly at the end of the retained prefix.
  int extension_begin = 0;
  if (!spans.empty()) {
    std::string mozc_raw_preedit;
    size_t mozc_key_chars = 0;
    bool found_exact_boundary = false;

    for (int i = 0; i < live_conversion_preedit_output_.segment_size(); ++i) {
      const commands::Preedit::Segment& segment =
          live_conversion_preedit_output_.segment(i);
      if (!segment.has_key() || segment.key().empty()) {
        return spans;
      }

      mozc_raw_preedit.append(segment.key());
      mozc_key_chars += Util::CharsLen(segment.key());
      if (mozc_key_chars > prefix_key_chars ||
          mozc_raw_preedit.size() > prefix_raw_preedit.size()) {
        return spans;
      }

      if (mozc_key_chars == prefix_key_chars &&
          mozc_raw_preedit == prefix_raw_preedit) {
        const std::string mozc_key = std::string(
            Util::Utf8SubString(live_conversion_key_, 0, mozc_key_chars));
        if (mozc_key != prefix_key) {
          return spans;
        }
        extension_begin = i + 1;
        found_exact_boundary = true;
        break;
      }
    }

    if (!found_exact_boundary) {
      return spans;
    }
  }

  const size_t live_key_chars = Util::CharsLen(live_conversion_key_);
  for (int i = extension_begin;
       i < live_conversion_preedit_output_.segment_size(); ++i) {
    const commands::Preedit::Segment& segment =
        live_conversion_preedit_output_.segment(i);
    if (!segment.has_key() || segment.key().empty() ||
        segment.value().empty()) {
      break;
    }

    const size_t segment_key_chars = Util::CharsLen(segment.key());
    const size_t next_key_chars = prefix_key_chars + segment_key_chars;
    const std::string next_raw_preedit =
        absl::StrCat(prefix_raw_preedit, segment.key());
    const std::string next_value =
        absl::StrCat(prefix_value, segment.value());
    if (next_key_chars > live_key_chars ||
        !StartsWithString(live_conversion_preedit_, next_raw_preedit) ||
        !StartsWithString(visible_value, next_value)) {
      break;
    }

    const std::string next_key = std::string(
        Util::Utf8SubString(live_conversion_key_, 0, next_key_chars));
    if (!StartsWithString(live_conversion_key_, next_key)) {
      break;
    }

    StablePresentationSpan span;
    span.key = std::string(Util::Utf8SubString(
        live_conversion_key_, prefix_key_chars, segment_key_chars));
    span.raw_preedit = segment.key();
    span.value = segment.value();
    span.preedit_segment = segment;
    spans.push_back(std::move(span));

    prefix_key = next_key;
    prefix_raw_preedit = next_raw_preedit;
    prefix_value = next_value;
    prefix_key_chars = next_key_chars;
  }

  return spans;
}

std::optional<Session::PendingLiveConversionPresentation>
Session::CapturePendingLiveConversionPresentationForContinuedInput() const {
  PendingLiveConversionPresentation presentation;

  // GetQueryForPrediction() trims trailing alphabet characters.  If it differs
  // from the conversion query, the tail is still a transient romaji fragment
  // such as the "s" in "さすがでs".  Do not promote that transient display to
  // a new stable basis: the next key may rewrite it in place ("s" + "u" ->
  // "す").
  const std::string current_key = context_->composer().GetQueryForConversion();
  const std::string current_raw_preedit =
      context_->composer().GetStringForPreedit();
  const bool has_transient_trailing_alphabet =
      context_->composer().GetQueryForPrediction() != current_key;

  if (has_transient_trailing_alphabet &&
      pending_live_conversion_presentation_.has_value()) {
    const PendingLiveConversionPresentation& stable =
        *pending_live_conversion_presentation_;
    if (StartsWithString(current_key, stable.key) &&
        StartsWithString(current_raw_preedit, stable.raw_preedit)) {
      return stable;
    }
  }

  if (HasVisibleZenzLiveCorrection()) {
    presentation.key = context_->composer().GetQueryForConversion();
    presentation.raw_preedit = context_->composer().GetStringForPreedit();
    presentation.value = zenz_live_value_;
    presentation.preedit_output = zenz_live_preedit_output_;
    presentation.stable_spans = MergeStablePresentationSpans(
        presentation.value, zenz_live_stable_spans_);
    if (!presentation.key.empty() && !presentation.raw_preedit.empty() &&
        !presentation.value.empty() &&
        presentation.preedit_output.segment_size() > 0) {
      return presentation;
    }
  }

  if (pending_live_conversion_presentation_.has_value()) {
    return pending_live_conversion_presentation_;
  }

  return std::nullopt;
}

std::optional<Session::PendingLiveConversionPresentation>
Session::CaptureShownLiveConversionPresentationForEditing(
    const bool without_zenz) const {
  if (!without_zenz && !context_->GetConfig().use_zenz_live_correction()) {
    return std::nullopt;
  }
  // Mozc's own text is shown (live conversion ran, Zenz changed nothing
  // shown): its segments are the words to keep. An earlier presentation kept
  // for pending romaji is not what is on the screen then.
  if (!live_conversion_active_ || HasVisibleZenzLiveCorrection() ||
      live_conversion_key_.empty() || live_conversion_value_.empty() ||
      live_conversion_preedit_output_.segment_size() == 0) {
    return CapturePendingLiveConversionPresentationForContinuedInput();
  }
  std::optional<PendingLiveConversionPresentation> shown;
  shown.emplace();
  shown->key = live_conversion_key_;
  shown->raw_preedit = live_conversion_preedit_;
  shown->value = live_conversion_value_;
  shown->preedit_output = live_conversion_preedit_output_;
  shown->stable_spans = BuildStablePresentationSpans(live_conversion_value_);
  return shown;
}

bool Session::MaybeScheduleLiveConversion(
    commands::Command* command,
    PassiveSuggestionSnapshot* held_suggestion) {
  if (!context_->GetConfig().use_live_conversion()) {
    return false;
  }

  if (context_->state() != ImeContext::COMPOSITION) {
    return false;
  }

  if (context_->composer().GetInputFieldType() == commands::Context::PASSWORD) {
    return false;
  }

  const transliteration::TransliterationType input_mode =
      context_->composer().GetInputMode();
  if (input_mode == transliteration::HALF_ASCII ||
      input_mode == transliteration::FULL_ASCII) {
    return false;
  }

  const size_t length = context_->composer().GetLength();
  const std::string key = context_->composer().GetQueryForConversion();

  const bool should_skip_live_conversion =
      ShouldSkipLiveConversionForCompositionKey(
          key,
          GetLiveConversionMinKeyLength(context_->GetConfig()));
  const bool cursor_at_end = length == context_->composer().GetCursor();

  if (should_skip_live_conversion || !cursor_at_end) {
    CancelPendingZenzLiveCorrection();
    return false;
  }

  // Live conversion runs at once after each key.
  return MaybeStartLiveConversionInternal(command, held_suggestion);
}

bool Session::OutputShownLiveConversion(commands::Command* command) {
  command->mutable_output()->set_consumed(true);

  // Synthetic Zenz preedit is not the converter's PopOutput. Re-emitting
  // ordinary conversion here would visually undo a newer manual correction.
  if (HasVisibleZenzLiveCorrection()) {
    return OutputZenzLiveCorrection(zenz_live_value_, command);
  }
  if ((pending_zenz_live_.pending || IsLiveDisplayHeldForDeletion()) &&
      live_conversion_active_ &&
      context_->state() == ImeContext::CONVERSION) {
    return OutputCurrentLiveConversionWithZenzPending(command);
  }

  // Never return an empty Output. In TSF, an empty consumed Output may clear
  // the visible composition even though the server-side composer still has
  // text.
  if (live_conversion_active_ && context_->state() == ImeContext::CONVERSION) {
    Output(command);

    if (command->output().has_preedit()) {
      RestorePreeditSegmentKeysForSymbolStyle(
          live_conversion_preedit_.empty()
              ? live_conversion_key_
              : live_conversion_preedit_,
          command->mutable_output()->mutable_preedit());
    }

    command->mutable_output()->set_live_conversion(true);
    command->mutable_output()->set_live_conversion_pending(false);
    AttachCachedLiveConversionSuggestionCandidateWindow(
        command->mutable_output());
    return true;
  }

  OutputFromState(command);
  return true;
}

bool Session::HasVisibleZenzLiveCorrection() const {
  if (zenz_live_visible_generation_ == 0 ||
      zenz_live_key_.empty() ||
      zenz_live_value_.empty() ||
      zenz_live_mozc_value_.empty()) {
    return false;
  }

  if (!live_conversion_active_) {
    return false;
  }

  if (context_->state() != ImeContext::CONVERSION) {
    return false;
  }

  if (live_conversion_key_ != zenz_live_key_) {
    return false;
  }

  if (live_conversion_value_ != zenz_live_mozc_value_) {
    return false;
  }

  return true;
}

bool Session::SetPendingDirectCommitLearning(
    absl::string_view key,
    absl::string_view value,
    absl::string_view reason) {
  if (key.empty() || value.empty()) {
    return false;
  }

  if (context_->client_context().is_private_input()) {
    return false;
  }

  if (context_->composer().GetInputFieldType() ==
      commands::Context::PASSWORD) {
    return false;
  }

  pending_direct_commit_learning_.pending = true;
  pending_direct_commit_learning_.key = std::string(key);
  pending_direct_commit_learning_.value = std::string(value);
  pending_direct_commit_learning_.reason = std::string(reason);

  // Keep a snapshot of the converter state immediately after the normal
  // conversion commit.  The current converter will be reset later by
  // CommitStringDirectly(), so delayed cancellation must use this snapshot to
  // revert the original rich Mozc learning.
  pending_direct_commit_learning_.revert_context =
      std::make_unique<ImeContext>(*context_);

  ZenzDebugOutput(absl::StrCat(
      "[direct-commit-learning] pending delayed revert reason=", reason,
      " ", ZenzRedactedTextStats("key",
                                 pending_direct_commit_learning_.key),
      " ", ZenzRedactedTextStats("value",
                                 pending_direct_commit_learning_.value)));

  return true;
}

bool Session::SetPendingDirectCommitLearningFromCommittedResult(
    const commands::Command& command,
    absl::string_view reason) {
  if (!command.output().has_result()) {
    return false;
  }

  const commands::Result& result = command.output().result();
  return SetPendingDirectCommitLearning(result.key(), result.value(), reason);
}

void Session::ConfirmPendingDirectCommitLearning(absl::string_view reason) {
  if (!pending_direct_commit_learning_.pending) {
    return;
  }

  // The current converter may already have been Reset() by a direct commit.
  // Finalize the saved commit's revert state without undoing its learning.
  if (pending_direct_commit_learning_.revert_context != nullptr) {
    pending_direct_commit_learning_.revert_context
        ->mutable_converter()
        ->ConfirmLastCommitLearning();
  }

  ZenzDebugOutput(absl::StrCat(
      "[direct-commit-learning] confirm reason=", reason,
      " original_reason=", pending_direct_commit_learning_.reason,
      " ", ZenzRedactedTextStats("key",
                                 pending_direct_commit_learning_.key),
      " ", ZenzRedactedTextStats("value",
                                 pending_direct_commit_learning_.value)));

  pending_direct_commit_learning_ = PendingDirectCommitLearning();
}

void Session::DiscardPendingDirectCommitLearning(absl::string_view reason,
                                                 bool force_rollback) {
  if (!pending_direct_commit_learning_.pending) {
    return;
  }

  if (!force_rollback &&
      context_->GetConfig().preserve_learning_on_commit_undo()) {
    ConfirmPendingDirectCommitLearning(reason);
    return;
  }

  if (pending_direct_commit_learning_.revert_context != nullptr) {
    pending_direct_commit_learning_.revert_context
        ->mutable_converter()
        ->Revert();
  }

  ZenzDebugOutput(absl::StrCat(
      "[direct-commit-learning] discard and revert reason=", reason,
      " original_reason=", pending_direct_commit_learning_.reason,
      " ", ZenzRedactedTextStats("key",
                                 pending_direct_commit_learning_.key),
      " ", ZenzRedactedTextStats("value",
                                 pending_direct_commit_learning_.value)));

  pending_direct_commit_learning_ = PendingDirectCommitLearning();
}

void Session::HandlePendingDirectCommitLearningForKeyEvent(
    const commands::KeyEvent& key) {
  if (!pending_direct_commit_learning_.pending) {
    return;
  }

  // Called after command dispatch has selected InsertCharacter.  The raw key
  // could be Backspace/Escape in a custom mapping: its physical identity must
  // never turn an insertion action into a learning rollback.
  if (IsPureModifierKeyEvent(key)) {
    return;
  }

  ConfirmPendingDirectCommitLearning("next_real_key_after_direct_commit");
}

void Session::HandlePendingDirectCommitLearningForSessionCommand(
    commands::SessionCommand::CommandType type) {
  if (!pending_direct_commit_learning_.pending) {
    return;
  }

  switch (type) {
    case commands::SessionCommand::REVERT:
      // UNDO is handled by Undo() after validating text restoration support.
      DiscardPendingDirectCommitLearning(
          "session_command_discard_after_direct_commit");
      break;
    case commands::SessionCommand::RESET_CONTEXT:
      // Context loss commonly follows a committed search/form submission. It
      // closes the rollback window; it is not evidence that the commit was
      // undone.
      ConfirmPendingDirectCommitLearning(
          "session_command_reset_context_after_direct_commit");
      break;
    default:
      break;
  }
}

void Session::CancelPendingZenzLiveCorrection() {
  ++zenz_live_generation_;
  pending_zenz_live_ = PendingZenzLiveCorrection();

  if (zenz_live_corrector_ != nullptr) {
    zenz_live_corrector_->CancelPending();
  }
}

void Session::ClearZenzLiveCorrectionState() {
  if (pending_zenz_live_.pending) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] dropped generation=", pending_zenz_live_.generation,
        " verifies=",
        pending_zenz_live_.verify_fixer
            ? pending_zenz_live_.verify_fixer->verifies()
            : 0));
  }
  ++zenz_live_generation_;
  pending_zenz_live_ = PendingZenzLiveCorrection();

  if (zenz_live_corrector_ != nullptr) {
    zenz_live_corrector_->CancelPending();
  }

  zenz_live_visible_generation_ = 0;
  zenz_fix_kept_by_convert_next_ = 0;
  zenz_live_key_.clear();
  zenz_live_display_key_.clear();
  zenz_live_value_.clear();
  zenz_live_mozc_value_.clear();
  zenz_live_changes_.clear();
  zenz_live_preedit_output_.Clear();
  zenz_live_reading_corrections_.clear();
  zenz_live_reading_correction_offsets_.clear();
  zenz_live_stable_spans_.clear();
  // Nothing is held for a check that is gone.
  held_live_conversion_display_.reset();
}

bool Session::MaybeScheduleZenzLiveCorrection(commands::Command* command) {
  const config::Config& config = context_->GetConfig();

  if (!config.use_zenz_live_correction() || !config.use_live_conversion()) {
    return false;
  }

  if (!live_conversion_active_) {
    return false;
  }

  if (context_->state() != ImeContext::CONVERSION) {
    return false;
  }

  if (!IsZenzAllowedForInput()) {
    return false;
  }

  if (live_conversion_key_.empty() || live_conversion_value_.empty()) {
    return false;
  }

  if (IsZenzVerifyUnsupported()) {
    SetZenzNotSentReason("zenz_verify_unsupported", command);
    return false;
  }

  const ZenzTextPrivacyDecision key_privacy =
      EvaluateZenzLiveKeyPrivacy(live_conversion_key_, kMaxZenzVerifyKeyChars);
  if (!key_privacy.allow) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] skip key_privacy reason=",
        key_privacy.reason,
        " ",
        ZenzRedactedTextStats("key", live_conversion_key_)));
    SetZenzNotSentReason(
        absl::StrCat("skipped_key_privacy_", key_privacy.reason), command);
    return false;
  }

  const ZenzTextPrivacyDecision mozc_value_privacy =
      EvaluateZenzLiveValuePrivacy(live_conversion_value_,
                                   kMaxZenzVerifyValueChars);
  if (!mozc_value_privacy.allow) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] skip mozc_value_privacy reason=",
        mozc_value_privacy.reason,
        " ",
        ZenzRedactedTextStats("value", live_conversion_value_)));
    SetZenzNotSentReason(absl::StrCat("skipped_mozc_value_privacy_",
                                      mozc_value_privacy.reason),
                         command);
    return false;
  }

  if (Util::CharsLen(live_conversion_key_) <
      GetZenzLiveCorrectionMinKeyLength(config)) {
    return false;
  }

  // A visible typing/spelling correction must survive Zenz. If its position
  // cannot be proven, keep the Mozc result rather than risk rewriting it.
  std::optional<std::vector<ReadingCorrectionSpan>> reading_corrections =
      ExtractReadingCorrectionSpans(live_conversion_preedit_output_,
                                    live_conversion_key_,
                                    live_conversion_value_);
  if (!reading_corrections.has_value()) {
    ZenzDebugOutput(
        absl::StrCat("[zenz] skip reading_correction_unaligned ",
                     ZenzRedactedTextStats("key", live_conversion_key_)));
    SetZenzNotSentReason("skipped_reading_correction_unaligned", command);
    return false;
  }
  // Zenz reads the corrected reading, e.g. ふんいき for a typed ふいんき.
  const std::string corrected_key =
      ApplyReadingCorrections(live_conversion_key_, *reading_corrections);

  // Where the client does not say what precedes the cursor, Zenz reads what
  // Mozc itself committed there, as Mozc's own conversion does.
  const std::string committed_before = context_->converter().GetHistoryValue();
  const ZenzAssembledContext assembled_context =
      zenz_context_assembler_.Assemble(
          GetZenzPrecedingText(context_->client_context(), committed_before),
          GetZenzLiveCorrectionLeftContextLength(config));

  const std::string& left_context_for_prompt =
      assembled_context.prompt_context;

  ZenzPromptOptions prompt_options;
  prompt_options.left_context = left_context_for_prompt;
  prompt_options.profile = config.zenz_live_correction_profile();
  prompt_options.topic = config.zenz_live_correction_topic();
  prompt_options.style = config.zenz_live_correction_style();
  prompt_options.settings = config.zenz_live_correction_settings();

  ++zenz_live_generation_;

  pending_zenz_live_.generation = zenz_live_generation_;
  pending_zenz_live_.key = live_conversion_key_;
  pending_zenz_live_.left_context = left_context_for_prompt;
  pending_zenz_live_.context_class = assembled_context.context_class;
  pending_zenz_live_.mozc_value = live_conversion_value_;
  pending_zenz_live_.symbol_style_source =
      live_conversion_preedit_.empty() ? live_conversion_key_
                                       : live_conversion_preedit_;
  // The check reads the reading of Mozc's own text.
  pending_zenz_live_.prompt =
      ZenzPromptBuilder().Build(corrected_key, prompt_options);
  pending_zenz_live_.reading_corrections = std::move(*reading_corrections);
  pending_zenz_live_.issued_at = Clock::GetAbslTime();
  pending_zenz_live_.pending = true;
  pending_zenz_live_.submitted = false;
  // A new text is being checked: what was turned down was another text.
  zenz_rejection_reverted_.reset();
  pending_zenz_live_.poll_count = 0;
  pending_zenz_live_.keep_kanji_words =
      Util::CharsLen(live_conversion_key_) <= kZenzConfidenceShortKeyChars &&
      left_context_for_prompt.empty();
  pending_zenz_live_.verify_fixer.reset();
  pending_zenz_live_.preferences = LiveConversionPreferences();
  pending_zenz_live_.user_words.clear();
  pending_zenz_live_.user_word_places.clear();
  pending_zenz_live_.space = false;

  ZenzDebugOutput(absl::StrCat(
      "[zenz] scheduled ",
      ZenzRedactedTextStats("key", live_conversion_key_),
      " ", ZenzRedactedTextStats("mozc_value", live_conversion_value_),
      " context_class=", assembled_context.context_class,
      " context_allowed=", ZenzBool(assembled_context.allowed_for_prompt),
      " context_reason=", assembled_context.reason));

  AttachZenzLiveCorrectionStartCallback(command);
  command->mutable_output()->set_zenz_live_correction_pending(true);
  return true;
}

void Session::AttachZenzLiveCorrectionStartCallback(
    commands::Command* command) const {
  commands::Output::Callback* callback =
      command->mutable_output()->mutable_callback();
  commands::SessionCommand* session_command =
      callback->mutable_session_command();

  session_command->set_type(
      commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION);
  session_command->set_live_conversion_generation(
      pending_zenz_live_.generation);
  session_command->set_live_conversion_key(pending_zenz_live_.key);

  uint32_t delay_msec = kZenzLiveCorrectionDelayMsec;
#if defined(TITIQ_VERIFY_INSTANCE)
  // Checker builds only: another wait, to measure it.
  if (const char* const value = std::getenv("TITIQ_VERIFY_ZENZ_DELAY_MSEC");
      value != nullptr && value[0] >= '0' && value[0] <= '9') {
    delay_msec = static_cast<uint32_t>(std::strtoul(value, nullptr, 10));
  }
#endif  // TITIQ_VERIFY_INSTANCE
  ZenzDebugOutput(absl::StrCat("[zenz] scheduled delay_msec=", delay_msec,
                               " generation=", pending_zenz_live_.generation));
  callback->set_delay_millisec(delay_msec);
}

void Session::AttachZenzLiveCorrectionPollCallback(
    commands::Command* command) const {
  commands::Output::Callback* callback =
      command->mutable_output()->mutable_callback();
  commands::SessionCommand* session_command =
      callback->mutable_session_command();

  session_command->set_type(
      commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION);
  session_command->set_live_conversion_generation(
      pending_zenz_live_.generation);
  session_command->set_live_conversion_key(pending_zenz_live_.key);

  callback->set_delay_millisec(kDefaultZenzLiveCorrectionPollMsec);
}

bool Session::IsCurrentZenzLiveCorrectionCallback(
    const commands::Command& command) const {
  if (!pending_zenz_live_.pending) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] stale reason=no_pending_zenz",
        " ", ZenzRedactedTextStats("live_key", live_conversion_key_),
        " ", ZenzRedactedTextStats("live_value", live_conversion_value_),
        " ", ZenzRedactedTextStats("zenz_key", zenz_live_key_),
        " ", ZenzRedactedTextStats("zenz_value", zenz_live_value_),
        " state=", static_cast<int>(context_->state())));
    return false;
  }

  if (!command.input().has_command()) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] stale reason=no_input_command"
        " pending_gen=", pending_zenz_live_.generation,
        " ", ZenzRedactedTextStats("pending_key", pending_zenz_live_.key),
        " ", ZenzRedactedTextStats("live_key", live_conversion_key_),
        " ", ZenzRedactedTextStats("live_value", live_conversion_value_),
        " context_class=", pending_zenz_live_.context_class,
        " state=", static_cast<int>(context_->state())));
    return false;
  }

  const commands::SessionCommand& session_command = command.input().command();

  if (!session_command.has_live_conversion_generation() ||
      session_command.live_conversion_generation() !=
          pending_zenz_live_.generation) {
    const std::string callback_gen =
        session_command.has_live_conversion_generation()
            ? absl::StrCat(session_command.live_conversion_generation())
            : "(none)";
    const std::string callback_key =
        session_command.has_live_conversion_key()
            ? session_command.live_conversion_key()
            : std::string();

    ZenzDebugOutput(absl::StrCat(
        "[zenz] stale reason=generation_mismatch"
        " callback_gen=", callback_gen,
        " pending_gen=", pending_zenz_live_.generation,
        " ", ZenzRedactedTextStats("callback_key", callback_key),
        " ", ZenzRedactedTextStats("pending_key", pending_zenz_live_.key),
        " ", ZenzRedactedTextStats("live_key", live_conversion_key_),
        " ", ZenzRedactedTextStats("live_value", live_conversion_value_),
        " ", ZenzRedactedTextStats("pending_value",
                                    pending_zenz_live_.mozc_value),
        " context_class=", pending_zenz_live_.context_class,
        " state=", static_cast<int>(context_->state())));
    return false;
  }

  if (!session_command.has_live_conversion_key() ||
      session_command.live_conversion_key() != pending_zenz_live_.key) {
    const std::string callback_key =
        session_command.has_live_conversion_key()
            ? session_command.live_conversion_key()
            : std::string();

    ZenzDebugOutput(absl::StrCat(
        "[zenz] stale reason=callback_key_mismatch"
        " ", ZenzRedactedTextStats("callback_key", callback_key),
        " ", ZenzRedactedTextStats("pending_key", pending_zenz_live_.key),
        " pending_gen=", pending_zenz_live_.generation,
        " ", ZenzRedactedTextStats("live_key", live_conversion_key_),
        " ", ZenzRedactedTextStats("live_value", live_conversion_value_),
        " ", ZenzRedactedTextStats("pending_value",
                                    pending_zenz_live_.mozc_value),
        " context_class=", pending_zenz_live_.context_class,
        " state=", static_cast<int>(context_->state())));
    return false;
  }

  if (pending_zenz_live_.space) {
    // Space waits in the composition that was converted.
    return context_->state() == ImeContext::COMPOSITION &&
           context_->composer().GetQueryForConversion() ==
               pending_zenz_live_.key;
  }

  if (context_->state() != ImeContext::CONVERSION) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] stale reason=state_not_conversion"
        " state=", static_cast<int>(context_->state()),
        " pending_gen=", pending_zenz_live_.generation,
        " ", ZenzRedactedTextStats("pending_key", pending_zenz_live_.key),
        " ", ZenzRedactedTextStats("live_key", live_conversion_key_),
        " ", ZenzRedactedTextStats("live_value", live_conversion_value_),
        " ", ZenzRedactedTextStats("pending_value",
                                    pending_zenz_live_.mozc_value),
        " context_class=", pending_zenz_live_.context_class));
    return false;
  }

  if (!live_conversion_active_) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] stale reason=live_conversion_not_active"
        " pending_gen=", pending_zenz_live_.generation,
        " ", ZenzRedactedTextStats("pending_key", pending_zenz_live_.key),
        " ", ZenzRedactedTextStats("live_key", live_conversion_key_),
        " ", ZenzRedactedTextStats("live_value", live_conversion_value_),
        " ", ZenzRedactedTextStats("pending_value",
                                    pending_zenz_live_.mozc_value),
        " context_class=", pending_zenz_live_.context_class,
        " state=", static_cast<int>(context_->state())));
    return false;
  }

  if (live_conversion_key_ != pending_zenz_live_.key) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] stale reason=live_key_mismatch",
        " pending_gen=", pending_zenz_live_.generation,
        " ", ZenzRedactedTextStats("live_key", live_conversion_key_),
        " ", ZenzRedactedTextStats("pending_key", pending_zenz_live_.key),
        " ", ZenzRedactedTextStats("live_value", live_conversion_value_),
        " ", ZenzRedactedTextStats("pending_value",
                                    pending_zenz_live_.mozc_value),
        " context_class=", pending_zenz_live_.context_class,
        " state=", static_cast<int>(context_->state())));
    return false;
  }

  if (live_conversion_value_ != pending_zenz_live_.mozc_value) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] stale reason=live_value_mismatch"
        " ", ZenzRedactedTextStats("live_key", live_conversion_key_),
        " ", ZenzRedactedTextStats("pending_key", pending_zenz_live_.key),
        " pending_gen=", pending_zenz_live_.generation,
        " ", ZenzRedactedTextStats("live_value", live_conversion_value_),
        " ", ZenzRedactedTextStats("pending_value",
                                    pending_zenz_live_.mozc_value),
        " context_class=", pending_zenz_live_.context_class,
        " state=", static_cast<int>(context_->state())));
    return false;
  }

  return true;
}

bool Session::OutputCurrentLiveConversionWithZenzPending(
    commands::Command* command) {
  command->mutable_output()->set_consumed(true);

  if (held_live_conversion_display_.has_value() && live_conversion_active_ &&
      context_->state() == ImeContext::CONVERSION) {
    Output(command);
    commands::Output* output = command->mutable_output();
    *output->mutable_preedit() = held_live_conversion_display_->preedit;
    output->set_live_conversion(true);
    output->set_live_conversion_pending(true);
    // Held for deletion, nothing is checked.
    output->set_zenz_live_correction_pending(pending_zenz_live_.pending);
    AttachCachedLiveConversionSuggestionCandidateWindow(output);
    return true;
  }

  if (live_conversion_active_ && context_->state() == ImeContext::CONVERSION) {
    Output(command);

    if (command->output().has_preedit()) {
      RestorePreeditSegmentKeysForSymbolStyle(
          live_conversion_preedit_.empty()
              ? live_conversion_key_
              : live_conversion_preedit_,
          command->mutable_output()->mutable_preedit());
    }

    commands::Output* output = command->mutable_output();
    output->set_live_conversion(true);
    output->set_live_conversion_pending(false);
    output->set_zenz_live_correction_pending(true);
    AttachCachedLiveConversionSuggestionCandidateWindow(output);
    return true;
  }

  OutputFromState(command);
  return true;
}

bool Session::OutputCurrentLiveConversionAfterZenzStop(
    commands::Command* command,
    absl::string_view debug) {
  command->mutable_output()->set_consumed(true);
  // Mozc's text is shown now: it stands.
  held_live_conversion_display_.reset();

  if (live_conversion_active_ && context_->state() == ImeContext::CONVERSION) {
    Output(command);

    if (command->output().has_preedit()) {
      RestorePreeditSegmentKeysForSymbolStyle(
          live_conversion_preedit_.empty()
              ? live_conversion_key_
              : live_conversion_preedit_,
          command->mutable_output()->mutable_preedit());
    }

    commands::Output* output = command->mutable_output();
    output->set_live_conversion(true);
    output->set_live_conversion_pending(false);
    output->set_zenz_live_correction_pending(false);
    if (!debug.empty()) {
      output->set_zenz_live_correction_debug(std::string(debug));
    }
    AttachCachedLiveConversionSuggestionCandidateWindow(output);
    return true;
  }

  OutputFromState(command);
  if (!debug.empty()) {
    command->mutable_output()->set_zenz_live_correction_debug(
        std::string(debug));
  }
  return true;
}

bool Session::IsZenzVerifyUnsupported() {
  if (!zenz_verify_unsupported_) {
    return false;
  }
  if (zenz_live_corrector_ != nullptr &&
      zenz_live_corrector_->RefusesVerify()) {
    return true;
  }
  // The scorer that refused was replaced: the new one is asked (the client
  // has forgotten the refusal too).
  zenz_verify_unsupported_ = false;
  return false;
}

ZenzLiveCorrector* Session::EnsureZenzLiveCorrector() {
  if (zenz_live_corrector_ == nullptr) {
    zenz_live_corrector_ =
        std::make_unique<ZenzLiveCorrector>(CreateZenzClient());
  }
  return zenz_live_corrector_.get();
}

void Session::UpdateZenzRejections(const commands::Command& command) {
  const std::vector<engine::ZenzSegment> selected =
      std::move(zenz_commit_segments_);
  zenz_commit_segments_.clear();
  // The Undo entry of this operation's commit, if it pushed one.
  UndoEntry* const undo_entry =
      zenz_undo_entry_pushed_ && HasUndoContext() ? &undo_contexts_.back()
                                                  : nullptr;
  zenz_undo_entry_pushed_ = false;
  if (!command.output().has_result()) {
    if (context_->state() == ImeContext::PRECOMPOSITION) {
      // The text was dropped, not committed.
      zenz_rejection_reverted_.reset();
      zenz_rejection_withheld_.clear();
    } else if (context_->state() == ImeContext::COMPOSITION) {
      // Back to the reading (Escape): Mozc's text is no longer shown, and
      // committing the reading does not turn the fix down.
      zenz_rejection_reverted_.reset();
    }
    return;
  }
  const std::string& committed = command.output().result().value();
  // The segments committed: the first of those selected that make up the
  // committed text (all of them, or the first ones of a partial commit).
  size_t committed_key_size = 0;
  const std::vector<engine::ZenzSegment> segments =
      ZenzCommittedSegments(selected, committed, &committed_key_size);
  // Whether `candidate` is decided by this commit, and if so, of its changes
  // those whose `mozc_side` (Mozc's text, or Zenz's) was committed.
  const auto committed_changes = [&](const ZenzRejectionCandidate& candidate,
                                     const bool mozc_side) {
    std::vector<engine::ZenzChange> changes;
    for (const engine::ZenzPlacedChange& placed : candidate.changes) {
      const std::string& surface =
          mozc_side ? placed.change.mozc : placed.change.zenz;
      const std::string& other =
          mozc_side ? placed.change.zenz : placed.change.mozc;
      if (candidate.value == committed ||
          engine::ZenzSegmentsShow(segments, placed, surface, other)) {
        changes.push_back(placed.change);
      }
    }
    return changes;
  };
  // What this commit does to the store, for its Undo.
  std::vector<engine::ZenzChange> added;
  std::vector<engine::ZenzChange> removed;
  uint64_t generation = 0;
  // Read in private input, but written only from input that may be recorded.
  if (CanWriteZenzMemory()) {
    engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
    // Read before the writes: a Clear() in between only stops their Undo.
    generation = store.Generation();
    if (zenz_rejection_reverted_.has_value()) {
      // The changes the user put back to Mozc's text.
      const std::vector<engine::ZenzChange> put_back =
          committed_changes(*zenz_rejection_reverted_, /*mozc_side=*/true);
      if (!put_back.empty()) {
        added = store.Add(put_back);
        ZenzDebugOutput(
            absl::StrCat("[zenz] turned down changes=", added.size()));
      }
    }
    for (const ZenzRejectionCandidate& withheld : zenz_rejection_withheld_) {
      // The user chose the text Zenz's fix would have shown.
      const std::vector<engine::ZenzChange> chosen =
          committed_changes(withheld, /*mozc_side=*/false);
      if (chosen.empty()) {
        continue;
      }
      for (engine::ZenzChange& change : store.Remove(chosen)) {
        removed.push_back(std::move(change));
      }
      ZenzDebugOutput(absl::StrCat("[zenz] turn-down taken back changes=",
                                   removed.size()));
    }
  }
  if (undo_entry != nullptr) {
    undo_entry->zenz_rejections_added = std::move(added);
    undo_entry->zenz_rejections_removed = std::move(removed);
    undo_entry->zenz_rejections_generation = generation;
  }
  // After a partial commit, the changes in the rest of the conversion wait
  // for its commit.
  const auto rest_of = [&](const ZenzRejectionCandidate& candidate)
      -> std::optional<ZenzRejectionCandidate> {
    ZenzRejectionCandidate rest;
    if (absl::string_view(candidate.value).starts_with(committed)) {
      rest.value = candidate.value.substr(committed.size());
    }
    for (const engine::ZenzPlacedChange& placed : candidate.changes) {
      if (placed.begin >= committed_key_size) {
        rest.changes.push_back({placed.change,
                                placed.begin - committed_key_size,
                                placed.end - committed_key_size});
      }
    }
    if (rest.changes.empty()) {
      return std::nullopt;
    }
    return rest;
  };
  std::optional<ZenzRejectionCandidate> reverted_rest;
  std::vector<ZenzRejectionCandidate> withheld_rest;
  if (committed_key_size > 0 && context_->state() == ImeContext::CONVERSION) {
    if (zenz_rejection_reverted_.has_value()) {
      reverted_rest = rest_of(*zenz_rejection_reverted_);
    }
    for (const ZenzRejectionCandidate& withheld : zenz_rejection_withheld_) {
      if (std::optional<ZenzRejectionCandidate> rest = rest_of(withheld)) {
        withheld_rest.push_back(*std::move(rest));
      }
    }
  }
  zenz_rejection_reverted_ = std::move(reverted_rest);
  zenz_rejection_withheld_ = std::move(withheld_rest);
}

void Session::NoteZenzInputField(const commands::Input& input) {
  if (!input.has_context()) {
    return;
  }
  zenz_password_input_ =
      input.context().input_field_type() == commands::Context::PASSWORD;
  if (!zenz_password_input_) {
    return;
  }
  if (live_conversion_active_ &&
      context_->state() == ImeContext::CONVERSION &&
      (pending_zenz_live_.pending || HasVisibleZenzLiveCorrection())) {
    // Zenz gives nothing in the password field: a check begun before it is
    // dropped, and a fix gives way to Mozc's text.  But the operation that
    // brought the field was pressed on what was shown then (the fix, or the
    // display held while the check ran): a commit by it commits that.
    const std::string shown_text = ShownLiveConversionText();
    ClearZenzLiveCorrectionState();
    if (!shown_text.empty() && shown_text != ShownLiveConversionText()) {
      zenz_dropped_shown_.emplace(
          context_->composer().GetQueryForConversion(), shown_text);
    }
    return;
  }
  if (pending_zenz_live_.pending) {
    // Space's check (live conversion off): the kana stay shown.
    CancelPendingZenzLiveCorrection();
  }
}

std::string Session::ShownLiveConversionText() {
  if (!live_conversion_active_ ||
      context_->state() != ImeContext::CONVERSION) {
    return "";
  }
  commands::Command shown;
  OutputShownLiveConversion(&shown);
  std::string text;
  for (const commands::Preedit::Segment& segment :
       shown.output().preedit().segment()) {
    text += segment.value();
  }
  return text;
}

bool Session::CommitZenzDroppedShown(commands::Command* command) {
  std::optional<std::pair<std::string, std::string>> shown =
      std::move(zenz_dropped_shown_);
  zenz_dropped_shown_.reset();
  if (!shown.has_value() ||
      !(context_->state() &
        (ImeContext::COMPOSITION | ImeContext::CONVERSION))) {
    return false;
  }
  ClearLiveConversionState();
  CommitStringDirectly(shown->first, shown->second, command);
  return true;
}

void Session::KeepZenzDroppedShownUntilRedrawn(
    const commands::Command& command) {
  std::optional<std::pair<std::string, std::string>> shown =
      std::exchange(zenz_dropped_shown_, std::nullopt);
  if (shown.has_value() && !command.output().has_preedit() &&
      !command.output().has_result() &&
      context_->state() == ImeContext::CONVERSION &&
      context_->composer().GetQueryForConversion() == shown->first) {
    zenz_dropped_shown_next_ = std::move(shown);
  }
}

bool Session::IsZenzFixUnseen() const {
  return pending_zenz_live_.pending &&
         (pending_zenz_live_.space || !HasVisibleZenzLiveCorrection());
}

bool Session::IsZenzAllowedForInput() const {
  return !zenz_password_input_ &&
         context_->composer().GetInputFieldType() !=
             commands::Context::PASSWORD;
}

bool Session::CanReadZenzMemory() const {
  return IsZenzAllowedForInput() &&
         IsZenzPersistentPersonalizationContextAllowed(*context_);
}

bool Session::CanWriteZenzMemory() const {
  return IsZenzAllowedForInput() && CanPersistZenzLearningFromInput(*context_);
}

void Session::KeepZenzCommitSegments() {
  zenz_commit_segments_.clear();
  if (!zenz_rejection_reverted_.has_value() &&
      zenz_rejection_withheld_.empty()) {
    return;
  }
  std::vector<engine::ConversionForCheck::Segment> selected;
  if (!context_->converter().GetSelectedSegments(&selected)) {
    return;
  }
  for (engine::ConversionForCheck::Segment& segment : selected) {
    zenz_commit_segments_.push_back(
        {std::move(segment.key), std::move(segment.value),
         std::move(segment.content_key), std::move(segment.content_value)});
  }
}

void Session::UndoZenzRejections() {
  // Each Undo takes back what its own commit (the entry it pops) did.
  std::optional<ZenzTurnDownCandidates> turn_down;
  if (HasUndoContext()) {
    UndoEntry& entry = undo_contexts_.back();
    engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
    // The learning cleared since the commit stays cleared.
    if ((!entry.zenz_rejections_added.empty() ||
         !entry.zenz_rejections_removed.empty()) &&
        store.Generation() == entry.zenz_rejections_generation) {
      if (!entry.zenz_rejections_added.empty()) {
        store.Remove(entry.zenz_rejections_added);
      }
      if (!entry.zenz_rejections_removed.empty()) {
        store.Add(entry.zenz_rejections_removed);
      }
    }
    entry.zenz_rejections_added.clear();
    entry.zenz_rejections_removed.clear();
    // Undo of a partial commit brings the whole conversion back, and with
    // it what waited for its commit. After any other commit nothing waits.
    turn_down = std::move(entry.zenz_turn_down);
  }
  if (turn_down.has_value()) {
    zenz_rejection_reverted_ = std::move(turn_down->reverted);
    zenz_rejection_withheld_ = std::move(turn_down->withheld);
  } else {
    zenz_rejection_reverted_.reset();
    zenz_rejection_withheld_.clear();
  }
}

void Session::KeepZenzTurnDownBeforePartialCommit() {
  if (!HasUndoContext() || (!zenz_rejection_reverted_.has_value() &&
                            zenz_rejection_withheld_.empty())) {
    return;
  }
  undo_contexts_.back().zenz_turn_down =
      ZenzTurnDownCandidates{zenz_rejection_reverted_, zenz_rejection_withheld_};
}

bool Session::ApplyZenzLiveCorrection(commands::Command* command) {
  ZenzDebugOutput("[zenz] ApplyZenzLiveCorrection called");
  command->mutable_output()->set_consumed(true);

  if (!IsCurrentZenzLiveCorrectionCallback(*command)) {
    ZenzDebugOutput("[zenz] stale zenz callback");
    return OutputShownLiveConversion(command);
  }

  uint32_t wait_msec = kZenzCheckAnswerWaitMsec;
#if defined(TITIQ_VERIFY_INSTANCE)
  // Checker builds: other waits, to compare them.
  if (const char* env = std::getenv("TITIQ_VERIFY_ZENZ_ANSWER_WAIT_MSEC")) {
    wait_msec = static_cast<uint32_t>(std::atoi(env));
  }
#endif  // TITIQ_VERIFY_INSTANCE
  // The answers that come within the wait are taken in this call, the next
  // check's too (a fix is checked again).
  const absl::Time wait_end = absl::Now() + absl::Milliseconds(wait_msec);
  WaitForZenzCheckAnswer(wait_end);
  bool result = AdvancePendingZenzLiveCorrection(
      command, /*refresh_output_on_submit=*/true);
  while (WaitForZenzCheckAnswer(wait_end)) {
    command->clear_output();
    result = AdvancePendingZenzLiveCorrection(
        command, /*refresh_output_on_submit=*/true);
  }
  return result;
}

bool Session::WaitForZenzCheckAnswer(const absl::Time wait_end) {
  if (zenz_live_corrector_ == nullptr || !pending_zenz_live_.pending ||
      !pending_zenz_live_.submitted) {
    return false;
  }
  // Not past the time the answer is waited for at all.
  const absl::Time limit =
      pending_zenz_live_.issued_at +
      absl::Milliseconds(pending_zenz_live_.space ? kZenzVerifyOnSpaceWaitMsec
                                                  : kZenzLiveHoldMaxMsec);
  const absl::Duration wait =
      std::min(wait_end - absl::Now(), limit - Clock::GetAbslTime());
  if (wait <= absl::ZeroDuration()) {
    return false;
  }
  const absl::Time began = absl::Now();
  const bool answered = zenz_live_corrector_->WaitForResult(
      pending_zenz_live_.generation, began + wait);
  ZenzDebugOutput(absl::StrCat(
      "[zenz] answer wait us=", absl::ToInt64Microseconds(absl::Now() - began),
      " answered=", ZenzBool(answered)));
  return answered;
}

bool Session::AdvancePendingZenzLiveCorrection(
    commands::Command* command,
    const bool refresh_output_on_submit) {
  command->mutable_output()->set_consumed(true);

  const absl::Time now = Clock::GetAbslTime();

  if (!pending_zenz_live_.submitted) {
    // The user's words in the shown text, from the same conversion.
    const std::optional<engine::ConversionForCheck> shown =
        context_->converter().ConvertForCheck(
            context_->composer(), context_->client_context(),
            pending_zenz_live_.preferences, nullptr, nullptr);
    if (!shown.has_value() || shown->value != pending_zenz_live_.mozc_value) {
      // The check would not start from the text shown: Mozc's text stays.
      ZenzDebugOutput("[zenz] verify skipped: shown text differs");
      CancelPendingZenzLiveCorrection();
      return OutputCurrentLiveConversionAfterZenzStop(
          command, "zenz_verify_shown_text_differs");
    }
    pending_zenz_live_.issued_at = now;
    pending_zenz_live_.submitted = true;
    pending_zenz_live_.poll_count = 0;
    const std::vector<std::pair<size_t, size_t>> protected_ranges =
        ZenzVerifyProtectedRanges(*shown);
    for (const auto& [first, second] : protected_ranges) {
      pending_zenz_live_.user_words.emplace_back(
          Util::Utf8SubString(shown->value, first, second - first));
    }
    if (!protected_ranges.empty()) {
      pending_zenz_live_.user_word_places = ZenzVerifyProtectedWords(*shown);
    }
    pending_zenz_live_.sentence_segments.emplace_back(shown->value,
                                                     ZenzSegmentsOf(*shown));
    pending_zenz_live_.verify_fixer.emplace(
        pending_zenz_live_.mozc_value,
        ZenzConfidenceMarginFor(pending_zenz_live_.key,
                                !pending_zenz_live_.left_context.empty()),
        protected_ranges);
    return AdvanceZenzVerifyCorrection(command, refresh_output_on_submit);
  }

  if (zenz_live_corrector_ == nullptr || !pending_zenz_live_.verify_fixer) {
    ZenzDebugOutput("[zenz] async corrector missing");
    if (pending_zenz_live_.space) {
      return FinishZenzVerifyOnSpace(command, "", "zenz_async_corrector_missing");
    }
    CancelPendingZenzLiveCorrection();
    return OutputCurrentLiveConversionAfterZenzStop(
        command, "zenz_async_corrector_missing");
  }

  std::optional<ZenzLiveResponse> response =
      zenz_live_corrector_->TakeResult(pending_zenz_live_.generation);

  if (response.has_value()) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] async response ok=", ZenzBool(response->ok),
        " timeout=", ZenzBool(response->timeout),
        " generation=", response->generation,
        " ", ZenzRedactedTextStats("debug", response->debug)));
#if defined(TITIQ_VERIFY_INSTANCE)
    // The scorer's own figures (token counts, decode time, and how much of
    // the prompt gave way to fit: context steps and conditions), no text.
    if (absl::StartsWith(response->debug, "verify ")) {
      ZenzDebugOutput(absl::StrCat("[zenz] scorer ", response->debug));
    }
#endif  // TITIQ_VERIFY_INSTANCE

    if (!response->ok && response->debug == "socket_verify_unsupported") {
      zenz_verify_unsupported_ = true;
      if (pending_zenz_live_.space) {
        return FinishZenzVerifyOnSpace(command, "",
                                       "socket_verify_unsupported");
      }
      // The scorer does not answer checks: Mozc's text stays.
      CancelPendingZenzLiveCorrection();
      return OutputCurrentLiveConversionAfterZenzStop(
          command, "socket_verify_unsupported");
    }
    if (response->ok && !response->timeout) {
      pending_zenz_live_.verify_fixer->OnVerified(std::move(response->tokens));
    } else {
      pending_zenz_live_.verify_fixer->OnVerified(std::nullopt);
    }
    return AdvanceZenzVerifyCorrection(command,
                                       /*refresh_output_on_submit=*/true);
  }

  ++pending_zenz_live_.poll_count;

  if (pending_zenz_live_.space) {
    if (now - pending_zenz_live_.issued_at >=
        absl::Milliseconds(kZenzVerifyOnSpaceWaitMsec)) {
      ZenzDebugOutput("[zenz] verify on space: no answer in time");
      return FinishZenzVerifyOnSpace(command, "", "zenz_verify_space_timeout");
    }
    OutputComposition(command);
    command->mutable_output()->set_zenz_live_correction_pending(true);
    AttachZenzLiveCorrectionPollCallback(command);
    command->mutable_output()->mutable_callback()->set_delay_millisec(
        kZenzVerifyOnSpacePollMsec);
    return true;
  }

  // An answer later than the held display's limit is not used, held or not:
  // the text being typed does not change by itself afterwards.
  const uint32_t async_wait_msec = kZenzLiveHoldMaxMsec;
  const uint32_t max_poll_count = std::max<uint32_t>(
      1, async_wait_msec / kDefaultZenzLiveCorrectionPollMsec + 2);
  const bool timed_out = now - pending_zenz_live_.issued_at >=
                         absl::Milliseconds(async_wait_msec);
  if (held_live_conversion_display_.has_value() &&
      now - held_live_conversion_display_->since >=
          absl::Milliseconds(kZenzLiveHoldMaxMsec)) {
    ZenzDebugOutput("[zenz] live text held too long: Mozc's text is shown");
    CancelPendingZenzLiveCorrection();
    return OutputCurrentLiveConversionAfterZenzStop(command,
                                                    "zenz_hold_timeout");
  }

  if (timed_out || pending_zenz_live_.poll_count >= max_poll_count) {
    const std::string reason =
        timed_out ? "zenz_async_timeout" : "zenz_async_poll_exhausted";

    ZenzDebugOutput(absl::StrCat(
        "[zenz] async no result reason=", reason,
        " generation=", pending_zenz_live_.generation,
        " poll_count=", pending_zenz_live_.poll_count,
        " async_wait_msec=", async_wait_msec,
        " ", ZenzRedactedTextStats("key", pending_zenz_live_.key),
        " context_class=", pending_zenz_live_.context_class));

    CancelPendingZenzLiveCorrection();
    return OutputCurrentLiveConversionAfterZenzStop(command, reason);
  }

  ZenzDebugOutput(absl::StrCat(
      "[zenz] async pending generation=", pending_zenz_live_.generation,
      " poll_count=", pending_zenz_live_.poll_count,
      " ", ZenzRedactedTextStats("key", pending_zenz_live_.key),
      " context_class=", pending_zenz_live_.context_class));

  const bool result = OutputCurrentLiveConversionWithZenzPending(command);
  AttachZenzLiveCorrectionPollCallback(command);
  return result;
}

ConversionPreferences Session::LiveConversionPreferences() const {
  ConversionPreferences live_preferences =
      context_->converter().conversion_preferences();
  live_preferences.prefer_zipcode_literal_top = true;
  // Live presentation is not an explicit choice of a candidate-only spelling.
  // Keep Japanese conversion active and select a native Japanese result.
  live_preferences.prevent_candidate_only_english_auto_selection = true;
  return live_preferences;
}

bool Session::MaybeStartZenzVerifyOnSpace(
    commands::Command* command, const ConversionPreferences& preferences,
    const bool show_candidate_window, const bool reconversion) {
  const config::Config& config = context_->GetConfig();
  if (!config.use_zenz_live_correction() ||
      (config.use_live_conversion() && !reconversion) ||
      IsZenzVerifyUnsupported()) {
    return false;
  }
  if (context_->state() != ImeContext::COMPOSITION) {
    return false;
  }
  const composer::Composer& composer = context_->composer();
  // In secret mode Zenz checks as in every other scene; only the turned-down
  // changes are neither read nor written.  Password fields are not checked.
  if (!IsZenzAllowedForInput()) {
    return false;
  }
  if (composer.GetInputMode() == transliteration::HALF_ASCII ||
      composer.GetInputMode() == transliteration::FULL_ASCII) {
    return false;
  }
  const std::string key = composer.GetQueryForConversion();
  if (key.empty() ||
      Util::CharsLen(key) < GetZenzLiveCorrectionMinKeyLength(config) ||
      !EvaluateZenzLiveKeyPrivacy(key, kMaxZenzVerifyKeyChars)
           .allow) {
    return false;
  }
  const std::optional<engine::ConversionForCheck> mozc =
      context_->converter().ConvertForCheck(
          composer, context_->client_context(), preferences, nullptr, nullptr);
  if (!mozc.has_value() || mozc->value.empty() ||
      !EvaluateZenzLiveValuePrivacy(mozc->value,
                                    kMaxZenzVerifyValueChars)
           .allow) {
    return false;
  }

  // Zenz reads the reading of Mozc's own text, as on the live path.
  const std::string corrected_key = ReadingOfConversion(*mozc);

  // The text before the cursor, read as live conversion reads it.  A
  // reconversion reads only the text sent with it: the last committed text is
  // from elsewhere, often the selected text itself.
  const ZenzAssembledContext assembled_context =
      zenz_context_assembler_.Assemble(
          GetZenzPrecedingText(
              context_->client_context(),
              reconversion ? absl::string_view()
                           : absl::string_view(
                                 context_->converter().GetHistoryValue())),
          GetZenzLiveCorrectionLeftContextLength(config));
  ZenzPromptOptions prompt_options;
  prompt_options.left_context = assembled_context.prompt_context;
  prompt_options.profile = config.zenz_live_correction_profile();
  prompt_options.topic = config.zenz_live_correction_topic();
  prompt_options.style = config.zenz_live_correction_style();
  prompt_options.settings = config.zenz_live_correction_settings();

  CancelPendingZenzLiveCorrection();
  ++zenz_live_generation_;
  PendingZenzLiveCorrection& pending = pending_zenz_live_;
  pending.generation = zenz_live_generation_;
  pending.key = key;
  pending.left_context = prompt_options.left_context;
  pending.context_class = assembled_context.context_class;
  pending.mozc_value = mozc->value;
  pending.prompt = ZenzPromptBuilder().Build(corrected_key, prompt_options);
  pending.preferences = preferences;
  pending.space = true;
  pending.space_show_candidate_window = show_candidate_window;
  pending.reconversion = reconversion;
  pending.keep_kanji_words =
      Util::CharsLen(key) <= kZenzConfidenceShortKeyChars &&
      pending.left_context.empty();
  const std::vector<std::pair<size_t, size_t>> protected_ranges =
      ZenzVerifyProtectedRanges(*mozc);
  for (const auto& [first, second] : protected_ranges) {
    pending.user_words.emplace_back(
        Util::Utf8SubString(mozc->value, first, second - first));
  }
  if (!protected_ranges.empty()) {
    pending.user_word_places = ZenzVerifyProtectedWords(*mozc);
  }
  pending.sentence_segments.emplace_back(mozc->value, ZenzSegmentsOf(*mozc));
  pending.verify_fixer.emplace(
      mozc->value, ZenzConfidenceMarginFor(key, !pending.left_context.empty()),
      protected_ranges);
  pending.issued_at = Clock::GetAbslTime();
  pending.pending = true;
  pending.submitted = true;
  // A new text is being checked: what was turned down was another text.
  zenz_rejection_reverted_.reset();
  ZenzDebugOutput("[zenz] verify on space started");
  return AdvanceZenzVerifyCorrection(command,
                                     /*refresh_output_on_submit=*/true);
}

bool Session::FinishZenzVerifyOnSpace(commands::Command* command,
                                      const std::string& prefix,
                                      const absl::string_view reason) {
  command->mutable_output()->set_consumed(true);
  const ConversionPreferences preferences = pending_zenz_live_.preferences;
  const bool show_candidate_window =
      pending_zenz_live_.space_show_candidate_window;
  const bool reconversion = pending_zenz_live_.reconversion;
  SurfacePrefixConstraint constraint;
  constraint.prefix = prefix;
  constraint.keep_kanji_words = pending_zenz_live_.keep_kanji_words;
  // Zenz's changes to Mozc's text, which Ctrl+Delete brings back and turns
  // down.  Picking Mozc's words from the candidates turns nothing down.
  std::optional<ZenzRejectionCandidate> turn_down;
  if (!prefix.empty() && pending_zenz_live_.verify_fixer.has_value() &&
      !pending_zenz_live_.sentence_segments.empty()) {
    const std::string& fixed = pending_zenz_live_.verify_fixer->sentence();
    for (const auto& [sentence, segments] :
         pending_zenz_live_.sentence_segments) {
      if (sentence == fixed) {
        turn_down = ZenzRejectionCandidate{
            pending_zenz_live_.mozc_value,
            engine::ZenzPlacedChangesBetween(
                pending_zenz_live_.sentence_segments.front().second,
                segments)};
        break;
      }
    }
  }
  CancelPendingZenzLiveCorrection();
  zenz_space_fix_.reset();

  bool converted = false;
  if (!prefix.empty()) {
    SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
    converted = context_->mutable_converter()->ConvertWithSurfacePrefix(
        context_->composer(), context_->client_context(), preferences,
        constraint, &outcome);
    ZenzDebugOutput(absl::StrCat(
        "[zenz] verify on space applied=",
        ZenzBool(outcome == SurfacePrefixOutcome::kApplied)));
    if (converted && outcome == SurfacePrefixOutcome::kApplied &&
        turn_down.has_value() && !turn_down->changes.empty()) {
      zenz_space_fix_ = ZenzSpaceFix{SelectedConversionText(),
                                     std::move(*turn_down), preferences};
    }
  } else {
    converted = context_->mutable_converter()->Convert(
        context_->composer(), context_->client_context(), preferences);
  }
  if (!converted) {
    LOG(ERROR) << "Conversion failed for some reasons.";
    if (reconversion) {
      return LeaveTheSelectionOnFailedReconversion(command);
    }
    OutputComposition(command);
    return true;
  }
  ClearPendingRerankedPreeditCommitAfterConvertCancel();
  SetSessionState(ImeContext::CONVERSION, context_.get());
  if (show_candidate_window) {
    context_->mutable_converter()->SetCandidateListVisible(true);
  }
  Output(command);
  command->mutable_output()->set_zenz_live_correction_debug(
      std::string(reason));
  if (reconversion) {
    ResumeCommandSequenceAfterReconversion(command);
  }
  return true;
}

bool Session::TakeZenzFixUnlessTurnedDown(
    const absl::string_view sentence,
    const engine::ConversionForCheck& converted,
    PendingZenzLiveCorrection* pending) const {
  const std::vector<engine::ZenzSegment>* from = nullptr;
  for (const auto& [text, segments] : pending->sentence_segments) {
    if (text == sentence) {
      from = &segments;
    }
  }
  std::vector<engine::ZenzSegment> to = ZenzSegmentsOf(converted);
  if (from != nullptr &&
      CanReadZenzMemory()) {
    engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
    // A turn-down is of a change from Mozc's text to a fix made in one or
    // more steps: this step's changes, and the changes from Mozc's text.
    std::vector<engine::ZenzPlacedChange> changes =
        engine::ZenzPlacedChangesBetween(*from, to);
    if (from != &pending->sentence_segments.front().second) {
      for (engine::ZenzPlacedChange& change : engine::ZenzPlacedChangesBetween(
               pending->sentence_segments.front().second, to)) {
        changes.push_back(std::move(change));
      }
    }
    std::vector<engine::ZenzPlacedChange> turned_down;
    // Ctrl+Delete put these back in this composition: they are not made
    // again while it is typed on.
    const auto reverted = [&](const engine::ZenzChange& change) {
      return std::find(zenz_reverted_changes_.begin(),
                       zenz_reverted_changes_.end(),
                       change) != zenz_reverted_changes_.end();
    };
    for (engine::ZenzPlacedChange& change : changes) {
      if (!store.Contains(change.change) && !reverted(change.change)) {
        continue;
      }
      const bool seen = std::any_of(
          turned_down.begin(), turned_down.end(),
          [&](const engine::ZenzPlacedChange& other) {
            return other.change == change.change &&
                   other.begin == change.begin;
          });
      if (!seen) {
        turned_down.push_back(std::move(change));
      }
    }
    if (!turned_down.empty()) {
      // This fix is not made, as when Mozc has no path for it; the check
      // goes on from the sentence before it.
      ZenzDebugOutput(absl::StrCat("[zenz] fix turned down before, changes=",
                                   turned_down.size()));
      pending->withheld.push_back(
          ZenzRejectionCandidate{converted.value, std::move(turned_down)});
      return false;
    }
  }
  pending->sentence_segments.emplace_back(converted.value, std::move(to));
  return true;
}

bool Session::AdvanceZenzVerifyCorrection(commands::Command* command,
                                          const bool refresh_output_on_submit) {
  ZenzVerifyFixer& fixer = *pending_zenz_live_.verify_fixer;
  while (!fixer.done()) {
    const ZenzVerifyFixer::Step step = fixer.NextStep();
    if (step.kind == ZenzVerifyFixer::Step::Kind::kConvert) {
      // Mozc converts the reading again, its surface starting with Zenz's
      // choice. The conversion changes nothing in the session or the
      // learning.
      SurfacePrefixConstraint constraint;
      constraint.prefix = step.text;
      constraint.keep_kanji_words = pending_zenz_live_.keep_kanji_words;
      SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
      const std::optional<engine::ConversionForCheck> converted =
          context_->converter().ConvertForCheck(
              context_->composer(), context_->client_context(),
              pending_zenz_live_.preferences, &constraint, &outcome);
      ZenzVerifyFixer::ConversionResult result;
      if (converted.has_value()) {
        result.value = converted->value;
        result.protected_ranges =
            ZenzVerifyProtectedRanges(*converted);
        result.applied = outcome == SurfacePrefixOutcome::kApplied;
        result.kept_word = outcome == SurfacePrefixOutcome::kKeptWord;
        if (result.applied) {
          result.applied = TakeZenzFixUnlessTurnedDown(
              fixer.sentence(), *converted, &pending_zenz_live_);
        }
      }
      fixer.OnConverted(result);
      continue;
    }
    if (step.kind != ZenzVerifyFixer::Step::Kind::kVerify) {
      break;
    }

    const config::Config& config = context_->GetConfig();
    ZenzLiveRequest request;
    request.generation = pending_zenz_live_.generation;
    request.key = pending_zenz_live_.key;
    request.prompt = pending_zenz_live_.prompt;
    request.pipe_name = config.zenz_live_correction_pipe_name();
    // The check may take as long as its answer is waited for.
    request.timeout_msec = pending_zenz_live_.space
                               ? kZenzVerifyOnSpaceWaitMsec
                               : kZenzLiveHoldMaxMsec;
    request.verify = true;
    request.verify_target = step.text;
    ZenzDebugOutput(absl::StrCat("[zenz] verify submit generation=",
                                 pending_zenz_live_.generation,
                                 " space=", ZenzBool(pending_zenz_live_.space)));
    EnsureZenzLiveCorrector()->Submit(std::move(request));

    if (pending_zenz_live_.space) {
      OutputComposition(command);
      command->mutable_output()->set_zenz_live_correction_pending(true);
      AttachZenzLiveCorrectionPollCallback(command);
      command->mutable_output()->mutable_callback()->set_delay_millisec(
          kZenzVerifyOnSpacePollMsec);
      return true;
    }
    bool result = true;
    if (refresh_output_on_submit) {
      result = OutputCurrentLiveConversionWithZenzPending(command);
    } else {
      commands::Output* output = command->mutable_output();
      output->set_live_conversion(true);
      output->set_live_conversion_pending(false);
      output->set_zenz_live_correction_pending(true);
      AttachCachedLiveConversionSuggestionCandidateWindow(output);
    }
    AttachZenzLiveCorrectionPollCallback(command);
    return result;
  }

  ZenzDebugOutput(absl::StrCat(
      "[zenz] verify done stop=", static_cast<int>(fixer.stop()),
      " verifies=", fixer.verifies(), " fixes=", fixer.fixes(),
      " generation=", pending_zenz_live_.generation, " ",
      ZenzRedactedTextStats("value", fixer.sentence())));
  const bool changed = fixer.sentence() != pending_zenz_live_.mozc_value;
  std::vector<size_t> reading_correction_offsets;
  const std::optional<std::string> failed =
      changed ? CheckZenzFix(fixer.sentence(), &reading_correction_offsets)
              : std::nullopt;
  const bool fixed = changed && !failed.has_value();
  // The fixes passed over because the user turned them down.
  zenz_rejection_withheld_ = std::move(pending_zenz_live_.withheld);
  pending_zenz_live_.withheld.clear();
  const bool turned_down = !fixed && !zenz_rejection_withheld_.empty();
  const std::string stop_reason = turned_down          ? "zenz_verify_turned_down"
                                  : failed.has_value() ? *failed
                                                       : "zenz_verify_mozc_stands";
  if (failed.has_value()) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] fix not taken reason=", *failed, " ",
        ZenzRedactedTextStats("value", fixer.sentence()), " ",
        ZenzRedactedTextStats("mozc_value", pending_zenz_live_.mozc_value)));
  }
  if (pending_zenz_live_.space) {
    return FinishZenzVerifyOnSpace(command, fixed ? fixer.prefix() : "",
                                   fixed ? "zenz_verify_space_fixed"
                                         : stop_reason);
  }
  if (!fixed) {
    CancelPendingZenzLiveCorrection();
    return OutputCurrentLiveConversionAfterZenzStop(command, stop_reason);
  }
  return ShowZenzLiveFix(fixer.sentence(),
                         std::move(reading_correction_offsets), command);
}

std::optional<std::string> Session::CheckZenzFix(
    absl::string_view fixed,
    std::vector<size_t>* reading_correction_offsets) const {
  reading_correction_offsets->clear();
  const ZenzTextPrivacyDecision key_privacy =
      EvaluateZenzLiveKeyPrivacy(pending_zenz_live_.key, kMaxZenzVerifyKeyChars);
  if (!key_privacy.allow) {
    return absl::StrCat("key_privacy_", key_privacy.reason);
  }
  // Every word of the user's that Mozc's text has stays, in its place: the
  // conversion that made the fix has it at the same place in the reading,
  // not merely its characters somewhere in the text.  Mozc's places are
  // those of the conversion the check started from (the text shown), so
  // only the fix is converted here.
  if (!pending_zenz_live_.user_words.empty()) {
    if (!pending_zenz_live_.verify_fixer.has_value()) {
      return "zenz_verify_user_word_changed";
    }
    SurfacePrefixConstraint constraint;
    constraint.prefix = pending_zenz_live_.verify_fixer->prefix();
    constraint.keep_kanji_words = pending_zenz_live_.keep_kanji_words;
    SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
    const std::optional<engine::ConversionForCheck> fix =
        constraint.prefix.empty()
            ? std::nullopt
            : context_->converter().ConvertForCheck(
                  context_->composer(), context_->client_context(),
                  pending_zenz_live_.preferences, &constraint, &outcome);
    if (!fix.has_value() || outcome != SurfacePrefixOutcome::kApplied ||
        fix->value != fixed) {
      return "zenz_verify_user_word_changed";
    }
    const std::vector<std::pair<size_t, std::string>> kept =
        ZenzVerifyProtectedWords(*fix);
    for (const auto& word : pending_zenz_live_.user_word_places) {
      if (std::find(kept.begin(), kept.end(), word) == kept.end()) {
        return "zenz_verify_user_word_changed";
      }
    }
  }
  // Every typing/spelling correction shown keeps its surface in place.
  if (!pending_zenz_live_.reading_corrections.empty()) {
    std::optional<std::vector<size_t>> located =
        LocateReadingCorrections(pending_zenz_live_.mozc_value, fixed,
                                 pending_zenz_live_.reading_corrections);
    commands::Preedit corrected_preedit;
    if (!located.has_value() ||
        !BuildPreeditWithReadingCorrections(
            pending_zenz_live_.key, fixed,
            pending_zenz_live_.reading_corrections, *located,
            commands::Preedit::Segment::HIGHLIGHT, &corrected_preedit)) {
      return "reading_correction_not_preserved";
    }
    *reading_correction_offsets = std::move(*located);
  }
  // Zenz may correct ordinary Japanese, but it must not turn a
  // CANDIDATE_ONLY spelling into an automatic English commit.
  if (IsCandidateOnlyAutomaticEnglishValue(*context_, fixed)) {
    return "candidate_only_english_requires_explicit_selection";
  }
  const ZenzTextPrivacyDecision value_privacy =
      EvaluateZenzLiveValuePrivacy(fixed, kMaxZenzVerifyValueChars);
  if (!value_privacy.allow) {
    return absl::StrCat("value_privacy_", value_privacy.reason);
  }
  return std::nullopt;
}

bool Session::ShowZenzLiveFix(std::string zenz_value,
                              std::vector<size_t> reading_correction_offsets,
                              commands::Command* command) {
  ZenzDebugOutput(absl::StrCat(
      "[zenz] fix accepted ",
      ZenzRedactedTextStats("value", zenz_value),
      " ", ZenzRedactedTextStats("old_mozc_value",
                                  pending_zenz_live_.mozc_value),
      " context_class=", pending_zenz_live_.context_class));

  const absl::string_view symbol_style_source =
      pending_zenz_live_.symbol_style_source.empty()
          ? pending_zenz_live_.key
          : pending_zenz_live_.symbol_style_source;
  zenz_live_visible_generation_ = pending_zenz_live_.generation;
  zenz_live_key_ = pending_zenz_live_.key;
  zenz_live_display_key_ = ZenzOutputValidator::RestoreUserVisibleSymbolStyle(
      symbol_style_source, pending_zenz_live_.mozc_value,
      pending_zenz_live_.key);
  zenz_live_value_ = zenz_value;
  zenz_live_mozc_value_ = pending_zenz_live_.mozc_value;
  zenz_live_changes_.clear();
  // The words of Zenz's text, from the conversion that made it.
  const std::vector<engine::ZenzSegment>* zenz_segments = nullptr;
  if (!pending_zenz_live_.sentence_segments.empty()) {
    for (const auto& [sentence, segments] :
         pending_zenz_live_.sentence_segments) {
      if (sentence == zenz_value) {
        zenz_live_changes_ = engine::ZenzPlacedChangesBetween(
            pending_zenz_live_.sentence_segments.front().second, segments);
        zenz_segments = &segments;
        break;
      }
    }
  }
  zenz_live_reading_corrections_ = pending_zenz_live_.reading_corrections;
  zenz_live_reading_correction_offsets_ = std::move(reading_correction_offsets);
  pending_zenz_live_.pending = false;

  // Preserve previously proven reading/value boundaries across Zenz rounds.
  // A newly computed Mozc result is allowed to extend this prefix, but its
  // current segmentation must not coarsen an unchanged old boundary.
  if (pending_live_conversion_presentation_.has_value()) {
    zenz_live_stable_spans_ = MergeStablePresentationSpans(
        zenz_value, pending_live_conversion_presentation_->stable_spans);
  } else {
    zenz_live_stable_spans_ = BuildStablePresentationSpans(zenz_value);
  }
  // Zenz's words where they differ from Mozc's are proven by the conversion
  // that made Zenz's text: they stay shown while a longer reading is checked
  // (肩が + こ shows 肩がこ, not かたがこ).
  if (zenz_segments != nullptr) {
    std::vector<StablePresentationSpan> spans =
        StablePresentationSpansOf(*zenz_segments, zenz_value);
    if (spans.size() > 0 &&
        SpansValueLength(spans) > SpansValueLength(zenz_live_stable_spans_)) {
      zenz_live_stable_spans_ = std::move(spans);
    }
  }
  pending_live_conversion_presentation_.reset();

  return OutputZenzLiveCorrection(zenz_value, command);
}

size_t Session::SpansValueLength(
    const std::vector<StablePresentationSpan>& spans) {
  size_t length = 0;
  for (const StablePresentationSpan& span : spans) {
    length += span.value.size();
  }
  return length;
}

std::vector<Session::StablePresentationSpan> Session::StablePresentationSpansOf(
    const std::vector<engine::ZenzSegment>& segments,
    absl::string_view value) const {
  std::vector<StablePresentationSpan> spans;
  const std::string current_key = context_->composer().GetQueryForConversion();
  const std::string raw_preedit = context_->composer().GetStringForPreedit();
  std::string key, shown;
  for (const engine::ZenzSegment& segment : segments) {
    if (segment.key.empty() || segment.value.empty()) {
      break;
    }
    // The reading as typed: only where it is the segment's reading itself
    // (not a corrected reading, nor romaji not yet made kana).
    const std::string next_key = absl::StrCat(key, segment.key);
    const std::string next_value = absl::StrCat(shown, segment.value);
    if (!StartsWithString(current_key, next_key) ||
        !StartsWithString(raw_preedit, next_key) ||
        !StartsWithString(value, next_value)) {
      break;
    }
    StablePresentationSpan span;
    span.key = segment.key;
    span.raw_preedit = segment.key;
    span.value = segment.value;
    span.preedit_segment.set_key(segment.key);
    span.preedit_segment.set_value(segment.value);
    span.preedit_segment.set_value_length(Util::CharsLen(segment.value));
    span.preedit_segment.set_annotation(commands::Preedit::Segment::HIGHLIGHT);
    spans.push_back(std::move(span));
    key = next_key;
    shown = next_value;
  }
  return spans;
}

bool Session::OutputZenzLiveCorrection(
    absl::string_view value,
    commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  held_live_conversion_display_.reset();

  commands::Output* output = command->mutable_output();
  output->clear_candidate_window();
  output->set_live_conversion(true);
  output->set_live_conversion_pending(false);
  output->set_zenz_live_correction_pending(false);
  // The name of this outcome for the verification tools (the product does
  // not read it): Zenz's fix is shown, whatever was said before.
  output->set_zenz_live_correction_debug("zenz_live_fixed");

  commands::Preedit* preedit = output->mutable_preedit();
  preedit->Clear();

  const absl::string_view display_key =
      zenz_live_display_key_.empty() ? zenz_live_key_ : zenz_live_display_key_;

  // Split at kept corrections so that the renderer can still show the typed
  // and corrected readings. Correction offsets index the typed key.
  const bool split_at_corrections =
      !zenz_live_reading_corrections_.empty() && value == zenz_live_value_ &&
      BuildPreeditWithReadingCorrections(
          zenz_live_key_, value, zenz_live_reading_corrections_,
          zenz_live_reading_correction_offsets_,
          commands::Preedit::Segment::HIGHLIGHT, preedit);
  if (!split_at_corrections) {
    AddPreeditSegment(display_key, value, commands::Preedit::Segment::HIGHLIGHT,
                      preedit);
  }

  MarkPendingRomanTailOnPreedit(context_->composer(), preedit, /*live=*/true);
  preedit->set_cursor(Util::CharsLen(value));

  zenz_live_preedit_output_ = *preedit;

  AttachCachedLiveConversionSuggestionCandidateWindow(output);
  return true;
}

void Session::NoteZenzRevertedChanges(
    const std::vector<engine::ZenzPlacedChange>& changes) {
  for (const engine::ZenzPlacedChange& placed : changes) {
    if (std::find(zenz_reverted_changes_.begin(), zenz_reverted_changes_.end(),
                  placed.change) == zenz_reverted_changes_.end()) {
      zenz_reverted_changes_.push_back(placed.change);
    }
  }
}

std::string Session::SelectedConversionText() const {
  std::vector<engine::ConversionForCheck::Segment> selected;
  std::string text;
  if (context_->converter().GetSelectedSegments(&selected)) {
    for (const engine::ConversionForCheck::Segment& segment : selected) {
      text += segment.value;
    }
  }
  return text;
}

bool Session::IsZenzSpaceFixShown() const {
  return zenz_space_fix_.has_value() && !live_conversion_active_ &&
         context_->state() == ImeContext::CONVERSION &&
         !context_->converter().IsCandidateListVisible() &&
         SelectedConversionText() == zenz_space_fix_->shown;
}

bool Session::RevertZenzSpaceFix(commands::Command* command) {
  ZenzSpaceFix fix = std::move(*zenz_space_fix_);
  zenz_space_fix_.reset();
  ZenzDebugOutput("[zenz] revert the fix of Space's conversion to mozc");
  command->mutable_output()->set_consumed(true);
  if (!context_->mutable_converter()->Convert(
          context_->composer(), context_->client_context(),
          fix.preferences)) {
    return DoNothing(command);
  }
  NoteZenzRevertedChanges(fix.mozc.changes);
  // Committed as it is, Mozc's text turns Zenz's changes down.
  if (CanReadZenzMemory()) {
    zenz_rejection_reverted_ = std::move(fix.mozc);
  }
  Output(command);
  return true;
}

bool Session::RevertShownZenzFix(commands::Command* command) {
  if (zenz_key_fix_unseen_ &&
      (HasVisibleZenzLiveCorrection() || IsZenzSpaceFixShown())) {
    // The fix came while the key waited for the check: the user has not
    // seen it, and it is shown as it is, not brought back.
    ZenzDebugOutput("[zenz] revert skipped: the fix was not seen");
    return DoNothing(command);
  }
  if (HasVisibleZenzLiveCorrection()) {
    return RevertZenzLiveCorrectionToNormalConversion(command);
  }
  if (IsZenzSpaceFixShown()) {
    return RevertZenzSpaceFix(command);
  }
  return DoNothing(command);
}

bool Session::RevertZenzLiveCorrectionToNormalConversion(
    commands::Command* command) {
  if (!HasVisibleZenzLiveCorrection()) {
    return false;
  }

  ZenzDebugOutput(absl::StrCat(
      "[zenz] revert zenz correction to mozc normal conversion ",
      ZenzRedactedTextStats("key", zenz_live_key_),
      " ", ZenzRedactedTextStats("zenz_value", zenz_live_value_),
      " ", ZenzRedactedTextStats("mozc_value", zenz_live_mozc_value_),
      " visible_generation=", zenz_live_visible_generation_));

  const commands::Preedit live_preedit = live_conversion_preedit_output_;
  const std::string live_value = live_conversion_value_;

  NoteZenzRevertedChanges(zenz_live_changes_);
  // Committed as it is, Mozc's text turns Zenz's changes down.
  if (CanReadZenzMemory()) {
    zenz_rejection_reverted_ =
        ZenzRejectionCandidate{zenz_live_mozc_value_, zenz_live_changes_};
  }

  // Reverting the Zenz presentation does not inherently terminate live
  // composition: the live Mozc snapshot is kept.
  const bool keep_live_conversion =
      context_->GetConfig().use_live_conversion() &&
      live_conversion_active_;
  if (keep_live_conversion) {
    // Cancel stale asynchronous results but retain live Mozc key/value/preedit
    // and the converter's existing segments for continued input or Backspace.
    CancelPendingZenzLiveCorrection();
    ClearZenzLiveCorrectionState();
  } else {
    ClearLiveConversionState();
  }
  context_->mutable_converter()->SetCandidateListVisible(false);

  command->mutable_output()->set_consumed(true);
  OutputMode(command);

  commands::Output* output = command->mutable_output();
  output->clear_candidate_window();

  if (live_preedit.segment_size() > 0) {
    *output->mutable_preedit() = live_preedit;
    output->mutable_preedit()->set_cursor(Util::CharsLen(live_value));
  } else {
    Output(command);
    output = command->mutable_output();
    output->clear_candidate_window();
  }

  output->set_live_conversion(keep_live_conversion);
  output->set_live_conversion_pending(false);
  output->set_zenz_live_correction_pending(false);

  return true;
}

bool Session::CommitZenzLiveCorrectionResult(commands::Command* command) {
  if (!HasVisibleZenzLiveCorrection()) {
    return false;
  }

  if (!(context_->state() &
        (ImeContext::COMPOSITION | ImeContext::CONVERSION))) {
    return false;
  }

  const std::string key = zenz_live_key_;
  const std::string value = zenz_live_value_;
  ClearLiveConversionState();
  CommitStringDirectly(key, value, command);
  return true;
}

bool Session::CommitLiveConversionResult(commands::Command* command) {
  if (context_->state() != ImeContext::COMPOSITION) {
    return false;
  }

  if (live_conversion_value_.empty()) {
    CommitCompositionDirectly(command);
    return true;
  }

  const size_t length = context_->composer().GetLength();
  if (length == 0) {
    CommitCompositionDirectly(command);
    return true;
  }

  const std::string preedit = context_->composer().GetStringForPreedit();
  const std::string last_char(
      Util::Utf8SubString(preedit, length - 1, 1));

  std::string key = context_->composer().GetQueryForConversion();
  std::string value = live_conversion_value_;
  value.append(last_char);

  ClearLiveConversionState();

  CommitStringDirectly(key, value, command);
  return true;
}

void Session::set_client_capability(commands::Capability capability) {
  suppress_live_conversion_ = capability.suppress_live_conversion();
  *context_->mutable_client_capability() = std::move(capability);
}

void Session::set_application_info(commands::ApplicationInfo application_info) {
  *context_->mutable_application_info() = std::move(application_info);
}

const commands::ApplicationInfo& Session::application_info() const {
  return context_->application_info();
}

absl::Time Session::create_session_time() const {
  return context_->create_time();
}

absl::Time Session::last_command_time() const {
  return context_->last_command_time();
}

void Session::ClearPendingRerankedPreeditCommitAfterConvertCancel() {
  pending_reranked_preedit_commit_after_convert_cancel_ = false;
  pending_reranked_preedit_commit_key_.clear();
  pending_reranked_preedit_commit_value_.clear();
  pending_reranked_preedit_commit_segment_keys_.clear();
}

void Session::MaybeSetPendingRerankedPreeditCommitAfterConvertCancel() {
  ClearPendingRerankedPreeditCommitAfterConvertCancel();

  const std::string key = context_->composer().GetQueryForConversion();
  const std::string value = context_->composer().GetStringForSubmission();
  if (key.empty() || value.empty()) {
    return;
  }

  pending_reranked_preedit_commit_after_convert_cancel_ = true;
  pending_reranked_preedit_commit_key_ = key;
  pending_reranked_preedit_commit_value_ = value;

  // Snapshot the visible conversion segment keys before converter->Cancel()
  // clears them.  If the user commits the restored hiragana unchanged, these
  // boundaries let user segment history learn each original conversion segment
  // separately instead of learning only the whole restored preedit string.
  std::vector<std::string> segment_keys;
  if (!context_->converter().GetConversionSegmentKeys(&segment_keys)) {
    return;
  }

  std::string joined_key;
  for (const std::string& segment_key : segment_keys) {
    if (segment_key.empty()) {
      segment_keys.clear();
      break;
    }
    joined_key.append(segment_key);
  }
  if (!segment_keys.empty() && joined_key == key) {
    pending_reranked_preedit_commit_segment_keys_ = std::move(segment_keys);
  }
}

bool Session::ShouldMarkPreeditCommitAsRerankedAfterConvertCancel() const {
  return ShouldMarkPreeditCommitAsRerankedAfterConvertCancel(
      context_->composer());
}

bool Session::ShouldMarkPreeditCommitAsRerankedAfterConvertCancel(
    const composer::Composer& composer) const {
  if (!pending_reranked_preedit_commit_after_convert_cancel_) {
    return false;
  }

  if (composer.GetInputFieldType() == commands::Context::PASSWORD) {
    return false;
  }

  const std::string key = composer.GetQueryForConversion();
  const std::string value = composer.GetStringForSubmission();
  if (key != pending_reranked_preedit_commit_key_ ||
      value != pending_reranked_preedit_commit_value_) {
    return false;
  }

  if (key != value) {
    return false;
  }

  if (Util::CharsLen(key) <
      kMinRerankedPreeditCommitCharsAfterConvertCancel) {
    return false;
  }

  return Util::IsScriptType(key, Util::HIRAGANA);
}

bool Session::CommitPendingRerankedPreeditAfterConvertCancelForDirectCommit(
    const composer::Composer& composer,
    const commands::Context& context,
    absl::string_view reason) {
  if (!pending_reranked_preedit_commit_after_convert_cancel_) {
    return false;
  }

  if (!ShouldMarkPreeditCommitAsRerankedAfterConvertCancel(composer)) {
    ClearPendingRerankedPreeditCommitAfterConvertCancel();
    return false;
  }

  const std::string key = composer.GetQueryForConversion();
  const std::string value = composer.GetStringForSubmission();

  const std::vector<std::string> segment_keys =
      pending_reranked_preedit_commit_segment_keys_;
  context_->mutable_converter()->CommitPreedit(
      composer, context, true, segment_keys);
  SetPendingDirectCommitLearning(key, value, reason);
  ClearPendingRerankedPreeditCommitAfterConvertCancel();
  return true;
}

void Session::RefreshClientContextAfterCommitForNextInput(
    const commands::Command& command) {
  // The physical key initiating the next composition may carry the document
  // context from before the result committed on this same keypress.
  if (command.input().has_context()) {
    *context_->mutable_client_context() = command.input().context();
  } else {
    context_->mutable_client_context()->Clear();
  }

  commands::Context* next_context = context_->mutable_client_context();
  if (command.output().has_result()) {
    const std::string& committed = command.output().result().value();
    if (!committed.empty() &&
        (!next_context->has_preceding_text() ||
         !absl::EndsWith(next_context->preceding_text(), committed))) {
      // The snapshot is from before the commit: treat it as no answer, so
      // the text just committed is what precedes the next composition.
      next_context->clear_preceding_text();
      next_context->clear_zenz_preceding_text();
      next_context->clear_revision();
    }
  }
}

bool Session::InsertCharacter(commands::Command* command) {
  if (!command->input().has_key()) {
    LOG(ERROR) << "No key event: " << command->input();
    return false;
  }

  const commands::KeyEvent& key = command->input().key();

  // A pending direct-commit learning entry is finalized only when the next real
  // text input starts. If the next key is Backspace/Escape, it is discarded.
  HandlePendingDirectCommitLearningForKeyEvent(key);

  if (key.input_style() == commands::KeyEvent::DIRECT_INPUT &&
      context_->state() == ImeContext::PRECOMPOSITION) {
    // If the key event represents a half width ascii character (ie.
    // key_code is equal to key_string), that key event is not
    // consumed and done echo back.
    // We must not call |EchoBackAndClearUndoContext| for a half-width space
    // here because it should be done in Session::TestSendKey or
    // Session::InsertSpaceHalfWidth. Note that the |key| comes from
    // Session::InsertSpaceHalfWidth and Session::InsertSpaceFullWidth is
    // different from the original key event.
    // For example, when the client sends a key command like
    //   {key.special_key(): HENKAN, key.modifier_keys(): [SHIFT]},
    // Session::InsertSpaceHalfWidth replaces it with
    //   {key.key_string(): " ", key.key_code(): ' '}
    // when you assign [Shift+HENKAN] to [InsertSpaceHalfWidth].
    // So |key.key_code() == ' '| does not always mean that the original key is
    // a space key w/o any modifier.
    // This is why we cannot call |EchoBackAndClearUndoContext| when
    // |key.key_code() == ' '|. This issue was found in b/5872031.
    if (key.key_string().size() == 1 && key.key_code() == key.key_string()[0] &&
        key.key_code() != ' ') {
      return EchoBackAndClearUndoContext(command);
    }

    ClearPendingRerankedPreeditCommitAfterConvertCancel();
    context_->mutable_composer()->InsertCharacterKeyEvent(key);
    CommitCompositionDirectly(command);
    ClearUndoContext();  // UndoContext must be invalidated.
    return true;
  }

  command->mutable_output()->set_consumed(true);

  const bool was_live_conversion = live_conversion_active_;

  // Preserve the visible zenz correction before editing cancels the temporary
  // live conversion state.
  const bool had_visible_zenz_correction =
      HasVisibleZenzLiveCorrection();
  const std::string zenz_value_before_edit = zenz_live_value_;

  if (live_conversion_active_ &&
      ShouldCommitLiveConversionBeforeShiftAsciiInput(
          context_->GetConfig(), context_->composer(), key)) {
    ClearPendingRerankedPreeditCommitAfterConvertCancel();
    if (CommitZenzDroppedShown(command)) {
      // What was shown when the field turned a password's.
    } else if (had_visible_zenz_correction) {
      CommitZenzLiveCorrectionResult(command);
    } else if (live_conversion_active_) {
      // The text shown is committed as Enter commits it, and learned as
      // Enter's is.
      Commit(command);
    }

    RefreshClientContextAfterCommitForNextInput(*command);
    context_->mutable_composer()->InsertCharacterKeyEvent(key);
    ClearUndoContext();
    SetSessionState(ImeContext::COMPOSITION, context_.get());
    OutputComposition(command);
    return true;
  }

  // Decide whether this key would extend the trailing unresolved Roman input
  // beyond the refresh budget before live-conversion editing tears down the
  // currently visible passive-suggestion context. Composer is copyable, so the
  // table-aware dry run does not mutate the real composition.
  PassiveSuggestionSnapshot held_pending_roman_suggestion;
  bool should_hold_pending_roman_suggestion = false;
  // Special Romanji tables are software/mobile keyboard state machines
  // (12-key, flick, mobile QWERTY, GODAN, NOTOUCH, etc.).  Their key_code
  // streams are table commands rather than physical desktop Roman input and
  // must retain the existing per-key suggestion/transliteration behavior.
  const bool uses_standard_romanji_table =
      context_->GetRequest().special_romanji_table() ==
      commands::Request::DEFAULT_TABLE;

  if ((context_->state() == ImeContext::COMPOSITION ||
       live_conversion_active_) &&
      uses_standard_romanji_table &&
      IsPendingRomanSuggestionHoldKey(key)) {
    composer::Composer composer_after_insert_for_suggestion =
        context_->composer();
    composer_after_insert_for_suggestion.InsertCharacterKeyEvent(key);

    // Shift-triggered temporary alphanumeric input also stores its raw ASCII
    // sequence in CharChunk::pending_.  That state is not unresolved Roman
    // input and must keep refreshing suggestion for every character.
    const transliteration::TransliterationType input_mode_after_insert =
        composer_after_insert_for_suggestion.GetInputMode();
    const bool is_ascii_input_mode =
        input_mode_after_insert == transliteration::HALF_ASCII ||
        input_mode_after_insert == transliteration::FULL_ASCII;

    if (!is_ascii_input_mode) {
      should_hold_pending_roman_suggestion =
          ShouldHoldSuggestionForPendingRoman(
              composer_after_insert_for_suggestion);

      // An ambiguous Roman prefix can already represent a usable reading.
      // Refresh when DisplayAmbiguousResult changes the prediction query,
      // even if the Roman input is still pending (e.g. am -> ams).
      // Keep HOLD for raw incomplete Roman input such as a -> am, or
      // for long alphabet-only prefixes such as lt -> lts.
      if (should_hold_pending_roman_suggestion &&
          composer_after_insert_for_suggestion
              .HasTrailingDisplayedAmbiguousRomanResult() &&
          context_->composer().GetQueryForPrediction() !=
              composer_after_insert_for_suggestion.GetQueryForPrediction()) {
        should_hold_pending_roman_suggestion = false;
      }
    }

    // With live conversion a lone trailing "n" already reads as ん in the
    // text, so the list is refreshed for that reading instead of held.
    if (should_hold_pending_roman_suggestion &&
        context_->GetConfig().use_live_conversion() &&
        ResolveLoneTrailingN(composer_after_insert_for_suggestion)
            .has_value()) {
      should_hold_pending_roman_suggestion = false;
    }

    // When a registered CANDIDATE_ONLY token becomes exact, the previous
    // Japanese suggestion is no longer the right list. Refresh *once* for the
    // whole raw token. Ordinary pending-Roman HOLD remains unchanged, and the
    // converter retains ownership of candidate IDs and selection state.
    if (should_hold_pending_roman_suggestion &&
        context_->GetConfig().enable_english_input_exceptions() &&
        context_->GetConfig().preedit_method() == config::Config::ROMAN &&
        composer_after_insert_for_suggestion.GetInputMode() ==
            transliteration::HIRAGANA &&
        composer_after_insert_for_suggestion.GetInputFieldType() !=
            commands::Context::PASSWORD &&
        !composer_after_insert_for_suggestion
             .suppress_language_aware_raw_input() &&
        composer_after_insert_for_suggestion.GetCursor() ==
            composer_after_insert_for_suggestion.GetLength()) {
      const auto* rule = composer::EnglishInputExceptions::Find(
          context_->GetConfig(),
          composer_after_insert_for_suggestion.GetRawString());
      if (rule != nullptr &&
          rule->behavior() ==
              composer::EnglishInputExceptions::Entry::CANDIDATE_ONLY) {
        should_hold_pending_roman_suggestion = false;
      }
    }

    if (should_hold_pending_roman_suggestion) {
      // Keep Japanese suggestions stable unless the list actually contains a
      // stale raw-ASCII rescue. In that case generate a fresh semantic list
      // so the candidate value, ID, and eventual commit remain consistent.
      commands::Output converter_output;
      const commands::CandidateWindow* visible = nullptr;
      if (live_conversion_active_ &&
          IsPassiveLiveSuggestionCandidateWindow(
              live_conversion_suggestion_candidate_window_)) {
        visible = &live_conversion_suggestion_candidate_window_;
      } else {
        context_->converter().FillOutput(context_->composer(),
                                         &converter_output);
        if (converter_output.has_candidate_window()) {
          visible = &converter_output.candidate_window();
        }
      }
      if (visible != nullptr &&
          HasStaleRawInputRescue(context_->composer(),
                                 composer_after_insert_for_suggestion,
                                 *visible)) {
        should_hold_pending_roman_suggestion = false;
      }
    }
    if (should_hold_pending_roman_suggestion) {
      CaptureVisiblePassiveSuggestionSnapshot(
          &held_pending_roman_suggestion);
    }
  }

  // If the current conversion was started by live conversion, ordinary
  // character input should continue editing the composition. Preserve the
  // exact presentation the user saw before canceling the temporary converter
  // state. This is especially important after an adopted Zenz result: pending
  // romaji such as a trailing consonant must extend the Zenz surface, not the
  // hidden Mozc baseline.
  // A check still running: its text was never shown, the held display was.
  // With Zenz, the words shown stay while the new reading is checked, also
  // when what was shown ended in romaji not yet made kana (今日h + a shows
  // 今日 + は, not きょうは), as for Backspace.  After Backspace, the display
  // held for it is what was shown.
  std::optional<PendingLiveConversionPresentation> continued_presentation;
  if (held_live_conversion_display_.has_value() &&
      held_live_conversion_display_->deleting) {
    continued_presentation =
        TakeShownLiveConversionPresentationForEditing(/*without_zenz=*/true);
  } else {
    RestoreHeldLiveConversionDisplay();
    continued_presentation =
        context_->GetConfig().use_zenz_live_correction()
            ? CaptureShownLiveConversionPresentationForEditing()
            : CapturePendingLiveConversionPresentationForContinuedInput();
  }
  CancelLiveConversionForEditing();
  if (continued_presentation.has_value()) {
    pending_live_conversion_presentation_ =
        std::move(*continued_presentation);
  }

  // Handle shortcut keys selecting a candidate from a list.
  if (MaybeSelectCandidate(command)) {
    ClearPendingRerankedPreeditCommitAfterConvertCancel();
    Output(command);
    return true;
  }

  const std::string composition = context_->composer().GetQueryForConversion();
  bool should_commit = (context_->state() == ImeContext::CONVERSION);

  if (context_->GetRequest().space_on_alphanumeric() ==
          commands::Request::SPACE_OR_CONVERT_COMMITTING_COMPOSITION &&
      context_->state() == ImeContext::COMPOSITION &&
      // TODO(komatsu): Support FullWidthSpace
      composition.ends_with(' ')) {
    should_commit = true;
  }

  bool committed_conversion_before_insert = false;

  if (should_commit) {
    CommitNotTriggeringZeroQuerySuggest(command);
    committed_conversion_before_insert = true;

    // Apply the same left-context freshness rule to every conversion commit
    // that begins a new composition on this keypress.
    RefreshClientContextAfterCommitForNextInput(*command);

    if (key.input_style() == commands::KeyEvent::DIRECT_INPUT) {
      // Do ClearUndoContext() because it is a direct input.
      ClearPendingRerankedPreeditCommitAfterConvertCancel();
      ClearUndoContext();
      context_->mutable_composer()->InsertCharacterKeyEvent(key);
      CommitCompositionDirectly(command);
      return true;
    }
  }

  const composer::Composer composer_before_insert = context_->composer();
  context_->mutable_composer()->InsertCharacterKeyEvent(key);
  ClearUndoContext();

  if (!was_live_conversion && context_->composer().GetLength() == 1) {
    // A new composition must not reuse the stable prefix from a previous
    // live conversion.
    live_conversion_key_.clear();
    live_conversion_preedit_.clear();
    live_conversion_value_.clear();
    live_conversion_preedit_output_.Clear();
    ClearZenzLiveCorrectionState();
  }

  if (CanDirectCommitAfterPunctuation(key)) {
    const auto [direct_commit_key, direct_commit_value] =
        GetDirectCommitStringsWithDirectCommitSuffixFallback(
            composer_before_insert, key);

    const bool learned_reranked_preedit_after_cancel =
        CommitPendingRerankedPreeditAfterConvertCancelForDirectCommit(
            composer_before_insert, command->input().context(),
            "convert_cancel_direct_commit_punctuation");

    if (!learned_reranked_preedit_after_cancel && had_visible_zenz_correction) {
      const size_t length = context_->composer().GetLength();
      const std::string preedit = context_->composer().GetStringForPreedit();
      const std::string last_char(
          Util::Utf8SubString(preedit, length - 1, 1));

      std::string commit_key = context_->composer().GetQueryForConversion();
      std::string commit_value = zenz_value_before_edit;
      commit_value.append(last_char);

      ClearLiveConversionState();
      CommitStringDirectly(commit_key, commit_value, command);
      return true;
    }

    if (!learned_reranked_preedit_after_cancel && was_live_conversion &&
        CommitLiveConversionResult(command)) {
      return true;
    }

    if (learned_reranked_preedit_after_cancel) {
      ClearLiveConversionState();
      CommitStringDirectly(direct_commit_key, direct_commit_value, command);
      return true;
    }

    if (committed_conversion_before_insert) {
      SetPendingDirectCommitLearningFromCommittedResult(
          *command,
          "normal_conversion_direct_commit_punctuation");
    }

    // Most direct-commit punctuation paths can commit the current Composer
    // contents as-is.  However,
    // GetDirectCommitStringsWithDirectCommitSuffixFallback() may explicitly
    // append a suffix derived from the key event when Composer has not yet
    // reflected the trigger.  Use the rewritten strings only when they differ
    // from the current Composer contents, keeping the ordinary path unchanged.
    if (direct_commit_key != context_->composer().GetQueryForConversion() ||
        direct_commit_value != context_->composer().GetStringForSubmission()) {
      CommitStringDirectly(direct_commit_key, direct_commit_value, command);
      return true;
    }

    CommitCompositionDirectly(command);
    return true;
  }

  ClearPendingRerankedPreeditCommitAfterConvertCancel();

  if (context_->mutable_composer()->ShouldCommit()) {
    CommitCompositionDirectly(command);
    return true;
  }
  size_t length_to_commit = 0;
  if (context_->composer().ShouldCommitHead(&length_to_commit)) {
    return CommitHead(length_to_commit, command);
  }

  SetSessionState(ImeContext::COMPOSITION, context_.get());
  if (CanStartAutoConversion(key)) {
    CancelPendingZenzLiveCorrection();
    return Convert(command);
  }

  composition_holds_passive_suggestion_ = false;

  if (MaybeScheduleLiveConversion(
          command,
          should_hold_pending_roman_suggestion
              ? &held_pending_roman_suggestion
              : nullptr)) {
    return true;
  }

  if (should_hold_pending_roman_suggestion) {
    // Keep the converter's existing suggestion state. Output() refreshes the
    // preedit from the current Composer while avoiding StartPrediction().
    composition_holds_passive_suggestion_ =
        context_->converter().CheckState(EngineConverterInterface::SUGGESTION);
    Output(command);
    return true;
  }

  if (Suggest(command->input())) {
    Output(command);
    return true;
  }

  OutputComposition(command);
  return true;
}

bool Session::IsFullWidthInsertSpace(const commands::Input& input) const {
  // If IME is off, any space has to be half-width.
  if (context_->state() == ImeContext::DIRECT) {
    return false;
  }

  // In this method, we should not update the actual input mode stored in
  // the composer even when |input| has a new input mode. Note that this
  // method can be called from TestSendKey, where internal input mode is
  // is not expected to be changed. This is one of the reasons why this
  // method is a const method.
  // On the other hand, this method should behave as if the new input mode
  // in |input| was applied. For example, this method should behave as if
  // the current input mode was HALF_KATAKANA in the following situation.
  //   composer's input mode: HIRAGANA
  //   input.key().mode()   : HALF_KATAKANA
  // To achieve this, we create a temporary composer object to which the
  // new input mode will be stored when |input| has a new input mode.
  auto get_input_mode = [this, &input]() {
    const bool has_mode = (input.has_key() && input.key().has_mode());
    if (!has_mode) {
      return context_->composer().GetInputMode();
    }

    // Copy the current composer state just in case.
    composer::Composer temporary_composer = context_->composer();
    ApplyCompositionMode(input.key().mode(), &temporary_composer);
    // Refer to this temporary composer in this method.
    return temporary_composer.GetInputMode();
  };

  // Check the current config and the current input status.
  bool is_full_width = false;
  switch (context_->GetConfig().space_character_form()) {
    case config::Config::FUNDAMENTAL_INPUT_MODE: {
      const transliteration::TransliterationType input_mode = get_input_mode();
      if (transliteration::T13n::IsInHalfAsciiTypes(input_mode) ||
          transliteration::T13n::IsInHalfKatakanaTypes(input_mode)) {
        is_full_width = false;
      } else {
        is_full_width = true;
      }
      break;
    }
    case config::Config::FUNDAMENTAL_FULL_WIDTH:
      is_full_width = true;
      break;
    case config::Config::FUNDAMENTAL_HALF_WIDTH:
      is_full_width = false;
      break;
    default:
      LOG(WARNING) << "Unknown input mode";
      is_full_width = false;
      break;
  }

  return is_full_width;
}

bool Session::InsertSpace(commands::Command* command) {
  if (IsFullWidthInsertSpace(command->input())) {
    return InsertSpaceFullWidth(command);
  } else {
    return InsertSpaceHalfWidth(command);
  }
}

bool Session::InsertSpaceToggled(commands::Command* command) {
  if (IsFullWidthInsertSpace(command->input())) {
    return InsertSpaceHalfWidth(command);
  } else {
    return InsertSpaceFullWidth(command);
  }
}

bool Session::InsertSpaceHalfWidth(commands::Command* command,
                                   bool allow_pass_through) {
  if (!(context_->state() &
        (ImeContext::PRECOMPOSITION | ImeContext::COMPOSITION |
         ImeContext::CONVERSION))) {
    return DoNothing(command);
  }

  if (context_->state() == ImeContext::PRECOMPOSITION) {
    // TODO(komatsu): This is a hack to work around the problem with
    // the inconsistency between TestSendKey and SendKey.
    if (allow_pass_through && IsPureSpaceKey(command->input().key())) {
      return EchoBackAndClearUndoContext(command);
    }
    // UndoContext will be cleared in |InsertCharacter| in this case.
  }

  const bool has_mode = command->input().key().has_mode();
  const commands::CompositionMode mode = command->input().key().mode();
  command->mutable_input()->clear_key();
  commands::KeyEvent* key_event = command->mutable_input()->mutable_key();
  key_event->set_key_code(' ');
  key_event->set_key_string(" ");
  key_event->set_input_style(commands::KeyEvent::DIRECT_INPUT);
  if (has_mode) {
    key_event->set_mode(mode);
  }
  return InsertCharacter(command);
}

bool Session::InsertSpaceFullWidth(commands::Command* command) {
  if (!(context_->state() &
        (ImeContext::PRECOMPOSITION | ImeContext::COMPOSITION |
         ImeContext::CONVERSION))) {
    return DoNothing(command);
  }

  if (context_->state() == ImeContext::PRECOMPOSITION) {
    // UndoContext will be cleared in |InsertCharacter| in this case.

    // TODO(komatsu): make sure if
    // |context_->mutable_converter()->Reset()| is necessary here.
    context_->mutable_converter()->Reset();
  }

  const bool has_mode = command->input().key().has_mode();
  const commands::CompositionMode mode = command->input().key().mode();
  command->mutable_input()->clear_key();
  commands::KeyEvent* key_event = command->mutable_input()->mutable_key();
  key_event->set_key_code(' ');
  key_event->set_key_string("　");  // full-width space
  key_event->set_input_style(commands::KeyEvent::DIRECT_INPUT);
  if (has_mode) {
    key_event->set_mode(mode);
  }
  return InsertCharacter(command);
}

bool Session::TryCancelConvertReverse(commands::Command* command) {
  // If source_text is set, it usually means this session started by a
  // reverse conversion.
  if (context_->composer().source_text().empty()) {
    return false;
  }
  CommitSourceTextDirectly(command);
  return true;
}

bool Session::EditCancelOnPasswordField(commands::Command* command) {
  if (context_->composer().GetInputFieldType() != commands::Context::PASSWORD) {
    return false;
  }

  // In password mode, we should commit preedit and close keyboard
  // on Android.
  // TODO(matsuzakit): Remove this trick. b/5955618
  if (context_->composer().source_text().empty()) {
    CommitCompositionDirectly(command);
  } else {
    // Commits original text of reverse conversion.
    CommitSourceTextDirectly(command);
  }
  // Passes the key event through to MozcService.java
  // to continue the processes which are invoked by cancel operation.
  command->mutable_output()->set_consumed(false);

  return true;
}

bool Session::EditCancel(commands::Command* command) {
  DiscardPendingDirectCommitLearning(
      "edit_cancel_after_direct_commit_learning");

  ClearPendingRerankedPreeditCommitAfterConvertCancel();

  if (EditCancelOnPasswordField(command)) {
    return true;
  }

  command->mutable_output()->set_consumed(true);

  TryCancelConvertReverse(command);

  SetStateToPredompositionAndCancel(context_.get());
  ClearLiveConversionState();
  Output(command);
  return true;
}

bool Session::EditCancelAndIMEOff(commands::Command* command) {
  DiscardPendingDirectCommitLearning(
      "edit_cancel_and_ime_off_after_direct_commit_learning");

  ClearPendingRerankedPreeditCommitAfterConvertCancel();

  if (EditCancelOnPasswordField(command)) {
    return true;
  }

  if (!(context_->state() &
        (ImeContext::PRECOMPOSITION | ImeContext::COMPOSITION |
         ImeContext::CONVERSION))) {
    return DoNothing(command);
  }

  command->mutable_output()->set_consumed(true);

  TryCancelConvertReverse(command);

  ClearUndoContext();

  // Reset the context.
  context_->mutable_converter()->Reset();

  SetSessionState(ImeContext::DIRECT, context_.get());
  ClearLiveConversionState();
  Output(command);
  return true;
}

bool Session::CommitInternal(commands::Command* command,
                             bool trigger_zero_query_suggest) {
  if (!(context_->state() &
        (ImeContext::COMPOSITION | ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);

  PushUndoContext();

  if (context_->state() == ImeContext::COMPOSITION) {
    const bool mark_preedit_as_reranked =
        ShouldMarkPreeditCommitAsRerankedAfterConvertCancel();
    std::vector<std::string> segment_keys;
    if (mark_preedit_as_reranked) {
      segment_keys = pending_reranked_preedit_commit_segment_keys_;
    }
    ClearPendingRerankedPreeditCommitAfterConvertCancel();
    context_->mutable_converter()->CommitPreedit(
        context_->composer(), command->input().context(),
        mark_preedit_as_reranked, segment_keys);
  } else {  // ImeContext::CONVERSION
    ClearPendingRerankedPreeditCommitAfterConvertCancel();
    KeepZenzCommitSegments();
    context_->mutable_converter()->Commit(context_->composer(),
                                          command->input().context());
  }

  SetSessionState(ImeContext::PRECOMPOSITION, context_.get());

  if (trigger_zero_query_suggest) {
    Suggest(command->input());
  }

  Output(command);
  // Copy the previous output for Undo.
  *context_->mutable_output() = command->output();

  ClearLiveConversionState();
  return true;
}

void Session::SettleZenzCheck(commands::Command* shown) {
  if (!pending_zenz_live_.pending) {
    return;
  }
  const bool space = pending_zenz_live_.space;
  // At most until the check would give way anyway: Space's wait, or the
  // held display's limit (from when the display was held).
  const absl::Time from = !space && held_live_conversion_display_.has_value()
                              ? held_live_conversion_display_->since
                              : pending_zenz_live_.issued_at;
  const absl::Duration limit = absl::Milliseconds(
      space ? kZenzVerifyOnSpaceWaitMsec : kZenzLiveHoldMaxMsec);
  const absl::Time deadline =
      absl::Now() +
      std::max(limit - (Clock::GetAbslTime() - from), absl::ZeroDuration());
  ZenzDebugOutput("[zenz] the operation waits for the check");
  commands::Command scratch;
  commands::Command* const output = shown != nullptr ? shown : &scratch;
  while (pending_zenz_live_.pending) {
    if (zenz_live_corrector_ != nullptr && pending_zenz_live_.submitted) {
      zenz_live_corrector_->WaitForResult(pending_zenz_live_.generation,
                                          deadline);
    }
    output->clear_output();
    AdvancePendingZenzLiveCorrection(output,
                                     /*refresh_output_on_submit=*/false);
    if (pending_zenz_live_.pending && absl::Now() >= deadline) {
      ZenzDebugOutput("[zenz] waited too long: Mozc's text");
      output->clear_output();
      if (pending_zenz_live_.space) {
        FinishZenzVerifyOnSpace(output, "", "zenz_verify_space_timeout");
      } else {
        CancelPendingZenzLiveCorrection();
        OutputCurrentLiveConversionAfterZenzStop(output,
                                                 "zenz_hold_timeout_on_commit");
      }
      break;
    }
  }
  held_live_conversion_display_.reset();
  if (shown == nullptr && scratch.output().has_preedit()) {
    settled_zenz_check_output_ = scratch.output();
  }
}

void Session::OutputSettledZenzCheckIfNone(commands::Command* command) {
  std::optional<commands::Output> settled =
      std::move(settled_zenz_check_output_);
  settled_zenz_check_output_.reset();
  if (!settled.has_value() || command->output().has_preedit() ||
      command->output().has_result() ||
      command->output().has_candidate_window() ||
      !(context_->state() &
        (ImeContext::COMPOSITION | ImeContext::CONVERSION))) {
    return;
  }
  // The operation gave no text, but the check's end changed what is shown:
  // give that, so that the screen does not wait for the check's timer.
  settled->MergeFrom(command->output());
  settled->clear_callback();
  if (command->output().has_callback()) {
    *settled->mutable_callback() = command->output().callback();
  }
  *command->mutable_output() = *std::move(settled);
}

void Session::OutputShownWhileZenzChecks(commands::Command* command) {
  // While Zenz checks, or while its fix is shown (also when Mozc cannot
  // write it, and nothing is checked): the converter's text is Mozc's.
  if ((!pending_zenz_live_.pending && !HasVisibleZenzLiveCorrection() &&
       !IsLiveDisplayHeldForDeletion()) ||
      !live_conversion_active_ ||
      context_->state() != ImeContext::CONVERSION) {
    return;
  }
  const bool consumed = command->output().consumed();
  command->clear_output();
  OutputShownLiveConversion(command);
  OutputMode(command);
  command->mutable_output()->set_consumed(consumed);
  if (pending_zenz_live_.pending) {
    AttachZenzLiveCorrectionPollCallback(command);
  }
}

bool Session::ZenzCheckWaitsForCommand(
    const commands::SessionCommand::CommandType type) {
  switch (type) {
    // Commits the conversion: a click elsewhere, the app losing focus, the
    // IME turned off.
    case commands::SessionCommand::SUBMIT:
    case commands::SessionCommand::TURN_OFF_IME:
    // Moves among the candidates of the conversion.
    case commands::SessionCommand::CONVERT_PREV_PAGE:
    case commands::SessionCommand::CONVERT_NEXT_PAGE:
      return true;
    // The rest neither commit the conversion nor move in it: they change the
    // reading, leave the conversion (the list shown, the kana typed), or
    // change neither (see ZenzCheckKeptByCommand).
    default:
      return false;
  }
}

bool Session::ZenzCheckKeptByCommand(
    const commands::SessionCommand::CommandType type) {
  switch (type) {
    // Queries and the check's own timer.
    case commands::SessionCommand::NONE:
    case commands::SessionCommand::GET_STATUS:
    case commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION:
    case commands::SessionCommand::RESUME_COMMAND_SEQUENCE:
    // The input mode, the field and the like: the conversion stays as it is
    // shown.  (The Mac switches the mode by this command and does not show
    // its output.)
    case commands::SessionCommand::SWITCH_COMPOSITION_MODE:
    case commands::SessionCommand::SWITCH_INPUT_FIELD_TYPE:
    case commands::SessionCommand::TURN_ON_IME:
    case commands::SessionCommand::STOP_KEY_TOGGLING:
    // Undo while composing has nothing to undo: Undo's text was committed
    // before the composition.
    case commands::SessionCommand::UNDO:
    case commands::SessionCommand::PIN_CANDIDATE:
    case commands::SessionCommand::UNPIN_CANDIDATE:
    case commands::SessionCommand::RECONVERT_SELECTION_OR_INSERT_SPACE:
      return true;
    default:
      return false;
  }
}

bool Session::ZenzCheckWaitsForKey(
    const keymap::ConversionState::Commands key_command,
    const commands::KeyEvent& key) const {
  switch (key_command) {
    // Commits the conversion, all or its first segment.
    case keymap::ConversionState::COMMIT:
    case keymap::ConversionState::COMMIT_SEGMENT:
    case keymap::ConversionState::IME_OFF:
    case keymap::ConversionState::INSERT_SPACE:
    case keymap::ConversionState::INSERT_ALTERNATE_SPACE:
    case keymap::ConversionState::INSERT_HALF_SPACE:
    case keymap::ConversionState::INSERT_FULL_SPACE:
    // Moves among the segments and the candidates of the conversion.
    case keymap::ConversionState::SEGMENT_FOCUS_LEFT:
    case keymap::ConversionState::SEGMENT_FOCUS_RIGHT:
    case keymap::ConversionState::SEGMENT_FOCUS_FIRST:
    case keymap::ConversionState::SEGMENT_FOCUS_LAST:
    case keymap::ConversionState::SEGMENT_WIDTH_EXPAND:
    case keymap::ConversionState::SEGMENT_WIDTH_SHRINK:
    case keymap::ConversionState::CONVERT_NEXT_PAGE:
    case keymap::ConversionState::CONVERT_PREV_PAGE:
    case keymap::ConversionState::CONVERT_PREV:
    // Space and the arrows: the candidates of the checked text, from Zenz's
    // fix when it is shown.
    case keymap::ConversionState::CONVERT_NEXT:
    // The input mode by a key makes the live text an ordinary conversion,
    // which is shown (the SWITCH_COMPOSITION_MODE command leaves the live
    // text as it is, and does not wait).
    case keymap::ConversionState::TOGGLE_ALPHANUMERIC_MODE:
    case keymap::ConversionState::COMPOSITION_MODE_HIRAGANA:
    case keymap::ConversionState::COMPOSITION_MODE_FULL_KATAKANA:
    case keymap::ConversionState::COMPOSITION_MODE_HALF_KATAKANA:
    case keymap::ConversionState::COMPOSITION_MODE_FULL_ALPHANUMERIC:
    case keymap::ConversionState::COMPOSITION_MODE_HALF_ALPHANUMERIC:
      return true;
    // Shift+letter commits the text first (where it is set to).
    case keymap::ConversionState::INSERT_CHARACTER:
      return ShouldCommitLiveConversionBeforeShiftAsciiInput(
          context_->GetConfig(), context_->composer(), key);
    // The rest change the reading (letters, Backspace) or leave the
    // conversion (Escape, Tab's prediction, the kana forms of the reading).
    default:
      return false;
  }
}

bool Session::PromoteVisibleZenzFixToConversion() {
  if (!HasVisibleZenzLiveCorrection() || zenz_live_value_.empty()) {
    return false;
  }
  SurfacePrefixConstraint constraint;
  constraint.prefix = zenz_live_value_;
  SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
  // With the live conversion's preferences: when Mozc cannot write the fix,
  // the converter falls back to the live text Zenz checked, not to another
  // conversion nobody checked.
  const bool converted =
      context_->mutable_converter()->ConvertWithSurfacePrefix(
          context_->composer(), context_->client_context(),
          LiveConversionPreferences(), constraint, &outcome);
  ZenzDebugOutput(absl::StrCat(
      "[zenz] fix kept for the conversion applied=",
      ZenzBool(converted && outcome == SurfacePrefixOutcome::kApplied)));
  if (converted && outcome == SurfacePrefixOutcome::kApplied) {
    // The fix is now the conversion the user works on.  Picking Mozc's
    // words from its candidates corrects this text only: it turns nothing
    // down (Ctrl+Delete does, on the live text).
    return true;
  }
  // Mozc cannot write the fix: Mozc's live text, which Zenz checked.
  return false;
}

void Session::PromoteLiveConversionForConversionCommand() {
  if (!live_conversion_active_ ||
      context_->state() != ImeContext::CONVERSION) {
    return;
  }
  // As the page keys do (see SendKeyConversionState): the fix shown is kept
  // when Mozc can write it, else Mozc's live text, which Zenz checked.
  PromoteVisibleZenzFixToConversion();
  ClearZenzLiveCorrectionState();
  live_conversion_active_ = false;
  context_->mutable_converter()->SetCandidateListVisible(true);
}

bool Session::CommitShownZenzFixForKey(
    const keymap::ConversionState::Commands key_command,
    const keymap::CommandSequence& sequence, commands::Command* command) {
  bool space = false;
  bool full_width = false;
  switch (key_command) {
    // Mozc's segments do not hold the fix: the first segment of the shown
    // text cannot be committed alone, and Mozc's would be a text nobody
    // sees.  The whole shown text is committed, as Enter does.
    case keymap::ConversionState::COMMIT_SEGMENT:
      break;
    case keymap::ConversionState::INSERT_SPACE:
      space = true;
      full_width = IsFullWidthInsertSpace(command->input());
      break;
    case keymap::ConversionState::INSERT_ALTERNATE_SPACE:
      space = true;
      full_width = !IsFullWidthInsertSpace(command->input());
      break;
    case keymap::ConversionState::INSERT_HALF_SPACE:
      space = true;
      break;
    case keymap::ConversionState::INSERT_FULL_SPACE:
      space = true;
      full_width = true;
      break;
    default:
      return false;
  }
  if (!CommitZenzDroppedShown(command) &&
      !(HasVisibleZenzLiveCorrection() &&
        CommitZenzLiveCorrectionResult(command))) {
    return false;
  }
  if (space) {
    // The space follows the text, as after a conversion's commit.
    RefreshClientContextAfterCommitForNextInput(*command);
    ClearUndoContext();
    commands::KeyEvent key;
    key.set_key_code(' ');
    key.set_key_string(full_width ? "　" : " ");
    key.set_input_style(commands::KeyEvent::DIRECT_INPUT);
    if (command->input().key().has_mode()) {
      key.set_mode(command->input().key().mode());
    }
    context_->mutable_composer()->InsertCharacterKeyEvent(key);
    CommitCompositionDirectly(command);
  }
  if (sequence.size() == 1) {
    return true;
  }
  const commands::Output commit_output = command->output();
  keymap::CommandSequence remaining(sequence.begin() + 1, sequence.end());
  return ExecuteCommandSequenceWithInitialOutput(remaining, &commit_output,
                                                 command);
}

bool Session::Commit(commands::Command* command) {
  if (CommitZenzDroppedShown(command) ||
      CommitZenzLiveCorrectionResult(command)) {
    return true;
  }

  return CommitInternal(command,
                        context_->GetRequest().zero_query_suggestion());
}

bool Session::CommitNotTriggeringZeroQuerySuggest(commands::Command* command) {
  return CommitInternal(command, false);
}

bool Session::CommitHead(size_t count, commands::Command* command) {
  if (!(context_->state() &
        (ImeContext::COMPOSITION | ImeContext::PRECOMPOSITION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);

  // TODO(yamaguchi): Support undo feature.
  ClearUndoContext();

  size_t committed_size;
  context_->mutable_converter()->CommitHead(count, context_->composer(),
                                            &committed_size);
  context_->mutable_composer()->DeleteRange(0, committed_size);
  Output(command);
  return true;
}

bool Session::CommitFirstSuggestion(commands::Command* command) {
  const bool active_live_suggestion =
      context_->state() == ImeContext::CONVERSION && live_conversion_active_ &&
      context_->GetConfig().use_live_conversion();
  if (!(context_->state() == ImeContext::COMPOSITION ||
        context_->state() == ImeContext::PRECOMPOSITION ||
        active_live_suggestion)) {
    return DoNothing(command);
  }

  // The live converter and the passive suggestion have different owners.
  // Never mutate either owner until the displayed suggestion has committed.
  const bool has_live_snapshot = active_live_suggestion;
  auto preserve_output_on_failure = [&]() {
    if (!has_live_snapshot) {
      return DoNothing(command);
    }
    // A failed physical key must re-publish the actual visible preedit, not
    // the hidden live converter's candidate list.
    return OutputShownLiveConversion(command);
  };
  const ImeContext* suggestion_context = context_.get();
  if (has_live_snapshot) {
    const commands::CandidateWindow& window =
        live_conversion_suggestion_candidate_window_;
    suggestion_context = live_conversion_suggestion_context_.get();
    if (!IsPassiveLiveSuggestionCandidateWindow(window) ||
        suggestion_context == nullptr ||
        suggestion_context->composer().GetQueryForConversion() !=
            context_->composer().GetQueryForConversion()) {
      return preserve_output_on_failure();
    }
    commands::Output snapshot_output;
    suggestion_context->converter().FillOutput(
        suggestion_context->composer(), &snapshot_output);
    if (!snapshot_output.has_candidate_window() ||
        !HaveSamePassiveSuggestionCandidates(
            window, snapshot_output.candidate_window())) {
      return preserve_output_on_failure();
    }
  }

  // Commit on a detached converter. EngineConverter::CommitSuggestionByIndex()
  // can fail after changing its internal result/state; on failure we must keep
  // the original reading, candidate list, live state and Undo.
  if (suggestion_context == nullptr ||
      !suggestion_context->converter().CheckState(
          EngineConverterInterface::SUGGESTION)) {
    return preserve_output_on_failure();
  }
  auto committed_context = std::make_unique<ImeContext>(*suggestion_context);
  constexpr int kFirstIndex = 0;
  size_t committed_key_size = 0;
  if (!committed_context->mutable_converter()->CommitSuggestionByIndex(
          kFirstIndex, committed_context->composer(),
          command->input().context(), &committed_key_size)) {
    return preserve_output_on_failure();
  }

  // Only a successful commit is a user decision. Keep an unmodified snapshot
  // for Undo.
  if (has_live_snapshot) {
    auto undo_context = std::make_unique<ImeContext>(*suggestion_context);
    ClearLiveConversionState();
    context_ = std::move(undo_context);
  }
  command->mutable_output()->set_consumed(true);
  PushUndoContext();

  context_ = std::move(committed_context);
  SetSessionState(ImeContext::PRECOMPOSITION, context_.get());

  // Get suggestion if zero_query_suggestion is set.
  // zero_query_suggestion is usually set where the client is a mobile.
  if (context_->GetRequest().zero_query_suggestion()) {
    Suggest(command->input());
  }

  Output(command);
  // Copy the previous output for Undo.
  *context_->mutable_output() = command->output();
  return true;
}

bool Session::CommitSegment(commands::Command* command) {
  if (!(context_->state() & (ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);

  PushUndoContext();

  size_t size;
  KeepZenzCommitSegments();
  KeepZenzTurnDownBeforePartialCommit();
  context_->mutable_converter()->CommitFirstSegment(
      context_->composer(), command->input().context(), &size);
  if (size > 0) {
    // Delete the key characters of the first segment from the preedit.
    context_->mutable_composer()->DeleteRange(0, size);
    // The number of segments should be more than one.
    DCHECK_GT(context_->composer().GetLength(), 0);
  }

  if (!context_->converter().IsActive()) {
    // If the converter is not active (ie. the segment size was one.),
    // the state should be switched to precomposition.
    SetSessionState(ImeContext::PRECOMPOSITION, context_.get());

    // Get suggestion if zero_query_suggestion is set.
    // zero_query_suggestion is usually set where the client is a mobile.
    if (context_->GetRequest().zero_query_suggestion()) {
      Suggest(command->input());
    }
  }
  Output(command);
  // Copy the previous output for Undo.
  *context_->mutable_output() = command->output();
  return true;
}

void Session::CommitHeadToFocusedSegmentsInternal(
    const commands::Context& context) {
  size_t size;
  KeepZenzCommitSegments();
  KeepZenzTurnDownBeforePartialCommit();
  context_->mutable_converter()->CommitHeadToFocusedSegments(
      context_->composer(), context, &size);
  if (size > 0) {
    // Delete the key characters of the first segment from the preedit.
    context_->mutable_composer()->DeleteRange(0, size);
    // The number of segments should be more than one.
    DCHECK_GT(context_->composer().GetLength(), 0);
  }
}

void Session::CommitCompositionDirectly(commands::Command* command) {
  const std::string composition = context_->composer().GetQueryForConversion();
  const std::string conversion = context_->composer().GetStringForSubmission();
  CommitStringDirectly(composition, conversion, command);
}

void Session::CommitSourceTextDirectly(commands::Command* command) {
  // We cannot use a reference since composer will be cleared on
  // CommitStringDirectly.
  absl::string_view copied_source_text = context_->composer().source_text();
  CommitStringDirectly(copied_source_text, copied_source_text, command);
}

void Session::CommitRawTextDirectly(commands::Command* command) {
  const std::string raw_text = context_->composer().GetRawString();
  CommitStringDirectly(raw_text, raw_text, command);
}

void Session::CommitStringDirectly(absl::string_view key,
                                   absl::string_view preedit,
                                   commands::Command* command) {
  if (key.empty() || preedit.empty()) {
    return;
  }

  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->Reset();

  commands::Result* result = command->mutable_output()->mutable_result();
  DCHECK(result != nullptr);
  result->set_type(commands::Result::STRING);
  result->mutable_key()->append(key);
  result->mutable_value()->append(preedit);
  SetSessionState(ImeContext::PRECOMPOSITION, context_.get());

  // Get suggestion if zero_query_suggestion is set.
  // zero_query_suggestion is usually set where the client is a mobile.
  if (context_->GetRequest().zero_query_suggestion()) {
    Suggest(command->input());
  }

  Output(command);
}

namespace {
bool SuppressSuggestion(const commands::Input& input) {
  if (!input.has_context()) {
    return false;
  }
  if (input.context().has_suppress_suggestion() &&
      input.context().suppress_suggestion()) {
    return true;
  }
  // If the target input field is in Chrome's Omnibox or Google
  // search box, the suggest window is hidden.
  for (size_t i = 0; i < input.context().experimental_features_size(); ++i) {
    const std::string& feature = input.context().experimental_features(i);
    if (feature == "chrome_omnibox" || feature == "google_search_box") {
      return true;
    }
  }
  return false;
}

bool IsAsciiUpperAlpha(const char c) {
  return 'A' <= c && c <= 'Z';
}

bool IsAsciiLowerAlpha(const char c) {
  return 'a' <= c && c <= 'z';
}

bool LooksLikeShiftedAsciiRomanizedSuggestionContext(
    const composer::Composer& composer) {
  const transliteration::TransliterationType input_mode =
      composer.GetInputMode();
  if (input_mode == transliteration::HALF_ASCII ||
      input_mode == transliteration::FULL_ASCII) {
    return false;
  }

  const std::string raw = composer.GetRawString();
  if (raw.size() < 3 || !IsAsciiUpperAlpha(raw[0]) ||
      !IsAsciiUpperAlpha(raw[1])) {
    return false;
  }

  bool has_lower_alpha = false;
  for (const char c : raw) {
    if (static_cast<unsigned char>(c) >= 0x80) {
      return false;
    }
    if (IsAsciiLowerAlpha(c)) {
      has_lower_alpha = true;
    }
  }
  if (!has_lower_alpha) {
    return false;
  }

  // Example:
  //   raw     = "AIde"
  //   preedit = "AI + Japanese text"
  //
  // This is the ambiguity caused by the shifted ASCII sequence being reverted
  // to Japanese input.  When dictionary suggest is disabled, do not surface the
  // raw ASCII rescue candidate automatically.
  return raw != composer.GetStringForPreedit();
}

bool ShouldSuppressShiftedAsciiAutoSuggestion(
    const config::Config& config,
    const composer::Composer& composer) {
  if (config.use_dictionary_suggest()) {
    return false;
  }
  return composer.is_in_shifted_ascii_revert_context() ||
         LooksLikeShiftedAsciiRomanizedSuggestionContext(composer);
}
}  // namespace

bool Session::Suggest(const commands::Input& input) {
  composition_holds_passive_suggestion_ = false;

  if (SuppressSuggestion(input)) {
    return false;
  }

  if (ShouldSuppressShiftedAsciiAutoSuggestion(context_->GetConfig(),
                                               context_->composer())) {
    live_conversion_suggestion_candidate_window_.Clear();
    live_conversion_suggestion_context_.reset();
    return false;
  }

  // |request_suggestion| is not supposed to always ensure suppressing
  // suggestion since this field is used for performance improvement
  // by skipping interim suggestions.  However, the implementation of
  // EngineConverter::Suggest does not perform suggest
  // whenever this flag is on.  So the caller should consider whether
  // this flag should be set or not.  Because the original logic was
  // implemented in Session::InserCharacter, we check the input.type()
  // is SEND_KEY assuming SEND_KEY results InsertCharacter (in most
  // cases).
  //
  // TODO(komatsu): Move the logic into EngineConverter.
  if (input.has_request_suggestion() &&
      input.type() == commands::Input::SEND_KEY) {
    ConversionPreferences conversion_preferences =
        context_->converter().conversion_preferences();
    conversion_preferences.request_suggestion = input.request_suggestion();
    return context_->mutable_converter()->Suggest(
        context_->composer(), input.context(), conversion_preferences);
  }

  return context_->mutable_converter()->Suggest(context_->composer(),
                                                input.context());
}

bool Session::CaptureVisiblePassiveSuggestionSnapshot(
    PassiveSuggestionSnapshot* snapshot) const {
  DCHECK(snapshot);

  snapshot->candidate_window.Clear();
  snapshot->context.reset();

  auto capture_live_snapshot =
      [&](const commands::CandidateWindow& candidate_window,
          const ImeContext* suggestion_context) {
        if (!IsPassiveLiveSuggestionCandidateWindow(candidate_window) ||
            suggestion_context == nullptr ||
            suggestion_context->composer().GetQueryForConversion() !=
                context_->composer().GetQueryForConversion()) {
          return false;
        }

        commands::Output suggestion_output;
        suggestion_context->converter().FillOutput(
            suggestion_context->composer(), &suggestion_output);
        if (!suggestion_output.has_candidate_window() ||
            !HaveSamePassiveSuggestionCandidates(
                candidate_window, suggestion_output.candidate_window())) {
          return false;
        }

        snapshot->candidate_window = candidate_window;
        snapshot->context =
            std::make_unique<ImeContext>(*suggestion_context);
        return true;
      };

  if (live_conversion_active_ &&
      capture_live_snapshot(
          live_conversion_suggestion_candidate_window_,
          live_conversion_suggestion_context_.get())) {
    return true;
  }

  // While live conversion is active, only a live suggestion snapshot can be
  // visible.  The real converter may still retain a suggestion for an earlier
  // reading, which must NEVER be resurrected as a HOLD result.
  if (live_conversion_active_) {
    return false;
  }

  commands::Output current_output;
  context_->converter().FillOutput(context_->composer(), &current_output);
  if (!current_output.has_candidate_window() ||
      !IsPassiveLiveSuggestionCandidateWindow(
          current_output.candidate_window())) {
    return false;
  }

  snapshot->candidate_window = current_output.candidate_window();
  snapshot->context = std::make_unique<ImeContext>(*context_);
  return true;
}

bool Session::AttachPassiveSuggestionSnapshot(
    const commands::Input& input,
    PassiveSuggestionSnapshot* snapshot,
    commands::Output* output) {
  DCHECK(snapshot);
  DCHECK(output);

  output->clear_candidate_window();

  if (!IsPassiveLiveSuggestionCandidateWindow(snapshot->candidate_window) ||
      snapshot->context == nullptr) {
    return false;
  }

  if (SuppressSuggestion(input) ||
      ShouldSuppressShiftedAsciiAutoSuggestion(
          context_->GetConfig(), context_->composer())) {
    snapshot->candidate_window.Clear();
    snapshot->context.reset();
    return false;
  }

  // The converter candidate state remains the exact state that produced the
  // displayed IDs. Only Composer follows the user's newer unresolved Roman
  // input. This lets FillOutput and candidate submission use the current
  // composition without running prediction again.
  *snapshot->context->mutable_composer() = context_->composer();
  snapshot->context->set_state(ImeContext::COMPOSITION);

  commands::Output suggestion_output;
  snapshot->context->converter().FillOutput(
      snapshot->context->composer(), &suggestion_output);
  if (!suggestion_output.has_candidate_window() ||
      !HaveSamePassiveSuggestionCandidates(
          snapshot->candidate_window,
          suggestion_output.candidate_window())) {
    snapshot->candidate_window.Clear();
    snapshot->context.reset();
    return false;
  }

  *output->mutable_candidate_window() = snapshot->candidate_window;
  return true;
}

bool Session::FocusDisplayedPassiveSuggestion(commands::Command* command) {
  DCHECK(command);

  // Ordinary (non-live) HOLD keeps the real converter in SUGGESTION state.
  // Promote that exact list directly instead of calling Predict() with the
  // newer pending-Roman composer.
  if (composition_holds_passive_suggestion_ &&
      context_->state() == ImeContext::COMPOSITION &&
      context_->converter().CheckState(EngineConverterInterface::SUGGESTION)) {
    commands::Output current_output;
    context_->converter().FillOutput(context_->composer(), &current_output);
    if (current_output.has_candidate_window() &&
        IsPassiveLiveSuggestionCandidateWindow(
            current_output.candidate_window()) &&
        current_output.candidate_window().candidate_size() > 0 &&
        current_output.candidate_window().candidate(0).has_id()) {
      const int first_id =
          current_output.candidate_window().candidate(0).id();
      if (context_->mutable_converter()
              ->FocusSuggestionCandidateWithoutPrediction(first_id)) {
        composition_holds_passive_suggestion_ = false;
        command->mutable_output()->set_consumed(true);
        SetSessionState(ImeContext::CONVERSION, context_.get());
        Output(command);
        return true;
      }
    }

    // If the held state is no longer internally serviceable, fail open to the
    // ordinary prediction path instead of repeatedly treating it as held.
    composition_holds_passive_suggestion_ = false;
  }

  const commands::CandidateWindow* candidate_window = nullptr;
  const ImeContext* suggestion_context = nullptr;

  // A newly generated live suggestion is just as authoritative as a held one.
  // Both must focus the same candidate list that was actually displayed.
  if (live_conversion_active_ &&
      IsPassiveLiveSuggestionCandidateWindow(
          live_conversion_suggestion_candidate_window_)) {
    candidate_window = &live_conversion_suggestion_candidate_window_;
    suggestion_context = live_conversion_suggestion_context_.get();
  }

  if (candidate_window == nullptr || suggestion_context == nullptr ||
      candidate_window->candidate_size() == 0 ||
      !candidate_window->candidate(0).has_id() ||
      !suggestion_context->converter().CheckState(
          EngineConverterInterface::SUGGESTION) ||
      suggestion_context->composer().GetQueryForConversion() !=
          context_->composer().GetQueryForConversion()) {
    return false;
  }

  commands::Output snapshot_output;
  suggestion_context->converter().FillOutput(
      suggestion_context->composer(), &snapshot_output);
  if (!snapshot_output.has_candidate_window() ||
      !HaveSamePassiveSuggestionCandidates(
          *candidate_window, snapshot_output.candidate_window())) {
    return false;
  }

  const int first_id = candidate_window->candidate(0).id();
  auto focused_context = std::make_unique<ImeContext>(*suggestion_context);
  if (!focused_context->mutable_converter()
           ->FocusSuggestionCandidateWithoutPrediction(first_id)) {
    return false;
  }

  // AttachPassiveSuggestionSnapshot() has already advanced the snapshot
  // Composer to the user's current composition, including the unresolved Roman
  // suffix.  Therefore Cancel can still return to the current input rather than
  // rolling the Composer back to the older suggestion query.

  command->mutable_output()->set_consumed(true);
  composition_holds_passive_suggestion_ = false;
  ClearLiveConversionState();
  context_ = std::move(focused_context);
  SetSessionState(ImeContext::CONVERSION, context_.get());
  Output(command);
  return true;
}

bool Session::AttachLiveConversionSuggestionCandidateWindow(
    const commands::Input& input, commands::Output* output) {
  DCHECK(output);

  // Output() from live conversion may contain the real CONVERSION candidate
  // window.  Only the passive SUGGESTION window built below is allowed to
  // remain on live-conversion output; otherwise the renderer would show the
  // ordinary conversion candidate list without an explicit Space/Down action.
  live_conversion_suggestion_candidate_window_.Clear();
  live_conversion_suggestion_context_.reset();
  output->clear_candidate_window();

  if (SuppressSuggestion(input)) {
    return false;
  }

  if (ShouldSuppressShiftedAsciiAutoSuggestion(context_->GetConfig(),
                                               context_->composer())) {
    live_conversion_suggestion_candidate_window_.Clear();
    live_conversion_suggestion_context_.reset();
    return false;
  }

  // Live conversion intentionally keeps the real converter in CONVERSION state
  // so that Space/Down can enter the normal conversion candidate list with a
  // single key press.  EngineConverter::Suggest(), however, is defined only for
  // COMPOSITION/SUGGESTION states and resets converter state while generating
  // candidates.  Build the passive suggestion window on a cloned context and
  // copy only candidate_window to the live-conversion output.  The real
  // converter state, live_conversion_active_, selected segment, and Zenz state
  // are left untouched.
  auto suggestion_context = std::make_unique<ImeContext>(*context_);
  if (suggestion_context->converter().IsActive()) {
    suggestion_context->mutable_converter()->Cancel();
  }
  suggestion_context->set_state(ImeContext::COMPOSITION);

  // Suggest from the reading the live conversion shows: a lone trailing "n"
  // counts as ん. The stored context keeps the composer as typed.
  const std::optional<composer::Composer> resolved_composer =
      ResolveLoneTrailingN(suggestion_context->composer());
  const composer::Composer& suggestion_composer =
      resolved_composer.has_value() ? *resolved_composer
                                    : suggestion_context->composer();

  bool has_suggestion = false;
  if (input.has_request_suggestion() &&
      input.type() == commands::Input::SEND_KEY) {
    ConversionPreferences conversion_preferences =
        suggestion_context->converter().conversion_preferences();
    conversion_preferences.request_suggestion = input.request_suggestion();
    has_suggestion =
        suggestion_context->mutable_converter()->SuggestWithPreferences(
            suggestion_composer, input.context(), conversion_preferences);
  } else {
    has_suggestion = suggestion_context->mutable_converter()->Suggest(
        suggestion_composer, input.context());
  }

  if (!has_suggestion) {
    return false;
  }

  commands::Output suggestion_output;
  suggestion_context->mutable_converter()->PopOutput(
      suggestion_context->composer(), &suggestion_output);

  if (!suggestion_output.has_candidate_window() ||
      suggestion_output.candidate_window().candidate_size() == 0) {
    return false;
  }

  live_conversion_suggestion_candidate_window_ =
      suggestion_output.candidate_window();
  live_conversion_suggestion_context_ = std::move(suggestion_context);
  *output->mutable_candidate_window() =
      live_conversion_suggestion_candidate_window_;
  return true;
}

bool Session::AttachCachedLiveConversionSuggestionCandidateWindow(
    commands::Output* output) {
  DCHECK(output);

  output->clear_candidate_window();

  if (ShouldSuppressShiftedAsciiAutoSuggestion(context_->GetConfig(),
                                               context_->composer())) {
    live_conversion_suggestion_candidate_window_.Clear();
    live_conversion_suggestion_context_.reset();
    return false;
  }

  const commands::CandidateWindow* candidate_window = nullptr;
  ImeContext* suggestion_context = nullptr;

  if (live_conversion_active_ &&
      IsPassiveLiveSuggestionCandidateWindow(
          live_conversion_suggestion_candidate_window_)) {
    candidate_window = &live_conversion_suggestion_candidate_window_;
    suggestion_context = live_conversion_suggestion_context_.get();
  }

  if (candidate_window == nullptr) {
    return false;
  }

  if (suggestion_context == nullptr ||
      suggestion_context->composer().GetQueryForConversion() !=
          context_->composer().GetQueryForConversion()) {
    if (live_conversion_active_) {
      live_conversion_suggestion_candidate_window_.Clear();
      live_conversion_suggestion_context_.reset();
    }
    return false;
  }

  commands::Output suggestion_snapshot;
  suggestion_context->converter().FillOutput(
      suggestion_context->composer(), &suggestion_snapshot);
  if (!suggestion_snapshot.has_candidate_window() ||
      !HaveSamePassiveSuggestionCandidates(
          *candidate_window, suggestion_snapshot.candidate_window())) {
    if (live_conversion_active_) {
      live_conversion_suggestion_candidate_window_.Clear();
      live_conversion_suggestion_context_.reset();
    }
    return false;
  }

  *output->mutable_candidate_window() = *candidate_window;
  return true;
}

bool Session::ConvertToTransliteration(
    commands::Command* command,
    const transliteration::TransliterationType type) {
  if (!(context_->state() &
        (ImeContext::CONVERSION | ImeContext::COMPOSITION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);

  if (!context_->mutable_converter()->ConvertToTransliteration(
          context_->composer(), type)) {
    return false;
  }
  // An explicit transliteration supersedes the running Zenz check.
  CancelPendingZenzLiveCorrection();
  SetSessionState(ImeContext::CONVERSION, context_.get());
  Output(command);
  return true;
}

bool Session::ConvertToHiragana(commands::Command* command) {
  return ConvertToTransliteration(command, transliteration::HIRAGANA);
}

bool Session::ConvertToFullKatakana(commands::Command* command) {
  return ConvertToTransliteration(command, transliteration::FULL_KATAKANA);
}

bool Session::ConvertToHalfKatakana(commands::Command* command) {
  return ConvertToTransliteration(command, transliteration::HALF_KATAKANA);
}

bool Session::ConvertToFullASCII(commands::Command* command) {
  return ConvertToTransliteration(command, transliteration::FULL_ASCII);
}

bool Session::ConvertToHalfASCII(commands::Command* command) {
  return ConvertToTransliteration(command, transliteration::HALF_ASCII);
}

bool Session::SwitchKanaType(commands::Command* command) {
  if (!(context_->state() &
        (ImeContext::CONVERSION | ImeContext::COMPOSITION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);

  if (!context_->mutable_converter()->SwitchKanaType(context_->composer())) {
    return false;
  }
  CancelPendingZenzLiveCorrection();
  SetSessionState(ImeContext::CONVERSION, context_.get());
  Output(command);
  return true;
}

bool Session::DisplayAsHiragana(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  if (context_->state() == ImeContext::CONVERSION) {
    return ConvertToHiragana(command);
  } else {  // context_->state() == ImeContext::COMPOSITION
    CancelPendingZenzLiveCorrection();
    context_->mutable_composer()->SetOutputMode(transliteration::HIRAGANA);
    character_kind_chosen_ = true;
    OutputComposition(command);
    return true;
  }
}

bool Session::DisplayAsFullKatakana(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  if (context_->state() == ImeContext::CONVERSION) {
    return ConvertToFullKatakana(command);
  } else {  // context_->state() == ImeContext::COMPOSITION
    CancelPendingZenzLiveCorrection();
    context_->mutable_composer()->SetOutputMode(transliteration::FULL_KATAKANA);
    character_kind_chosen_ = true;
    OutputComposition(command);
    return true;
  }
}

bool Session::DisplayAsHalfKatakana(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  if (context_->state() == ImeContext::CONVERSION) {
    return ConvertToHalfKatakana(command);
  } else {  // context_->state() == ImeContext::COMPOSITION
    CancelPendingZenzLiveCorrection();
    context_->mutable_composer()->SetOutputMode(transliteration::HALF_KATAKANA);
    character_kind_chosen_ = true;
    OutputComposition(command);
    return true;
  }
}

bool Session::TranslateFullASCII(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  if (context_->state() == ImeContext::CONVERSION) {
    return ConvertToFullASCII(command);
  } else {  // context_->state() == ImeContext::COMPOSITION
    CancelPendingZenzLiveCorrection();
    context_->mutable_composer()->SetOutputMode(
        transliteration::T13n::ToggleFullAsciiTypes(
            context_->composer().GetOutputMode()));
    character_kind_chosen_ = true;
    OutputComposition(command);
    return true;
  }
}

bool Session::TranslateHalfASCII(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  if (context_->state() == ImeContext::CONVERSION) {
    return ConvertToHalfASCII(command);
  } else {  // context_->state() == ImeContext::COMPOSITION
    CancelPendingZenzLiveCorrection();
    context_->mutable_composer()->SetOutputMode(
        transliteration::T13n::ToggleHalfAsciiTypes(
            context_->composer().GetOutputMode()));
    character_kind_chosen_ = true;
    OutputComposition(command);
    return true;
  }
}

bool Session::CompositionModeHiragana(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  EnsureIMEIsOn();

  const composer::Composer& composer = context_->composer();
  const bool explicit_ascii_to_japanese =
      !composer.Empty() &&
      (composer.GetInputMode() == transliteration::HALF_ASCII ||
       composer.GetInputMode() == transliteration::FULL_ASCII);
  if (explicit_ascii_to_japanese) {
    // This is an intentional switch, unlike the automatic Shift-key return.
    // Do not re-interpret the preceding ASCII as an accidental Roman input.
    context_->mutable_composer()->SuppressLanguageAwareRawInput();
  }
  SwitchInputMode(transliteration::HIRAGANA, context_->mutable_composer());

  if (explicit_ascii_to_japanese) {
    // An old suggestion belongs to the previous input mode. Drop its semantic
    // candidate list together with any passive snapshot; never hide only its
    // renderer surface while keeping an obsolete clickable candidate ID.
    composition_holds_passive_suggestion_ = false;
    live_conversion_holds_passive_suggestion_ = false;
    live_conversion_suggestion_candidate_window_.Clear();
    live_conversion_suggestion_context_.reset();
    if (context_->converter().CheckState(
            EngineConverterInterface::SUGGESTION)) {
      context_->mutable_converter()->Cancel();
    }
  }

  OutputFromState(command);
  return true;
}

bool Session::CompositionModeFullKatakana(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  EnsureIMEIsOn();
  // The temporary mode should not be overridden.
  SwitchInputMode(transliteration::FULL_KATAKANA, context_->mutable_composer());
  OutputFromState(command);
  return true;
}

bool Session::CompositionModeHalfKatakana(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  EnsureIMEIsOn();
  // The temporary mode should not be overridden.
  SwitchInputMode(transliteration::HALF_KATAKANA, context_->mutable_composer());
  OutputFromState(command);
  return true;
}

bool Session::CompositionModeFullASCII(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  EnsureIMEIsOn();
  // The temporary mode should not be overridden.
  SwitchInputMode(transliteration::FULL_ASCII, context_->mutable_composer());
  OutputFromState(command);
  return true;
}

bool Session::CompositionModeHalfASCII(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  EnsureIMEIsOn();
  // The temporary mode should not be overridden.
  SwitchInputMode(transliteration::HALF_ASCII, context_->mutable_composer());
  OutputFromState(command);
  return true;
}

bool Session::CompositionModeSwitchKanaType(commands::Command* command) {
  if (context_->state() != ImeContext::PRECOMPOSITION) {
    return DoNothing(command);
  }

  command->mutable_output()->set_consumed(true);

  transliteration::TransliterationType current_type =
      context_->composer().GetInputMode();
  transliteration::TransliterationType next_type;

  switch (current_type) {
    case transliteration::HIRAGANA:
      next_type = transliteration::FULL_KATAKANA;
      break;

    case transliteration::FULL_KATAKANA:
      next_type = transliteration::HALF_KATAKANA;
      break;

    case transliteration::HALF_KATAKANA:
      next_type = transliteration::HIRAGANA;
      break;

    case transliteration::HALF_ASCII:
    case transliteration::FULL_ASCII:
      next_type = current_type;
      break;

    default:
      LOG(ERROR) << "Unknown input mode: " << current_type;
      // don't change input mode
      next_type = current_type;
      break;
  }

  // The temporary mode should not be overridden.
  SwitchInputMode(next_type, context_->mutable_composer());
  OutputFromState(command);
  return true;
}

bool Session::ConvertToHalfWidth(commands::Command* command) {
  if (!(context_->state() &
        (ImeContext::CONVERSION | ImeContext::COMPOSITION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);

  if (!context_->mutable_converter()->ConvertToHalfWidth(
          context_->composer())) {
    return false;
  }
  CancelPendingZenzLiveCorrection();
  SetSessionState(ImeContext::CONVERSION, context_.get());
  Output(command);
  return true;
}

bool Session::TranslateHalfWidth(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  if (context_->state() == ImeContext::CONVERSION) {
    return ConvertToHalfWidth(command);
  } else {  // context_->state() == ImeContext::COMPOSITION
    const transliteration::TransliterationType type =
        context_->composer().GetOutputMode();
    if (type == transliteration::HIRAGANA ||
        type == transliteration::FULL_KATAKANA ||
        type == transliteration::HALF_KATAKANA) {
      context_->mutable_composer()->SetOutputMode(
          transliteration::HALF_KATAKANA);
    } else if (type == transliteration::FULL_ASCII) {
      context_->mutable_composer()->SetOutputMode(transliteration::HALF_ASCII);
    } else if (type == transliteration::FULL_ASCII_UPPER) {
      context_->mutable_composer()->SetOutputMode(
          transliteration::HALF_ASCII_UPPER);
    } else if (type == transliteration::FULL_ASCII_LOWER) {
      context_->mutable_composer()->SetOutputMode(
          transliteration::HALF_ASCII_LOWER);
    } else if (type == transliteration::FULL_ASCII_CAPITALIZED) {
      context_->mutable_composer()->SetOutputMode(
          transliteration::HALF_ASCII_CAPITALIZED);
    } else {
      // transliteration::HALF_ASCII_something
      return TranslateHalfASCII(command);
    }
    CancelPendingZenzLiveCorrection();
    character_kind_chosen_ = true;
    OutputComposition(command);
    return true;
  }
}

bool Session::LaunchConfigDialog(commands::Command* command) {
  command->mutable_output()->set_launch_tool_mode(
      commands::Output::CONFIG_DIALOG);
  return DoNothing(command);
}

bool Session::LaunchDictionaryTool(commands::Command* command) {
  command->mutable_output()->set_launch_tool_mode(
      commands::Output::DICTIONARY_TOOL);
  return DoNothing(command);
}

bool Session::LaunchWordRegisterDialog(commands::Command* command) {
  command->mutable_output()->set_launch_tool_mode(
      commands::Output::WORD_REGISTER_DIALOG);
  return DoNothing(command);
}

bool Session::UndoOrRewind(commands::Command* command) {
  // Undo is prioritized over rewind otherwise the undo operation for
  // partial commit doesn't work (rewind always consumes the event).
  if (HasUndoContext()) {
    return Undo(command);
  }

  // Rewind if the state is in composition.
  if (!(context_->state() & ImeContext::COMPOSITION)) {
    // Mozc decoder doesn't do anything for UNDO_OR_REWIND.
    // Echo back the event to the client to give it a chance to delegate
    // undo operation to the app.
    return EchoBack(command);
  }

  command->mutable_output()->set_consumed(true);
  context_->mutable_composer()->InsertCommandCharacter(
      composer::Composer::REWIND);
  ClearUndoContext();

  // InsertCommandCharacter method updates the preedit text
  // so we need to update suggest candidates.
  if (Suggest(command->input())) {
    Output(command);
    return true;
  }
  OutputComposition(command);
  return true;
}

bool Session::StopKeyToggling(commands::Command* command) {
  if (!(context_->state() & ImeContext::COMPOSITION)) {
    return DoNothing(command);
  }

  command->mutable_output()->set_consumed(true);
  context_->mutable_composer()->InsertCommandCharacter(
      composer::Composer::STOP_KEY_TOGGLING);
  ClearUndoContext();

  // Since the output should not be changed on STOP_KEY_TOGGLING,
  // The last output is used instead of calling the converter operations.
  Output(command);
  return true;
}

bool Session::ToggleAlphanumericMode(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  context_->mutable_composer()->ToggleInputMode();

  OutputFromState(command);
  return true;
}

bool Session::DeleteCandidateFromHistory(commands::Command* command) {
  std::optional<int> id = std::nullopt;
  if (command->input().has_command() && command->input().command().has_id()) {
    id = command->input().command().id();
  }
  if (!context_->mutable_converter()->DeleteCandidateFromHistory(id)) {
    return DoNothing(command);
  }
  return ConvertCancel(command);
}

bool Session::DeleteSelectedCandidate(commands::Command* command) {
  std::optional<int> id = std::nullopt;
  if (command->input().has_command() && command->input().command().has_id()) {
    id = command->input().command().id();
  }
  if (!context_->mutable_converter()->DeleteOrSuppressCandidate(id)) {
    return DoNothing(command);
  }
  return ConvertCancel(command);
}

bool Session::Convert(commands::Command* command) {
  return ConvertComposition(command, /*open_list=*/false);
}

bool Session::ConvertComposition(commands::Command* command,
                                 const bool open_list) {
  CancelPendingZenzLiveCorrection();
  // A new conversion: Esc goes back to its own reading.
  typed_before_chosen_prediction_.reset();
  chosen_prediction_reading_.clear();
  command->mutable_output()->set_consumed(true);
  const std::string composition = context_->composer().GetQueryForConversion();
  // With live conversion, the reading shown (after Esc, digits alone, and
  // the like) was not chosen either: Space opens the list on its
  // conversion, as on what live conversion shows.
  const bool should_show_candidate_window_on_initial_conversion =
      context_->state() == ImeContext::COMPOSITION &&
      (open_list || context_->GetConfig().use_live_conversion() ||
       context_->GetConfig().show_candidate_window_on_initial_conversion());

  // TODO(komatsu): Make a function like ConvertOrSpace.
  // Handle a space key on the ASCII composition mode.
  if (context_->state() == ImeContext::COMPOSITION &&
      (context_->composer().GetInputMode() == transliteration::HALF_ASCII ||
       context_->composer().GetInputMode() == transliteration::FULL_ASCII) &&
      command->input().key().has_special_key() &&
      command->input().key().special_key() == commands::KeyEvent::SPACE) {
    // TODO(komatsu): Consider FullWidth Space too.
    if (!composition.ends_with(' ') ||
        context_->composer().GetLength() != context_->composer().GetCursor()) {
      if (context_->GetRequest().space_on_alphanumeric() ==
          commands::Request::COMMIT) {
        // Space is committed with the composition
        context_->mutable_composer()->InsertCharacterPreedit(" ");
        // Don't push the context to the undo context here.
        // It'll be done in Commit() below.
        return Commit(command);
      } else {
        // SPACE_OR_CONVERT_KEEPING_COMPOSITION or
        // SPACE_OR_CONVERT_COMMITTING_COMPOSITION.

        // If the last character is not space, space is inserted to the
        // composition.
        command->mutable_input()->mutable_key()->set_key_code(' ');
        return InsertCharacter(command);
      }
    }

    if (!composition.empty()) {
      DCHECK_EQ(' ', composition[composition.size() - 1]);
      // Delete the last space.
      context_->mutable_composer()->Backspace();
      ClearUndoContext();
    }
  }

  // A key changed the kind of characters while composing (Ctrl+K, F7 and
  // the like): the reading is in that kind, and what was typed after it in
  // hiragana.  The reading is converted in hiragana, whatever is shown.
  const transliteration::TransliterationType shown =
      context_->composer().GetOutputMode();
  if (context_->state() == ImeContext::COMPOSITION &&
      shown != transliteration::HIRAGANA) {
    context_->mutable_composer()->SetOutputMode(transliteration::HIRAGANA);
  }

  // The kind of characters was chosen while composing, and the text is not
  // edited since: the reading is converted as one segment, the text shown
  // stays chosen, and the list opens on it, as after the key in a
  // conversion.
  const bool kind_chosen = character_kind_chosen_ &&
                           context_->state() == ImeContext::COMPOSITION;
  character_kind_chosen_ = false;
  if (kind_chosen) {
    if (!context_->mutable_converter()->ConvertToTransliteration(
            context_->composer(), shown)) {
      LOG(ERROR) << "Conversion failed for some reasons.";
      OutputComposition(command);
      return true;
    }
    ClearPendingRerankedPreeditCommitAfterConvertCancel();
    SetSessionState(ImeContext::CONVERSION, context_.get());
    return OpenListOnShownText(command);
  }

  ConversionPreferences explicit_preferences =
      context_->converter().conversion_preferences();
  explicit_preferences.prefer_zipcode_literal_top =
      context_->GetConfig().use_live_conversion();
  if (MaybeStartZenzVerifyOnSpace(
          command, explicit_preferences,
          should_show_candidate_window_on_initial_conversion)) {
    return true;
  }
  if (!context_->mutable_converter()->Convert(
          context_->composer(), context_->client_context(),
          explicit_preferences)) {
    LOG(ERROR) << "Conversion failed for some reasons.";
    OutputComposition(command);
    return true;
  }

  // Re-conversion supersedes the hiragana choice implied by an earlier Cancel.
  ClearPendingRerankedPreeditCommitAfterConvertCancel();
  SetSessionState(ImeContext::CONVERSION, context_.get());
  if (should_show_candidate_window_on_initial_conversion) {
    context_->mutable_converter()->SetCandidateListVisible(true);
  }
  Output(command);
  return true;
}

bool Session::ConvertWithoutHistory(commands::Command* command) {
  CancelPendingZenzLiveCorrection();
  command->mutable_output()->set_consumed(true);

  ConversionPreferences preferences =
      context_->converter().conversion_preferences();
  preferences.use_history = false;
  preferences.prefer_zipcode_literal_top =
      context_->GetConfig().use_live_conversion();
  if (!context_->mutable_converter()->Convert(
          context_->composer(), context_->client_context(), preferences)) {
    LOG(ERROR) << "Conversion failed for some reasons.";
    OutputComposition(command);
    return true;
  }

  // The new conversion replaces a previous cancel-to-hiragana decision.
  ClearPendingRerankedPreeditCommitAfterConvertCancel();
  SetSessionState(ImeContext::CONVERSION, context_.get());
  Output(command);
  return true;
}

bool Session::CommitIfPassword(commands::Command* command) {
  if (context_->composer().GetInputFieldType() == commands::Context::PASSWORD) {
    CommitCompositionDirectly(command);
    return true;
  }
  return false;
}

bool Session::MoveCursorRight(commands::Command* command) {
  // In future, we may want to change the strategy of committing, to support
  // more flexible behavior.
  // - If the composing text has some "pending toggling character(s) at the
  //   end", we'd like to "fix" the toggling state, but not to commit.
  // - Otherwise (i.e. if there is no such character(s)), we'd like to commit
  //   (considering the use cases, probably we'd like to apply it only for
  //   alphabet mode).
  // Before supporting it, we'll need to support auto fixing by waiting
  // a period. Also, it is necessary to support displaying the current toggling
  // state (otherwise, users would be confused).
  // So, to keep users out from such confusion, we only commit if the current
  // composing mode doesn't has toggling state. Clients has the responsibility
  // to check if the keyboard has toggling state or not. Note that the server
  // should know the current table has toggling state or not. However,
  // a client may NOT want to auto committing even if the composition mode
  // doesn't have the toggling state, so the server just relies on the flag
  // passed from the client.
  // TODO(hidehiko): Support it, when it is prioritized.
  if (context_->GetRequest().crossing_edge_behavior() ==
          commands::Request::COMMIT_WITHOUT_CONSUMING &&
      context_->composer().GetLength() == context_->composer().GetCursor()) {
    Commit(command);

    // Do not consume.
    command->mutable_output()->set_consumed(false);
    return true;
  }

  command->mutable_output()->set_consumed(true);
  if (CommitIfPassword(command)) {
    return true;
  }
  context_->mutable_composer()->MoveCursorRight();
  ClearUndoContext();
  if (Suggest(command->input())) {
    Output(command);
    return true;
  }
  OutputComposition(command);
  return true;
}

bool Session::MoveCursorLeft(commands::Command* command) {
  if (context_->GetRequest().crossing_edge_behavior() ==
          commands::Request::COMMIT_WITHOUT_CONSUMING &&
      context_->composer().GetCursor() == 0) {
    CommitNotTriggeringZeroQuerySuggest(command);

    // Move the cursor to the beginning of the values.
    command->mutable_output()->mutable_result()->set_cursor_offset(
        -static_cast<int32_t>(
            Util::CharsLen(command->output().result().value())));

    // Do not consume.
    command->mutable_output()->set_consumed(false);
    return true;
  }

  command->mutable_output()->set_consumed(true);
  if (CommitIfPassword(command)) {
    return true;
  }
  context_->mutable_composer()->MoveCursorLeft();
  ClearUndoContext();
  if (Suggest(command->input())) {
    Output(command);
    return true;
  }
  OutputComposition(command);
  return true;
}

bool Session::MoveCursorToEnd(commands::Command* command) {
  return MoveCursorToEndInternal(command, true);
}

bool Session::MoveCursorToEndInternal(commands::Command* command,
                                      bool clear_undo) {
  command->mutable_output()->set_consumed(true);
  if (CommitIfPassword(command)) {
    return true;
  }
  context_->mutable_composer()->MoveCursorToEnd();
  if (clear_undo) {
    ClearUndoContext();
  }
  if (Suggest(command->input())) {
    Output(command);
    return true;
  }
  OutputComposition(command);
  return true;
}

bool Session::MoveCursorTo(commands::Command* command) {
  // This method moves the cursor *inside* the composition text.
  // Therefore on PRECOMPOSITION state, where there is no composition text,
  // this method shouldn't consume the event but send back it to the client.
  if (context_->state() == ImeContext::PRECOMPOSITION) {
    return EchoBack(command);
  }
  if (context_->state() != ImeContext::COMPOSITION) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);
  if (CommitIfPassword(command)) {
    return true;
  }
  context_->mutable_composer()->MoveCursorTo(
      command->input().command().cursor_position());
  ClearUndoContext();
  if (Suggest(command->input())) {
    Output(command);
    return true;
  }
  OutputComposition(command);
  return true;
}

bool Session::MoveCursorToBeginning(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  if (CommitIfPassword(command)) {
    return true;
  }
  context_->mutable_composer()->MoveCursorToBeginning();
  ClearUndoContext();
  if (Suggest(command->input())) {
    Output(command);
    return true;
  }
  OutputComposition(command);
  return true;
}

bool Session::Delete(commands::Command* command) {
  DiscardPendingDirectCommitLearning(
      "delete_after_direct_commit_learning");
  ClearPendingRerankedPreeditCommitAfterConvertCancel();

  command->mutable_output()->set_consumed(true);
  // What is on the screen now: its words whose reading is left stay, and
  // nothing is converted again while the reading is cut.
  std::optional<PendingLiveConversionPresentation> shown =
      TakeShownLiveConversionPresentationForEditing(/*without_zenz=*/true);
  CancelLiveConversionForEditing();
  context_->mutable_composer()->Delete();
  if (shown.has_value()) {
    pending_live_conversion_presentation_ = std::move(*shown);
  }
  ClearUndoContext();
  if (context_->mutable_composer()->Empty()) {
    SetStateToPredompositionAndCancel(context_.get());
    Output(command);
  } else if (MaybeStartLiveConversionWhileDeleting(command)) {
    return true;
  } else if (Suggest(command->input())) {
    Output(command);
  } else {
    OutputComposition(command);
  }
  return true;
}

bool Session::Backspace(commands::Command* command) {
  DiscardPendingDirectCommitLearning(
      "backspace_after_direct_commit_learning");
  ClearPendingRerankedPreeditCommitAfterConvertCancel();

  command->mutable_output()->set_consumed(true);
  // What is on the screen now: its words whose reading is left stay, and
  // nothing is converted again while the reading is cut.
  std::optional<PendingLiveConversionPresentation> shown =
      TakeShownLiveConversionPresentationForEditing(/*without_zenz=*/true);
  CancelLiveConversionForEditing();
  context_->mutable_composer()->Backspace();
  if (shown.has_value()) {
    pending_live_conversion_presentation_ = std::move(*shown);
  }
  ClearUndoContext();
  if (context_->mutable_composer()->Empty()) {
    SetStateToPredompositionAndCancel(context_.get());
    Output(command);
  } else if (MaybeStartLiveConversionWhileDeleting(command)) {
    return true;
  } else if (Suggest(command->input())) {
    Output(command);
  } else {
    OutputComposition(command);
  }
  return true;
}

bool Session::LeavePredictionForSegments(commands::Command* command,
                                         bool focus_last) {
  if (!(context_->state() & ImeContext::CONVERSION) ||
      !context_->GetConfig().use_live_conversion() ||
      !context_->converter().CheckState(EngineConverterInterface::PREDICTION)) {
    return false;
  }
  // Convert the reading again, not the predicted sentence: what prediction
  // added after it (such as を) is not part of the input.
  context_->mutable_converter()->Cancel();
  SetSessionState(ImeContext::COMPOSITION, context_.get());
  ConversionPreferences preferences =
      context_->converter().conversion_preferences();
  preferences.prefer_zipcode_literal_top = true;
  if (!context_->mutable_converter()->Convert(
          context_->composer(), context_->client_context(), preferences)) {
    command->mutable_output()->set_consumed(true);
    OutputComposition(command);
    return true;
  }
  SetSessionState(ImeContext::CONVERSION, context_.get());
  if (focus_last) {
    context_->mutable_converter()->SegmentFocusLast();
  }
  // The segment's candidates replace the prediction list at once.
  context_->mutable_converter()->SetCandidateListVisible(true);
  command->mutable_output()->set_consumed(true);
  Output(command);
  return true;
}

bool Session::SegmentFocusRight(commands::Command* command) {
  if (!(context_->state() & (ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  if (LeavePredictionForSegments(command, false)) {
    return true;
  }
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->SegmentFocusRight();
  Output(command);
  return true;
}

bool Session::SegmentFocusLast(commands::Command* command) {
  if (!(context_->state() & (ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->SegmentFocusLast();
  Output(command);
  return true;
}

bool Session::SegmentFocusLeft(commands::Command* command) {
  if (!(context_->state() & (ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  if (LeavePredictionForSegments(command, true)) {
    return true;
  }
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->SegmentFocusLeft();
  Output(command);
  return true;
}

bool Session::SegmentFocusLeftEdge(commands::Command* command) {
  if (!(context_->state() & (ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->SegmentFocusLeftEdge();
  Output(command);
  return true;
}

bool Session::SegmentWidthExpand(commands::Command* command) {
  if (!(context_->state() & (ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->SegmentWidthExpand(context_->composer());
  Output(command);
  return true;
}

bool Session::SegmentWidthShrink(commands::Command* command) {
  if (!(context_->state() & (ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->SegmentWidthShrink(context_->composer());
  Output(command);
  return true;
}

bool Session::ReportBug(commands::Command* command) {
  return DoNothing(command);
}

bool Session::ConvertNext(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->CandidateNext(context_->composer());
  Output(command);
  return true;
}

bool Session::ConvertNextPage(commands::Command* command) {
  if (!(context_->state() & (ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->CandidateNextPage();
  Output(command);
  return true;
}

bool Session::ConvertPrev(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->CandidatePrev();
  Output(command);
  return true;
}

bool Session::ConvertPrevPage(commands::Command* command) {
  if (!(context_->state() & (ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->CandidatePrevPage();
  Output(command);
  return true;
}

bool Session::ConvertChosenPredictionReading(commands::Command* command) {
  // In English (ASCII) input, Space stays as it was.
  const transliteration::TransliterationType input_mode =
      context_->composer().GetInputMode();
  if (input_mode == transliteration::HALF_ASCII ||
      input_mode == transliteration::FULL_ASCII) {
    return false;
  }
  const std::string key = context_->converter().GetSelectedPredictionKey();
  if (key.empty()) {
    return false;
  }
  // What was typed, pending roman letters included, for Esc.
  composer::Composer typed = context_->composer();
  ClearLiveConversionState();
  context_->mutable_converter()->Cancel();
  SetSessionState(ImeContext::COMPOSITION, context_.get());
  context_->mutable_composer()->EditErase();
  context_->mutable_composer()->InsertCharacterPreedit(key);
  // The list opens, as Space on what was typed opens it without live
  // conversion: the prediction was a choice, the reading's words are next.
  const bool converted = ConvertComposition(command, /*open_list=*/true);
  if (context_->state() == ImeContext::CONVERSION ||
      pending_zenz_live_.space) {
    typed_before_chosen_prediction_ = std::move(typed);
    chosen_prediction_reading_ = context_->composer().GetQueryForConversion();
  }
  return converted;
}

void Session::ForgetTypedBeforeChosenPredictionIfLeft() {
  if (!typed_before_chosen_prediction_.has_value()) {
    return;
  }
  // Space on the prediction may wait for Zenz in the composition.
  const bool converting =
      (context_->state() == ImeContext::CONVERSION &&
       !live_conversion_active_) ||
      (pending_zenz_live_.space &&
       context_->state() == ImeContext::COMPOSITION);
  if (!converting || context_->composer().GetQueryForConversion() !=
                         chosen_prediction_reading_) {
    typed_before_chosen_prediction_.reset();
    chosen_prediction_reading_.clear();
  }
}

bool Session::ConvertCancel(commands::Command* command) {
  DiscardPendingDirectCommitLearning(
      "convert_cancel_after_direct_commit_learning");

  command->mutable_output()->set_consumed(true);

  MaybeSetPendingRerankedPreeditCommitAfterConvertCancel();
  ClearLiveConversionState();
  // Back to the reading: no text is shown that could turn Zenz's fix down.
  zenz_rejection_reverted_.reset();

  // Space on a chosen prediction: back to what was typed before it.
  ForgetTypedBeforeChosenPredictionIfLeft();
  std::optional<composer::Composer> typed =
      std::exchange(typed_before_chosen_prediction_, std::nullopt);
  chosen_prediction_reading_.clear();
  SetSessionState(ImeContext::COMPOSITION, context_.get());
  context_->mutable_converter()->Cancel();
  if (typed.has_value()) {
    *context_->mutable_composer() = *std::move(typed);
    ClearPendingRerankedPreeditCommitAfterConvertCancel();
  }
  if (Suggest(command->input())) {
    Output(command);
  } else {
    OutputComposition(command);
  }
  return true;
}

bool Session::PredictAndConvertFromLiveConversion(commands::Command* command) {
  DCHECK(command);

  if (FocusDisplayedPassiveSuggestion(command)) {
    return true;
  }

  if (context_->state() != ImeContext::CONVERSION || !live_conversion_active_) {
    CancelPendingZenzLiveCorrection();
    command->mutable_output()->set_consumed(true);
    return PredictAndConvert(command);
  }

  // Predict on a copy of the context, so that with nothing to predict Tab
  // leaves the text as it is shown, with its running check.  Passive
  // suggestions shown during live conversion come from another copy, so the
  // fresh converter state also keeps stale previous suggestions from an older
  // prefix, e.g. "ふ" before "ふる", out of the prediction.
  auto prediction_context = std::make_unique<ImeContext>(*context_);
  prediction_context->mutable_converter()->Cancel();
  SetSessionState(ImeContext::COMPOSITION, prediction_context.get());
  if (!prediction_context->mutable_converter()->Predict(
          prediction_context->composer())) {
    return OutputShownLiveConversion(command);
  }

  CancelPendingZenzLiveCorrection();
  command->mutable_output()->set_consumed(true);
  // Tab is not a commit: a visible Zenz fix is dropped, not turned down.
  ClearZenzLiveCorrectionState();
  ClearLiveConversionState();
  context_ = std::move(prediction_context);
  SetSessionState(ImeContext::CONVERSION, context_.get());
  Output(command);
  return true;
}

bool Session::PredictAndConvert(commands::Command* command) {
  if (FocusDisplayedPassiveSuggestion(command)) {
    return true;
  }

  CancelPendingZenzLiveCorrection();

  if (context_->state() == ImeContext::CONVERSION) {
    return ConvertNext(command);
  }

  command->mutable_output()->set_consumed(true);
  if (context_->mutable_converter()->Predict(context_->composer(),
                                             context_->client_context())) {
    SetSessionState(ImeContext::CONVERSION, context_.get());
    Output(command);
  } else {
    OutputComposition(command);
  }
  return true;
}

void Session::OutputFromState(commands::Command* command) {
  if (context_->state() == ImeContext::DIRECT) {
    OutputMode(command);
    return;
  }
  Output(command);
}

void Session::Output(commands::Command* command) {
  OutputMode(command);
  context_->mutable_converter()->PopOutput(context_->composer(),
                                           command->mutable_output());
  MaybeUpdateCandidateActionFooter(command->mutable_output());

  // Once live conversion materializes, EngineConverter::FillConversion()
  // rebuilds the preedit from converter segments and therefore no longer passes
  // through output::FillPreedit(), where pending roman metadata is normally
  // attached. Restore only the presentation metadata here; key/value text and
  // converter state remain unchanged.
  if (context_->state() == ImeContext::CONVERSION &&
      command->output().has_preedit()) {
    MarkPendingRomanTailOnPreedit(
        context_->composer(), command->mutable_output()->mutable_preedit(),
        live_conversion_active_);
  }

  command->mutable_output()->set_pre_live_conversion_reading(
      command->output().has_preedit() &&
      ShouldExposePreLiveConversionReading(*context_));
}

void Session::MaybeUpdateCandidateActionFooter(
    commands::Output* output) const {
  if (output == nullptr || !output->has_candidate_window()) {
    return;
  }

  commands::CandidateWindow* candidate_window =
      output->mutable_candidate_window();
  if (!candidate_window->has_focused_index()) {
    return;
  }

  const commands::CandidateWindow_Candidate* focused_candidate = nullptr;
  for (const commands::CandidateWindow_Candidate& candidate :
       candidate_window->candidate()) {
    if (candidate.index() == candidate_window->focused_index()) {
      focused_candidate = &candidate;
      break;
    }
  }
  if (focused_candidate == nullptr || !focused_candidate->has_annotation()) {
    return;
  }

  const commands::Annotation& annotation = focused_candidate->annotation();
  const bool deletable = annotation.deletable();
  const bool suppressible = annotation.suppressible();
  if (!deletable && !suppressible) {
    return;
  }

  const keymap::KeyMapManager& keymap = context_->GetKeyMapManager();
  constexpr keymap::ConversionState::Commands kCommand =
      keymap::ConversionState::DELETE_SELECTED_CANDIDATE;

  std::vector<std::string> bindings;
  switch (candidate_window->category()) {
    case commands::PREDICTION:
      bindings = keymap.GetKeyBindingsForPredictionCommand(kCommand);
      break;
    case commands::CONVERSION:
      bindings = keymap.GetKeyBindingsForConversionCommand(kCommand);
      break;
    default:
      bindings.clear();
      break;
  }

  commands::Footer* footer = candidate_window->mutable_footer();
  // Keep the compact action footer free of the legacy logo area.
  footer->set_logo_visible(false);
  if (bindings.empty()) {
    // EngineOutput historically emits a fixed Ctrl+Del instruction.  The
    // final Session output must not advertise an action that is unreachable
    // in the active keymap.
    footer->clear_label();
    return;
  }

  const std::string key_label =
      FormatCandidateActionKeyLabel(bindings.front());
  footer->set_label(
      absl::StrCat(key_label,
                   deletable ? "で履歴削除" : "で候補非表示"));
}

void Session::OutputMode(commands::Command* command) const {
  const commands::CompositionMode mode =
      ToCompositionMode(context_->composer().GetInputMode());
  const commands::CompositionMode comeback_mode =
      ToCompositionMode(context_->composer().GetComebackInputMode());

  commands::Output* output = command->mutable_output();
  commands::Status* status = output->mutable_status();
  if (context_->state() == ImeContext::DIRECT) {
    output->set_mode(commands::DIRECT);
    status->set_activated(false);
  } else {
    output->set_mode(mode);
    status->set_activated(true);
  }
  status->set_mode(mode);
  status->set_comeback_mode(comeback_mode);
}

void Session::OutputComposition(commands::Command* command) const {
  OutputMode(command);
  commands::Output* output = command->mutable_output();
  context_->converter().FillPreedit(
      context_->composer(), output->mutable_preedit());
  output->set_pre_live_conversion_reading(
      output->has_preedit() &&
      ShouldExposePreLiveConversionReading(*context_));
}

void Session::OutputKey(commands::Command* command) const {
  OutputMode(command);
  commands::KeyEvent* key = command->mutable_output()->mutable_key();
  *key = command->input().key();
}

namespace {

bool MatchesString(absl::string_view value,
                   std::initializer_list<absl::string_view> candidates) {
  for (const absl::string_view s : candidates) {
    if (value == s) {
      return true;
    }
  }
  return false;
}

bool SymbolMethodUsesMiddleDot(const config::Config& config) {
  return config.symbol_method() == config::Config::CORNER_BRACKET_MIDDLE_DOT ||
         config.symbol_method() == config::Config::SQUARE_BRACKET_MIDDLE_DOT;
}

std::string DirectCommitFallbackSuffixFromKeyEvent(
    const config::Config& config, const commands::KeyEvent& key_event) {
  if (MatchesString(key_event.key_string(),
                    {"。", "｡", "．", "、", "､", "，", "？", "！",
                     "（", "）", "「", "」", "［", "］", "・", "･"})) {
    return key_event.key_string();
  }

  if (MatchesString(key_event.key_string(), {".", "．"})) {
    return "。";
  }
  if (MatchesString(key_event.key_string(), {",", "，"})) {
    return "、";
  }
  if (key_event.key_string() == "?") {
    return "？";
  }
  if (key_event.key_string() == "!") {
    return "！";
  }
  if (key_event.key_string() == "(") {
    return "（";
  }
  if (key_event.key_string() == ")") {
    return "）";
  }
  if (MatchesString(key_event.key_string(), {"[", "［"})) {
    return "「";
  }
  if (MatchesString(key_event.key_string(), {"]", "］"})) {
    return "」";
  }
  if (SymbolMethodUsesMiddleDot(config) &&
      MatchesString(key_event.key_string(), {"/", "／"})) {
    return "・";
  }

  switch (key_event.key_code()) {
    case static_cast<uint32_t>('.'):
      return "。";
    case static_cast<uint32_t>(','):
      return "、";
    case static_cast<uint32_t>('?'):
      return "？";
    case static_cast<uint32_t>('!'):
      return "！";
    case static_cast<uint32_t>('('):
      return "（";
    case static_cast<uint32_t>(')'):
      return "）";
    case static_cast<uint32_t>('['):
      return "「";
    case static_cast<uint32_t>(']'):
      return "」";
    case static_cast<uint32_t>('/'):
      if (SymbolMethodUsesMiddleDot(config)) {
        return "・";
      }
      break;
    default:
      break;
  }

  return "";
}

// Auto conversion helper.
// NOTE: This checks the last character in preedit, not key_event.key_string().
bool IsValidAutoConversionKey(const config::Config& config,
                              const uint32_t key_code,
                              absl::string_view last_char) {
  return (((key_code == static_cast<uint32_t>('.') && last_char.empty()) ||
           last_char == "." || last_char == "．" || last_char == "。" ||
           last_char == "｡") &&
          (config.auto_conversion_key() &
           config::Config::AUTO_CONVERSION_KUTEN)) ||
         (((key_code == static_cast<uint32_t>(',') && last_char.empty()) ||
           last_char == "," || last_char == "，" || last_char == "、" ||
           last_char == "､") &&
          (config.auto_conversion_key() &
           config::Config::AUTO_CONVERSION_TOUTEN)) ||
         (((key_code == static_cast<uint32_t>('?') && last_char.empty()) ||
           last_char == "?" || last_char == "？") &&
          (config.auto_conversion_key() &
           config::Config::AUTO_CONVERSION_QUESTION_MARK)) ||
         (((key_code == static_cast<uint32_t>('!') && last_char.empty()) ||
           last_char == "!" || last_char == "！") &&
          (config.auto_conversion_key() &
           config::Config::AUTO_CONVERSION_EXCLAMATION_MARK));
}

bool IsKutenOrToutenChar(absl::string_view ch) {
  absl::string_view rest;
  char32_t codepoint = 0;
  if (!Util::SplitLastChar32(ch, &rest, &codepoint) || !rest.empty()) {
    return false;
  }
  switch (codepoint) {
    case 0x002E:  // ASCII full stop
    case 0xFF0E:  // Fullwidth full stop
    case 0x3002:  // Ideographic full stop
    case 0xFF61:  // Halfwidth ideographic full stop
    case 0x002C:  // ASCII comma
    case 0xFF0C:  // Fullwidth comma
    case 0x3001:  // Ideographic comma
    case 0xFF64:  // Halfwidth ideographic comma
      return true;
    default:
      return false;
  }
}

bool IsValidDirectCommitChar(const config::Config& config,
                             absl::string_view last_char) {
  return
      (MatchesString(last_char, {".", "．", "。", "｡"}) &&
       (config.direct_commit_key() &
        config::Config::DIRECT_COMMIT_KUTEN)) ||

      (MatchesString(last_char, {",", "，", "、", "､"}) &&
       (config.direct_commit_key() &
        config::Config::DIRECT_COMMIT_TOUTEN)) ||

      (MatchesString(last_char, {"?", "？"}) &&
       (config.direct_commit_key() &
        config::Config::DIRECT_COMMIT_QUESTION_MARK)) ||

      (MatchesString(last_char, {"!", "！"}) &&
       (config.direct_commit_key() &
        config::Config::DIRECT_COMMIT_EXCLAMATION_MARK)) ||

      (MatchesString(last_char, {"(", "（"}) &&
       (config.direct_commit_key() &
        config::Config::DIRECT_COMMIT_OPEN_PARENTHESIS)) ||

      (MatchesString(last_char, {")", "）"}) &&
       (config.direct_commit_key() &
        config::Config::DIRECT_COMMIT_CLOSE_PARENTHESIS)) ||

      (MatchesString(last_char, {"[", "［", "「"}) &&
       (config.direct_commit_key() &
        config::Config::DIRECT_COMMIT_OPEN_BRACKET)) ||

      (MatchesString(last_char, {"]", "］", "」"}) &&
       (config.direct_commit_key() &
        config::Config::DIRECT_COMMIT_CLOSE_BRACKET)) ||

      (MatchesString(last_char, {"・", "･"}) &&
       (config.direct_commit_key() &
        config::Config::DIRECT_COMMIT_MIDDLE_DOT));
}

}  // namespace

std::pair<std::string, std::string>
Session::GetDirectCommitStringsWithDirectCommitSuffixFallback(
    const composer::Composer& composer_before_insert,
    const commands::KeyEvent& key) const {
  const std::string key_before_insert =
      composer_before_insert.GetQueryForConversion();
  const std::string value_before_insert =
      composer_before_insert.GetStringForSubmission();

  std::string key_to_commit = context_->composer().GetQueryForConversion();
  std::string value_to_commit = context_->composer().GetStringForSubmission();

  const std::string suffix = DirectCommitFallbackSuffixFromKeyEvent(
      context_->GetConfig(), key);

  // Some test and client paths provide the direct-commit trigger as the key
  // event itself while leaving the restored preedit unchanged in Composer.
  // In that case, explicitly append the trigger suffix so that the visible
  // commit remains `きょう。`, while the strong learning target remains the
  // suffix-free `きょう` captured before insertion.
  if (value_to_commit == value_before_insert) {
    if (!suffix.empty()) {
      key_to_commit = absl::StrCat(key_before_insert, suffix);
      value_to_commit = absl::StrCat(value_before_insert, suffix);
    }
  }

  return {key_to_commit, value_to_commit};
}

bool Session::CanStartAutoConversion(
    const commands::KeyEvent& key_event) const {
  if (!context_->GetConfig().use_auto_conversion()) {
    return false;
  }

  // Disable if the input comes from non-standard user keyboards, like numpad.
  if (key_event.input_style() != commands::KeyEvent::FOLLOW_MODE) {
    return false;
  }

  // We simply disable the auto conversion feature if the mode is ASCII.
  // We conclude that disabling this feature is better in this situation.
  // TODO(taku): fix the behavior. Converter module needs to be fixed.
  if (key_event.mode() == commands::HALF_ASCII ||
      key_event.mode() == commands::FULL_ASCII) {
    return false;
  }

  // We should NOT check key_string.
  // http://b/issue?id=3217992
  // Auto conversion is not triggered if the composition is empty or
  // only one character, or the cursor is not in the end of the
  // composition.
  const size_t length = context_->composer().GetLength();
  if (length <= 1 || length != context_->composer().GetCursor()) {
    return false;
  }

  const uint32_t key_code = key_event.key_code();
  const std::string preedit = context_->composer().GetStringForPreedit();
  const absl::string_view last_char = Util::Utf8SubString(preedit, length - 1, 1);
  if (last_char.empty()) {
    return false;
  }

  if (!IsValidAutoConversionKey(context_->GetConfig(), key_code, last_char)) {
    return false;
  }

  // Check the previous character of last_character.
  // when |last_prev_char| is number, we don't invoke auto_conversion
  // if the same invoke key is repeated, do not conversion.
  // http://b/issue?id=2932118
  const absl::string_view last_prev_char =
      Util::Utf8SubString(preedit, length - 2, 1);
  if (last_prev_char.empty() || last_prev_char == last_char ||
      Util::NUMBER == Util::GetScriptType(last_prev_char)) {
    return false;
  }
  return true;
}

bool Session::CanDirectCommitAfterPunctuation(
    const commands::KeyEvent& key_event) const {
  const config::Config& config = context_->GetConfig();

  if (!config.use_direct_commit()) {
    return false;
  }

  // Mutual exclusion guard. Even if both are accidentally enabled in config,
  // direct commit is disabled here.
  if (config.use_auto_conversion()) {
    return false;
  }

  if (!(context_->state() &
        (ImeContext::PRECOMPOSITION | ImeContext::COMPOSITION))) {
    return false;
  }

  // Disable if the input comes from non-standard user keyboards, like numpad.
  if (key_event.input_style() != commands::KeyEvent::FOLLOW_MODE) {
    return false;
  }

  // Disable in ASCII mode.
  if (key_event.mode() == commands::HALF_ASCII ||
      key_event.mode() == commands::FULL_ASCII) {
    return false;
  }

  const size_t length = context_->composer().GetLength();
  if (length == 0 || length != context_->composer().GetCursor()) {
    return false;
  }

  const std::string preedit = context_->composer().GetStringForPreedit();
  const absl::string_view last_char =
      Util::Utf8SubString(preedit, length - 1, 1);
  if (last_char.empty() || !IsValidDirectCommitChar(config, last_char)) {
    return false;
  }

  // Keep numeric punctuation in the composition. Mozc normalizes Japanese
  // punctuation after a number to decimal/grouping punctuation, so committing
  // here would split inputs such as "3.14" and "1,000" at the punctuation.
  if (length >= 2 && IsKutenOrToutenChar(last_char)) {
    const absl::string_view last_prev_char =
        Util::Utf8SubString(preedit, length - 2, 1);
    if (!last_prev_char.empty() &&
        Util::GetScriptType(last_prev_char) == Util::NUMBER) {
      return false;
    }
  }

  return true;
}

void Session::UpdateTime() {
  context_->set_last_command_time(Clock::GetAbslTime());
}

void Session::TransformInput(commands::Input* input,
                             commands::KeyEvent* numpad_key) {
  if (!input->has_key()) {
    return;
  }

  // Execute commands with the configured number width and input style, while
  // allowing shortcuts to distinguish a keypad key from its normal counterpart.
  if (numpad_key != nullptr && KeyEventUtil::IsNumpadKey(input->key())) {
    *numpad_key = input->key();
  }
  context_->key_event_transformer().TransformKeyEvent(input->mutable_key());

  if (!input->has_context() || !input->context().vertical_writing()) {
    return;
  }

  VerticalWritingKeyState vertical_key_state = VerticalWritingKeyState::kOther;
  if (context_->state() == ImeContext::COMPOSITION &&
      context_->converter().CheckState(EngineConverterInterface::SUGGESTION)) {
    vertical_key_state = VerticalWritingKeyState::kSuggestion;
  } else if (context_->state() == ImeContext::CONVERSION) {
    vertical_key_state =
        context_->converter().CheckState(EngineConverterInterface::PREDICTION)
            ? VerticalWritingKeyState::kPrediction
            : VerticalWritingKeyState::kConversion;
  }

  TransformVerticalWritingCandidateArrowKey(
      /*vertical_writing=*/true, vertical_key_state,
      context_->GetKeyMapManager(), input->mutable_key());
}

bool Session::SwitchInputFieldType(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  context_->mutable_composer()->SetInputFieldType(
      command->input().context().input_field_type());
  Output(command);
  return true;
}

bool Session::HandleIndirectImeOnOff(commands::Command* command) {
  const commands::KeyEvent& key = command->input().key();
  if (!key.has_activated()) {
    return true;
  }
  const ImeContext::State state = context_->state();
  if (state == ImeContext::DIRECT && key.activated()) {
    // Indirect IME On found.
    commands::Command on_command;
    on_command = *command;
    if (!IMEOn(&on_command)) {
      return false;
    }
  } else if (state != ImeContext::DIRECT && !key.activated()) {
    // Indirect IME Off found.  It commits: the check is waited for, as for
    // the IME off key.
    if (pending_zenz_live_.pending &&
        (live_conversion_active_ || pending_zenz_live_.space)) {
      SettleZenzCheck();
    }
    commands::Command off_command;
    off_command = *command;
    if (!IMEOff(&off_command)) {
      return false;
    }
  }
  return true;
}

bool Session::ImeAction(commands::Command* command) {
  if (context_->state() != ImeContext::PRECOMPOSITION ||
      context_->composer().GetInputFieldType() != commands::Context::NORMAL) {
    return false;
  }

  // ImeAction is triggered when the mobile-specific IME action buttons such as
  // Search, Go, or Next, are tapped. After a user finishes an IME session, they
  // might still perform manual edits using the Backspace key. To sync these
  // edits with the converter, we call CommitContext. Typical use case is the
  // partial-revert on user history training.
  context_->mutable_converter()->CommitContext(context_->composer(),
                                               command->input().context());

  return true;
}

bool Session::CommitRawText(commands::Command* command) {
  if (context_->composer().GetLength() == 0) {
    return false;
  }
  CommitRawTextDirectly(command);
  return true;
}

// TODO(komatsu): delete this function.
composer::Composer* Session::get_internal_composer_only_for_unittest() {
  return context_->mutable_composer();
}

const ImeContext& Session::context() const { return *context_; }

}  // namespace session
}  // namespace mozc
