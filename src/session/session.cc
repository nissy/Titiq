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
#include <iterator>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "absl/container/flat_hash_set.h"
#include "absl/functional/function_ref.h"
#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/random/random.h"
#include "absl/strings/ascii.h"
#include "absl/strings/match.h"
#include "absl/strings/numbers.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/strings/strip.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "base/clock.h"
#include "base/conversion_revision.h"
#include "base/port.h"
#include "base/strings/japanese.h"
#include "base/strings/unicode.h"
#include "base/util.h"
#include "composer/composer.h"
#include "composer/english_input_exceptions.h"
#include "composer/key_event_util.h"
#include "composer/table.h"
#include "converter/reading_search.h"
#include "engine/engine_converter_interface.h"
#include "engine/engine_interface.h"
#include "engine/pinned_candidate_store.h"
#include "engine/retry_segment.h"
#include "engine/zenz_rejection_store.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "protocol/input_privacy.h"
#include "request/conversion_request.h"
#include "session/ime_context.h"
#include "session/key_event_transformer.h"
#include "session/keymap.h"
#include "session/live_conversion_presentation.h"
#include "session/retry_conversion.h"
#include "session/vertical_writing_key_transform.h"
#include "session/zenz_client_context.h"
#include "session/zenz_client_factory.h"
#include "session/zenz_confidence_gate.h"
#include "session/zenz_context_assembler.h"
#include "session/zenz_output_validator.h"
#include "session/zenz_prompt_builder.h"
#include "session/zenz_proper_noun_protection.h"
#include "session/zenz_text_privacy_analyzer.h"
#include "transliteration/transliteration.h"
#include "zenz/kana_stem.h"
#include "zenz/zenz_wire_protocol.h"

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

void LogReviewPrune(const ZenzVerifyFixer& fixer) {
  using Reason = ZenzVerifyFixer::ReviewPrune;
  switch (fixer.ReviewPruneReason()) {
    case Reason::kNone:
      break;
    case Reason::kProtected:
      ZenzDebugOutput("[zenz] review_pruned reason=protected");
      break;
    case Reason::kFullScore:
      ZenzDebugOutput("[zenz] review_pruned reason=full_score");
      break;
  }
}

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

bool SupportsUndo(ImeContext::State state) {
  return state == ImeContext::PRECOMPOSITION ||
         state == ImeContext::COMPOSITION || state == ImeContext::CONVERSION;
}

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
constexpr uint32_t kZenzCheckPollMsec = 4;
constexpr int64_t kMinScoreMsec = 10;
constexpr int64_t kReplayReserveMsec = 2 * kZenzCheckPollMsec;
// Live conversion's text waits this long at most for Zenz's check; past it
// the scorer is taken as not answering and Mozc's text is shown. About twice
// the longest check measured on the CPU alone (144 ms).
constexpr uint32_t kZenzLiveHoldMaxMsec = 300;
// Space with live conversion off waits this long at most for Zenz's check
// before it shows Mozc's conversion, asking again every few milliseconds.
constexpr uint32_t kZenzVerifyOnSpaceWaitMsec = 80;
// Asked for the check's answer, the session waits for it this long at most
// before it answers: the answer is shown as soon as it is there, not at the
// next ask. Keys typed meanwhile wait as long, and none is lost.
constexpr uint32_t kZenzCheckAnswerWaitMsec = 10;
// The retry key waits this long at most for Zenz: for the check of the live
// text, if there is one, and the scores of its texts together. Past it the
// texts come in the dictionary's order. A reconversion's first check has its
// own limit before it.
constexpr absl::Duration kRetryWait = absl::Milliseconds(200);
// Past this much of the wait, the search for other readings makes way for the
// answers still to come.
constexpr absl::Duration kReadingSearchBesideScores = absl::Milliseconds(100);
// Scores too late in this many rounds running are not asked for this long.
constexpr int kLateRetryRounds = 2;
constexpr std::chrono::seconds kRetryScorePause(30);
// With less time left for them than this, being late says nothing of Zenz.
constexpr absl::Duration kMinRetryScoreWait = absl::Milliseconds(100);
// Other readings take about this long once the texts of the reading typed are
// known. With less left, they are not begun: the key does not wait for nothing.
constexpr absl::Duration kMinRetryReadingWait = absl::Milliseconds(100);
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

// A candidate-only spelling may appear in suggestions, but even a
// correction cannot select it on the user's behalf.
const composer::EnglishInputExceptions::Entry* CandidateOnlyEnglishRule(
    const ImeContext& context, const composer::Composer& composer) {
  const config::Config& config = context.GetConfig();
  if (!config.enable_english_input_exceptions() ||
      config.preedit_method() != config::Config::ROMAN ||
      context.GetRequest().special_romanji_table() !=
          commands::Request::DEFAULT_TABLE ||
      composer.GetInputMode() != transliteration::HIRAGANA ||
      composer.suppress_language_aware_raw_input() ||
      composer.GetInputFieldType() == commands::Context::PASSWORD ||
      composer.GetCursor() != composer.GetLength()) {
    return nullptr;
  }
  const auto* rule = composer::EnglishInputExceptions::Find(
      config, composer.GetRawString());
  if (rule == nullptr ||
      rule->behavior() !=
          composer::EnglishInputExceptions::Entry::CANDIDATE_ONLY) {
    return nullptr;
  }
  return rule;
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
    reading += segment.ReadingForCheck();
  }
  return reading;
}

bool MatchesTypedReading(const engine::ConversionForCheck& conversion,
                         absl::string_view key) {
  for (const auto& part : conversion.segments) {
    if (part.reading != part.key || !absl::ConsumePrefix(&key, part.key))
      return false;
  }
  return key.empty();
}

bool PlainSingleWordWithReading(const engine::ConversionForCheck& conversion,
                                absl::string_view key) {
  return conversion.plain_single_word && conversion.segments.size() == 1 &&
         conversion.segments.front().value == conversion.value &&
         conversion.user_ranges.empty() && conversion.proper_nouns.empty() &&
         MatchesTypedReading(conversion, key);
}

bool PlainHomophoneWithReading(const engine::ConversionForCheck& conversion,
                               absl::string_view key) {
  return conversion.plain_homophone &&
         PlainSingleWordWithReading(conversion, key);
}

bool HasHomophonePair(const engine::ConversionForCheck& conversion,
                      absl::string_view key) {
  const auto& words = conversion.homophones;
  if (!conversion.plain_homophone || words.size() < 2 ||
      words.size() > zenz::kMaxHomophones || words.front() != conversion.value)
    return false;
  const auto form = zenz::HomophoneForm::Parse(words.front());
  if (!form || !form->MatchesReading(key)) return false;
  if (form->IsKanjiPair())
    return std::any_of(words.begin() + 1, words.end(), IsZenzKanjiPair);
  return std::all_of(words.begin() + 1, words.end(), [&](const auto& word) {
    return zenz::HomophoneForm::Parse(word) == form;
  });
}

// Locate a user's word in the reading by its segment, then by its content
// word when it is not the whole segment (see UserWordRange()).
std::optional<size_t> UserWordReadingOffset(
    const engine::ConversionForCheck& conversion, size_t first) {
  size_t chars = 0;
  size_t offset = 0;
  for (const auto& segment : conversion.segments) {
    const absl::string_view reading = segment.ReadingForCheck();
    const size_t length = Util::CharsLen(segment.value);
    if (first < chars + length) {
      if (first > chars && !segment.content_key.empty()) {
        const size_t at = reading.find(segment.content_key);
        if (at != absl::string_view::npos) offset += at;
      }
      return offset;
    }
    chars += length;
    offset += reading.size();
  }
  return std::nullopt;
}

struct ZenzProtection {
  // Characters in the text for scoring, bytes in the reading for checking
  // that a correction kept the word even when earlier spellings changed.
  ZenzProtectedRanges ranges;
  std::vector<std::pair<std::optional<size_t>, std::string>> words;
};

ZenzProtection ProtectionForCheck(
    const engine::ConversionForCheck& conversion) {
  ZenzProtection result;
  result.ranges = conversion.user_ranges;
  result.words.reserve(result.ranges.size() + conversion.proper_nouns.size());
  for (const auto& [first, second] : conversion.user_ranges) {
    result.words.emplace_back(
        UserWordReadingOffset(conversion, first),
        Util::Utf8SubString(conversion.value, first, second - first));
  }
  if (conversion.proper_nouns.empty()) return result;
  const std::string key = ReadingOfConversion(conversion);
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
    // The selected dictionary span identifies this occurrence. Another
    // word can contain the same spelling, or be the same name again.
    if (name.key.empty() || name.value.empty() ||
        name.value_offset > conversion.value.size() ||
        conversion.value.compare(name.value_offset, name.value.size(),
                                 name.value) != 0 ||
        name.key_offset > key.size() ||
        key.compare(name.key_offset, name.key.size(), name.key) != 0) {
      continue;
    }
    const size_t first = Util::CharsLen(
        absl::string_view(conversion.value).substr(0, name.value_offset));
    result.ranges.emplace_back(first, first + Util::CharsLen(name.value));
    result.words.emplace_back(name.key_offset, name.value);
  }
  return result;
}

size_t GetLiveConversionMinKeyLength(const ImeContext& context) {
  // The minimum delays the start of conversion. Keep manual boundaries
  // and choices even on shorter readings once the user has edited them.
  if (context.converter().HasLiveEdits()) {
    return kMinLiveConversionMinKeyLength;
  }
  const config::Config& config = context.GetConfig();
  const uint32_t value = config.has_live_conversion_min_key_length()
                             ? config.live_conversion_min_key_length()
                             : kDefaultLiveConversionMinKeyLength;
  return static_cast<size_t>(
      std::clamp(value,
                 kMinLiveConversionMinKeyLength,
                 kMaxLiveConversionMinKeyLength));
}

struct LiveConversionStart {
  enum Status { kSkipped, kBelowMinimum, kReady };
  Status status;
  std::string key;
};

// Output also checks this while building the display to hold during conversion.
// Leave the display and any pending correction untouched here.
LiveConversionStart CheckLiveConversionStart(const ImeContext& context) {
  const composer::Composer& composer = context.composer();
  if (!context.use_live_conversion() ||
      context.state() != ImeContext::COMPOSITION ||
      composer.GetInputFieldType() == commands::Context::PASSWORD ||
      composer.GetInputMode() == transliteration::HALF_ASCII ||
      composer.GetInputMode() == transliteration::FULL_ASCII ||
      composer.GetCursor() != composer.GetLength()) {
    return {LiveConversionStart::kSkipped, {}};
  }

  std::string key = composer.GetQueryForConversion();
  const size_t minimum = GetLiveConversionMinKeyLength(context);
  if (!ShouldSkipLiveConversionForCompositionKey(key, minimum)) {
    return {LiveConversionStart::kReady, std::move(key)};
  }
  // Only the configured minimum can delay a reading such as "へー".
  // Pure symbols are skipped even at the lowest supported minimum.
  if (minimum > kMinLiveConversionMinKeyLength &&
      !ShouldSkipLiveConversionForCompositionKey(
          key, kMinLiveConversionMinKeyLength)) {
    return {LiveConversionStart::kBelowMinimum, {}};
  }
  return {LiveConversionStart::kSkipped, {}};
}

bool ShouldExposePreLiveConversionReading(const ImeContext& context) {
  return CheckLiveConversionStart(context).status ==
         LiveConversionStart::kBelowMinimum;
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

// Incognito excludes both reads and writes, independently of learning settings.
bool IsIncognito(const ImeContext& context) {
  return ConversionRequest::IsIncognitoMode(context.GetConfig(),
                                            context.GetRequest());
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
    last->clear_shows_corrected_reading();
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
  pending_segment.clear_shows_corrected_reading();
  if (last->has_corrected_reading()) {
    auto* reading = last->mutable_corrected_reading();
    if (reading->ends_with(pending_key)) {
      reading->resize(reading->size() - pending_key.size());
    } else {
      last->clear_corrected_reading();
      last->clear_reading_correction_type();
      last->clear_shows_corrected_reading();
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

// Conversion builds segments directly, bypassing output::FillPreedit.
// Use the same presentation metadata for previews and actual edits.
void AnnotateConversionPreedit(const ImeContext& context, bool live,
                               commands::Output* output) {
  if (context.state() == ImeContext::CONVERSION && output->has_preedit()) {
    MarkPendingRomanTailOnPreedit(context.composer(), output->mutable_preedit(),
                                  live);
  }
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

// In temporary ASCII input, the reading before the ASCII phrase is
// still editable. A committed prefix (including live text) does not count.
bool HasMixedAsciiEnding(const ImeContext& context,
                         const commands::Input& input,
                         absl::string_view query) {
  const auto& composer = context.composer();
  if (query.ends_with(' ') || context.use_live_conversion() ||
      context.reconverting_selection() ||
      context.GetRequest().space_on_alphanumeric() !=
          commands::Request::SPACE_OR_CONVERT_KEEPING_COMPOSITION ||
      context.GetConfig().session_keymap() == config::Config::CUSTOM ||
      input.context().input_field_type() != commands::Context::NORMAL ||
      composer.GetInputFieldType() != commands::Context::NORMAL ||
      composer.editing_selection() ||
      composer.GetCursor() != composer.GetLength() ||
      composer.GetInputMode() != transliteration::HALF_ASCII ||
      composer.GetComebackInputMode() == transliteration::HALF_ASCII ||
      composer.GetComebackInputMode() == transliteration::FULL_ASCII) {
    return false;
  }
  // Include internal spaces in the ASCII suffix. The last word can be
  // entirely numeric (Windows 11), but a trailing space keeps its own action.
  bool has_letter = false;
  while (!query.empty() && absl::ascii_isprint(query.back())) {
    has_letter |= absl::ascii_isalpha(query.back());
    query.remove_suffix(1);
  }
  return has_letter && ContainsJapaneseScriptSignal(query);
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

Session::~Session() {
  // The last converter of the field finishes at once what waits there.
  if (const LearningEnd end = FieldLearningEnd(); end != LearningEnd::kNow) {
    context_->mutable_converter()->RenewLearningContext(end);
  }
}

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

void Session::PushUndoContext(std::unique_ptr<ImeContext> before,
                              uint64_t learning_id) {
  // Bind the client's verification to this commit, even if the same text
  // is committed again or a client reconnects to a different session.
  static thread_local absl::BitGen bitgen;
  UndoEntry entry;
  entry.id = bitgen();
  entry.context = std::move(before);
  entry.learning_id = CanPersistPersonalization() ? learning_id : 0;

  undo_contexts_.push_back(std::move(entry));
  undo_entry_pushed_ = true;
  ResolveLearning(learning_outside_undo_, LearningDisposition::kKeep);

  // If the stack size exceeds the limitation, purge the oldest entries.
  while (undo_contexts_.size() > kMultipleUndoMaxSize) {
    ResolveLearning(undo_contexts_.front().learning_id,
                    LearningDisposition::kKeep);
    undo_contexts_.pop_front();
  }
  DCHECK_LE(undo_contexts_.size(), kMultipleUndoMaxSize);
}

void Session::PopUndoContext() {
  if (!HasUndoContext()) {
    return;
  }

  UndoEntry entry = std::move(undo_contexts_.back());
  undo_contexts_.pop_back();
  undo_entry_pushed_ = false;
  ResolveLearning(entry.learning_id, LearningDisposition::kKeep);
  context_ = std::move(entry.context);

  // Invalidate every callback issued before Undo.
  ClearLiveConversionState();
}

void Session::ResolveLearning(uint64_t& learning_id,
                              LearningDisposition disposition) {
  const uint64_t id = std::exchange(learning_id, 0);
  if (id == 0) return;
  auto* converter = context_->mutable_converter();
  switch (disposition) {
    case LearningDisposition::kUndoText:
    case LearningDisposition::kUndoAllText:
      if (!context_->GetConfig().preserve_learning_on_commit_undo()) {
        converter->RevertLearning(
            id, disposition == LearningDisposition::kUndoAllText);
        return;
      }
      [[fallthrough]];
    case LearningDisposition::kKeep:
      converter->ConfirmLearning(id);
      return;
    case LearningDisposition::kCancelLearning:
      converter->RevertLearning(id, /*revert_all=*/true);
      return;
  }
}

void Session::ClearUndoContext() {
  // Text Undo ends, and with it every learning it could still revert.
  for (UndoEntry& entry : undo_contexts_) {
    ResolveLearning(entry.learning_id, LearningDisposition::kKeep);
  }
  undo_contexts_.clear();
  undo_entry_pushed_ = false;
  ResolveLearning(learning_outside_undo_, LearningDisposition::kKeep);
}

void Session::ClearUndoForCompositionEdit() {
  // An edit of the composition ends text Undo. The committed text is still
  // in front of the caret, so the learning of its commit is not ended.
  const uint64_t learning = std::exchange(LastCommitLearning(), 0);
  ClearUndoContext();
  HoldLearningOutsideUndo(learning);
}

void Session::HoldLearningOutsideUndo(uint64_t learning_id) {
  ResolveLearning(learning_outside_undo_, LearningDisposition::kKeep);
  learning_outside_undo_ = learning_id;
  // Typed or committed under protection, it is not taken past protection.
  if (!CanPersistPersonalization() ||
      context_->client_context().is_private_input()) {
    ResolveLearning(learning_outside_undo_, LearningDisposition::kKeep);
  }
}


uint64_t& Session::LastCommitLearning() {
  return HasUndoContext() ? undo_contexts_.back().learning_id
                          : learning_outside_undo_;
}

bool Session::HasUndoContext() const { return !undo_contexts_.empty(); }

bool Session::ClientRevisionChanged(const commands::Command& command) const {
  const commands::Input& input = command.input();
  return input.has_context() && input.context().has_revision() &&
         client_revision_.has_value() &&
         *client_revision_ != input.context().revision();
}

void Session::FollowClientRevision(const commands::Command& command) {
  const commands::Input& input = command.input();
  if (!input.has_context() || !input.context().has_revision()) return;
  const auto delegated =
      std::exchange(delegated_backspace_revision_, std::nullopt);
  if (ClientRevisionChanged(command)) {
    DiscardRetry();
    if (delegated != input.context().revision()) {
      context_->mutable_converter()->RenewLearningContext(FieldLearningEnd());
    }
    ClearUndoContext();
  }
  client_revision_ = input.context().revision();
}

void Session::MaybeSetUndoStatus(commands::Command* command,
                                 const UndoEntry* committed) const {
  if (HasUndoContext() && !ClientRevisionChanged(*command)) {
    command->mutable_output()->mutable_status()->set_undo_available(true);
  }
  // A direct or combined result may not represent the reversible commit.
  // Never reuse a previous commit's ID, even for an identical spelling.
  if (committed != nullptr && command->output().has_result()) {
    const commands::Result& result = command->output().result();
    const commands::Result& saved = context_->output().result();
    if (!result.value().empty() && result.value() == saved.value() &&
        result.cursor_offset() == saved.cursor_offset()) {
      command->mutable_output()->mutable_result()->set_undo_id(committed->id);
    }
  }
}

void Session::EnsureIMEIsOn() {
  if (context_->state() == ImeContext::DIRECT) {
    SetSessionState(ImeContext::PRECOMPOSITION, context_.get());
  }
}

// Commands and keys use the same rules for a held display and a pending
// check. A command also specifies who supplies the output after it runs.
enum class Session::LiveTextUse {
  kPreserve,       // Leave both live and Space checks alone.
  kUseShown,       // Edit the reading or use the list as shown.
  kCommit,         // Commit the displayed text.
  kUseConversion,  // Act on the checked conversion.
  kLeave,          // End the hold without asking for a check.
};

enum class Session::InputHandling {
  kQueryOrCallback,  // No new user action, produces its own output.
  kCandidate,        // Only an accepted row starts a new user action.
  kSwitchMode,       // Update the mode without ending the conversion.
  kKeepShown,        // Keep the live display if the operation left it active.
  kOwnOutput,        // Use the operation's output.
};

struct Session::CommandPolicy {
  LiveTextUse text;
  InputHandling handling;

  static CommandPolicy For(commands::SessionCommand::CommandType type) {
    using C = commands::SessionCommand;
    switch (type) {
      case C::NONE:
      case C::GET_STATUS:
      case C::APPLY_ZENZ_LIVE_CORRECTION:
      case C::RESUME_COMMAND_SEQUENCE:
        return {LiveTextUse::kPreserve, InputHandling::kQueryOrCallback};

      // The converter must accept the displayed row before a click can
      // interrupt an existing check or command sequence.
      case C::SELECT_CANDIDATE:
      case C::HIGHLIGHT_CANDIDATE:
      case C::SUBMIT_CANDIDATE:
      case C::PIN_CANDIDATE:
      case C::UNPIN_CANDIDATE:
      case C::DELETE_CANDIDATE_FROM_HISTORY:
        return {LiveTextUse::kPreserve, InputHandling::kCandidate};
      case C::REQUEST_NWP:
        return {LiveTextUse::kUseShown, InputHandling::kOwnOutput};

      case C::CONVERT_PREV_PAGE:
      case C::CONVERT_NEXT_PAGE:
        return {LiveTextUse::kUseConversion, InputHandling::kOwnOutput};
      case C::SUBMIT:
      case C::TURN_OFF_IME:
        return {LiveTextUse::kCommit, InputHandling::kOwnOutput};

      case C::SWITCH_COMPOSITION_MODE:
        return {LiveTextUse::kPreserve, InputHandling::kSwitchMode};
      case C::SWITCH_INPUT_FIELD_TYPE:
      case C::TURN_ON_IME:
      case C::STOP_KEY_TOGGLING:
      case C::UNDO:
      case C::RECONVERT_SELECTION_OR_INSERT_SPACE:
        return {LiveTextUse::kPreserve, InputHandling::kKeepShown};
      case C::RESTORE_UNDONE_EDIT:
        return {LiveTextUse::kPreserve, InputHandling::kOwnOutput};

      default:
        return {LiveTextUse::kLeave, InputHandling::kKeepShown};
    }
  }
};

// Restore only the per-call restriction, not the field declaration or the
// restriction attached to the composition this call actually edited.
struct Session::InputPersistenceScope {
  InputPersistenceScope(Session& session, commands::Command* command)
      : session(session),
        command(command),
        previous(session.input_blocks_persistence_),
        previous_field(session.input_protects_field_) {
    session.BeginInput(command);
  }
  ~InputPersistenceScope() {
    // A rejected action can still carry a valid host declaration. Report its
    // policy so the Client can also verify a later replay of this edit.
    if (!session.CanPersistPersonalization()) {
      command->mutable_output()->set_private_input(true);
    }
    session.input_blocks_persistence_ = previous;
    session.input_protects_field_ = previous_field;
  }
  Session& session;
  commands::Command* command;
  const bool previous;
  const bool previous_field;
};

void Session::BeginInput(commands::Command* command) {
  const auto& input = command->input();
  // Callbacks can carry a copy of old settings, not a new declaration from
  // the host. In particular they cannot lift protection on the visible edit.
  const bool declaration = commands::CanDeclarePrivateInput(input);
  const bool external_private = input.context().is_private_input();
  if (declaration && input.context().has_is_private_input()) {
    private_input_field_ = external_private;
  }
  const bool editing =
      context_->state() & (ImeContext::COMPOSITION | ImeContext::CONVERSION);
  const auto& snapshot = context_->client_context();
  const bool protected_edit =
      editing && (snapshot.is_private_input() ||
                  snapshot.input_field_type() == commands::Context::PASSWORD);
  // A selection may outlive a change in input protection. Keep it private
  // for conversion and learning once either endpoint requires protection.
  if (context_->reconverting_selection() &&
      (context_->client_context().input_field_type() ==
           commands::Context::PASSWORD ||
       input.context().input_field_type() == commands::Context::PASSWORD)) {
    auto* selection = context_->mutable_client_context();
    selection->clear_preceding_text();
    selection->clear_zenz_preceding_text();
    selection->clear_following_text();
    selection->set_input_field_type(commands::Context::PASSWORD);
    command->mutable_input()->mutable_context()->set_input_field_type(
        commands::Context::PASSWORD);
  }
  NoteZenzInputField(input);
  if (!IsZenzAllowedForInput()) {
    // A focused prediction belongs to the previous field. Retiring its
    // list alone would still let Enter commit the row (or Esc its reading).
    if (context_->converter().CheckState(
            EngineConverterInterface::PREDICTION)) {
      ClearPendingRerankedPreeditCommitAfterConvertCancel();
      context_->mutable_converter()->RenewLearningContext(FieldLearningEnd());
      context_->mutable_converter()->Reset();
      SetStateToPredompositionAndCancel(context_.get());
      ClearLiveConversionState();
      live_text_until_redraw_.reset();
      DiscardRetry();
    }
    bool has_prediction_undo = false;
    for (const auto& entry : undo_contexts_) {
      if (entry.context && entry.context->converter().CheckState(
                               EngineConverterInterface::PREDICTION)) {
        has_prediction_undo = true;
        break;
      }
    }
    if (has_prediction_undo) ClearUndoContext();
    InvalidatePredictions();
  }
  if (!input.has_context() && zenz_password_input_) {
    command->mutable_input()->mutable_context()->set_input_field_type(
        commands::Context::PASSWORD);
  }
  // Explicit pinning is governed by the current field and privacy mode.
  // Leaving incognito cannot authorize automatic learning of the old edit.
  const bool explicit_pin =
      !input.has_key() && input.has_command() &&
      (input.command().type() == commands::SessionCommand::PIN_CANDIDATE ||
       input.command().type() == commands::SessionCommand::UNPIN_CANDIDATE);
  const bool earlier_incognito = editing && context_->edited_incognito() &&
                                 !IsIncognito(*context_) && !explicit_pin;
  input_protects_field_ = private_input_field_ || external_private ||
                          protected_edit || !IsZenzAllowedForInput();
  input_blocks_persistence_ = input_protects_field_ || earlier_incognito;
  if (input_blocks_persistence_) {
    // A password field is seen when the command is sent, also for a callback:
    // unlike a declaration, it cannot be an old copy.
    if (editing && input_protects_field_ &&
        (declaration || private_input_field_ || protected_edit ||
         !IsZenzAllowedForInput())) {
      context_->mutable_client_context()->set_is_private_input(true);
    }
    // The converter consumes the current request at commit, not the frozen
    // context. Do not lose protection if this command omitted its context.
    command->mutable_input()->mutable_context()->set_is_private_input(true);
  }
  // Only a read-only status query or a callback for this live generation may
  // intervene. Normal actions in other sessions also age conversion history.
  const auto type = input.command().type();
  if (!input.has_command() || input.has_key() ||
      (type != commands::SessionCommand::GET_STATUS &&
       type != commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION) ||
      FieldLearningEnd() != LearningEnd::kNow ||
      ClientRevisionChanged(*command) ||
      (input.has_context() && input.context().ByteSizeLong() != 0 &&
       input.context().SerializeAsString() !=
           context_->client_context().SerializeAsString())) {
    InvalidateShownConversion();
  }
  settled_zenz_check_output_.reset();
  const auto* check = ZenzCheck();
  if ((retry_round_ &&
       retry_round_->protected_input != input_blocks_persistence_) ||
      (check && check->retry_protection.has_value() &&
       *check->retry_protection != input_blocks_persistence_)) {
    DiscardRetry();
  }
  EndZenzFixTakenIfOver();
  // Config and Request arrive separately. Only the effective mode at the
  // next key, command or callback can affect an unseen conversion.
  const bool incognito = IsIncognito(*context_);
  if (std::exchange(last_input_incognito_, incognito) != incognito) {
    RefreshPendingConversionForPrivacy();
  }
}

void Session::CancelCommandSequence() {
  ++command_sequence_generation_;
  pending_command_sequence_.clear();
  pending_command_sequence_key_.clear();
  command_sequence_waits_for_reconversion_ = false;
}

// Only navigation starts a new check on a held display. A commit waits
// for an existing check or uses what the user saw.
bool Session::PrepareLiveText(LiveTextUse use, const absl::Time latest) {
  const bool navigate = use == LiveTextUse::kUseConversion;
  const bool wait = navigate || use == LiveTextUse::kCommit;
  if (wait || use == LiveTextUse::kLeave) {
    ReleaseUncheckedLiveDisplay(/*check=*/navigate);
  }
  if (ZenzCheck() != nullptr) {
    if (wait && (live_conversion_active_ || ZenzSpaceChecking())) {
      SettleZenzCheck(/*shown=*/nullptr, latest);
    } else if (ZenzSpaceChecking() && use != LiveTextUse::kPreserve) {
      // The command uses the kana on screen. Physical keys have already
      // waited for Space before resolving their bindings.
      CancelPendingZenzLiveCorrection();
    }
  }
  return wait;
}

void Session::FinishInput(commands::Command* command, InputHandling handling) {
  UndoEntry* const committed =
      std::exchange(undo_entry_pushed_, false) && HasUndoContext()
          ? &undo_contexts_.back()
          : nullptr;
  if (handling != InputHandling::kSwitchMode) {
    UpdateZenzRejections(*command, committed);
    if (context_->state() == ImeContext::PRECOMPOSITION) {
      zenz_reverted_changes_.clear();
    }
    if (context_->state() != ImeContext::CONVERSION) {
      zenz_fix_put_aside_.clear();
      zenz_space_fix_.reset();
      live_conversion_active_ = false;
      // Space with live conversion off waits in the composition.
      if (!(ZenzSpaceChecking() &&
            context_->state() == ImeContext::COMPOSITION)) {
        ClearZenzLiveCorrectionState();
      }
    }
  }
  EndZenzFixTakenIfOver();
  EndRetryRoundIfChanged();
  if (handling == InputHandling::kKeepShown ||
      handling == InputHandling::kSwitchMode) {
    OutputShownWhileZenzChecks(command);
  }
  OutputSettledZenzCheckIfNone(command);
  MaybeSetUndoStatus(command, committed);
  // A composition-mode notification updates the menu. The Mac does not
  // apply its preedit to the editor.
  if (handling != InputHandling::kSwitchMode) {
    UpdateLiveTextAfterOutput(command->output());
  }
  if (handling != InputHandling::kQueryOrCallback && IsIncognito(*context_) &&
      (context_->state() &
       (ImeContext::COMPOSITION | ImeContext::CONVERSION))) {
    context_->MarkEditedIncognito();
  }
  if (input_protects_field_ && handling != InputHandling::kQueryOrCallback &&
      !command->output().replay_key_after_commit() &&
      (context_->state() &
       (ImeContext::COMPOSITION | ImeContext::CONVERSION))) {
    // A visible suggestion can supply an older ImeContext after BeginInput.
    // Its selected text does not withdraw the restriction on the same edit.
    context_->mutable_client_context()->set_is_private_input(true);
  }
  StyleRetryOutput(command->mutable_output());
  ProjectPassiveSuggestions(command->mutable_output());
  MarkPredictionKey(command->mutable_output());
  if (command->input().has_key() &&
      context_->state() == ImeContext::COMPOSITION)
    MaybePrepareRerank();
}

void Session::MaybePrepareRerank() {
  // Queue the text-free hint after ending the preceding check. A new
  // key can still cancel it, so the first verification also opts in.
  const auto& config = context_->GetConfig();
  if (config.use_rinna_reranking() && config.use_zenz_live_correction() &&
      context_->composer().GetLength() == 1 && IsZenzAllowedForInput() &&
      !ZenzCheck() && !context_->reconverting_selection() &&
      CanPersistPersonalization()) {
    ZenzLiveRequest hint;
    hint.prepare_rerank = true;
    hint.probe_homophones = true;
    EnsureZenzLiveCorrector()->Submit(std::move(hint));
  }
}

bool Session::SendCommand(commands::Command* command) {
  // An abandoned preview must leave the committed state intact. In
  // particular, do not run the normal input or learning transitions.
  if (command->input().command().type() ==
      commands::SessionCommand::PREPARE_UNDO) {
    return PrepareUndo(command);
  }
  // The Kana key pressed twice acts as a key: the path of Ctrl+J and Ctrl+K.
  if (command->input().has_command() &&
      command->input().command().type() ==
          commands::SessionCommand::TOGGLE_HIRAGANA_KATAKANA) {
    return SendKeyInternal(command, /*toggle_hiragana_katakana=*/true);
  }
  const InputPersistenceScope persistence(*this, command);
  // A status query asks, as TEST_SEND_KEY and PREPARE_UNDO do: the next
  // command that acts follows the revision (client.cc keeps it out of the
  // replay history for the same reason).
  if (command->input().command().type() !=
      commands::SessionCommand::GET_STATUS) {
    FollowClientRevision(*command);
  }
  // An ordinary focus-loss SUBMIT suppresses prediction/segment learning,
  // but still records an explicit Zenz turn-down or its withdrawal (#167).
  // Its synthetic bit is not a declaration from the host.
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

  const auto& request = command->input().command();
  const auto type = request.type();
  const auto policy = CommandPolicy::For(type);
  const bool user_action = policy.handling != InputHandling::kQueryOrCallback;
  zenz_key_fix_unseen_ = user_action && IsZenzFixUnseen();
  // Reconversion can be the expected acknowledgement of a suspended macro.
  if (user_action && policy.handling != InputHandling::kCandidate &&
      !(type == commands::SessionCommand::CONVERT_REVERSE &&
        command_sequence_waits_for_reconversion_)) {
    CancelCommandSequence();
  }
  PrepareLiveText(policy.text);
  if (policy.handling == InputHandling::kSwitchMode &&
      !request.has_composition_mode()) {
    return false;
  }

  if (policy.handling == InputHandling::kCandidate) {
    // No row, including an ID-only callback, belongs to a hidden list.
    const auto outcome = retry_round_ ? CandidateCommandOutcome::kIgnored
                                      : ExecuteCandidateCommand(command);
    if (outcome == CandidateCommandOutcome::kIgnored) {
      OutputUnappliedAction(command);
      StyleRetryOutput(command->mutable_output());
      return type != commands::SessionCommand::HIGHLIGHT_CANDIDATE;
    }
    CancelCommandSequence();
    FinishInput(command, policy.handling);
    return outcome != CandidateCommandOutcome::kSelectedOnly;
  }
  const bool result = ExecuteSessionCommand(command);
  if (type == commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION &&
      !command->output().consumed()) {
    // A stale callback is a diagnostic snapshot, not a redraw. In
    // particular it must not release the last displayed text for Enter.
    StyleRetryOutput(command->mutable_output());
    return result;
  }
  FinishInput(command, policy.handling);
  return result;
}

bool Session::SwitchCompositionMode(commands::Command* command) {
  const auto mode = command->input().command().composition_mode();
  switch (mode) {
    case commands::DIRECT:
      return false;  // TODO(komatsu): Implement here.
    case commands::HIRAGANA:
      return CompositionModeHiragana(command);
    case commands::FULL_KATAKANA:
      return CompositionModeFullKatakana(command);
    case commands::HALF_ASCII:
      return CompositionModeHalfASCII(command);
    case commands::FULL_ASCII:
      return CompositionModeFullASCII(command);
    case commands::HALF_KATAKANA:
      return CompositionModeHalfKatakana(command);
    default:
      LOG(ERROR) << "Unknown mode: " << mode;
      return false;
  }
}

bool Session::ExecuteSessionCommand(commands::Command* command) {
  using C = commands::SessionCommand;
  switch (command->input().command().type()) {
    case C::SWITCH_COMPOSITION_MODE:
      return SwitchCompositionMode(command);
    case C::NONE:
      return DoNothing(command);
    case C::REVERT:
      return Revert(command);
    case C::SUBMIT:
      return Commit(command);
    case C::GET_STATUS:
      return GetStatus(command);
    case C::CONVERT_REVERSE:
      return ConvertReverse(command);
    case C::UNDO:
      return Undo(command);
    case C::RESTORE_UNDONE_EDIT:
      return RestoreUndoneEdit(command);
    case C::RESET_CONTEXT:
      return ResetContext(command);
    case C::MOVE_CURSOR:
      return MoveCursorTo(command);
    case C::SWITCH_INPUT_FIELD_TYPE:
      return SwitchInputFieldType(command);
    case C::UNDO_OR_REWIND:
      return UndoOrRewind(command);
    case C::COMMIT_RAW_TEXT:
      return CommitRawText(command);
    case C::CONVERT_PREV_PAGE:
      PromoteLiveConversionForConversionCommand();
      return ConvertPrevPage(command);
    case C::CONVERT_NEXT_PAGE:
      PromoteLiveConversionForConversionCommand();
      return ConvertNextPage(command);
    case C::TURN_ON_IME:
      return MakeSureIMEOn(command);
    case C::TURN_OFF_IME:
      return MakeSureIMEOff(command);
    case C::STOP_KEY_TOGGLING:
      return StopKeyToggling(command);
    case C::UPDATE_COMPOSITION:
      return UpdateComposition(command);

    case C::APPLY_ZENZ_LIVE_CORRECTION:
      return ApplyZenzLiveCorrection(command);
    case C::RESUME_COMMAND_SEQUENCE:
      return ResumeCommandSequence(command);

    case C::RECONVERT_SELECTION_OR_INSERT_SPACE:
      // This command is a client-side callback command.  It should normally be
      // handled by the TSF client from Output::Callback.  If it reaches the
      // server through SendCommand unexpectedly, consume it without changing the
      // current composition.
      return DoNothing(command);

    case C::REQUEST_NWP: {
      ConversionPreferences conversion_preferences =
          context_->converter().conversion_preferences();
      conversion_preferences.request_suggestion =
          command->input().request_suggestion();
      // Resets converter's state (e.g. previous segments).
      // NWP will be generated from surrounding text given by the client.
      context_->mutable_converter()->Reset();
      const bool result = context_->mutable_converter()->Suggest(
          context_->composer(), command->input().context(),
          conversion_preferences);
      if (result) {
        Output(command);
      }
      return result;
    }
    default:
      LOG(WARNING) << "Unknown command type: " << command->input().command().type();
      return DoNothing(command);
  }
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
      // An unbound key passes through, here as in SendKey() (#330).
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
    if (key_command == keymap::PrecompositionState::UNDO &&
        (!HasUndoContext() || ClientRevisionChanged(*command))) {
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
  const InputPersistenceScope persistence(*this, command);
  FollowClientRevision(*command);
  zenz_key_fix_unseen_ = IsZenzFixUnseen();
  // A physical key always invalidates a suspended macro.
  CancelCommandSequence();
  if (ZenzSpaceChecking()) {
    // A key while Space waits for Zenz acts on Space's conversion: it waits
    // for the check (see SettleZenzCheck).
    SettleZenzCheck();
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

  FinishInput(command, InputHandling::kOwnOutput);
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

    // A compound binding can change the conversion and then ask to retry
    // before FinishInput sees the last step.
    if (i != 0 && retry_round_) EndRetryRoundIfChanged();
    if (!ExecuteCommandName(command_name, command)) {
      // A rejected commit has already redrawn the unchanged conversion.
      // Keep that response (and any earlier successful results) without
      // trying a second redraw or executing the rest of the key binding.
      if (command->output().consumed() && command->output().has_preedit()) {
        AccumulateCommandOutput(command->output(), &consumed,
                                &has_accumulated_result, &accumulated_result,
                                &final_output);
        *command->mutable_output() = std::move(final_output);
        return true;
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
  // Explicit kana changes and conversion operate on the reading. Other
  // editing commands act on the selection exactly as it is displayed.
  const auto on_reading = [&](auto action) {
    if (PrepareSelectionReading()) return (this->*action)(command);
    command->mutable_output()->set_consumed(true);
    OutputComposition(command);
    return true;
  };
  switch (key_command) {
    case keymap::CompositionState::INSERT_CHARACTER:
      return InsertCharacter(command);

    case keymap::CompositionState::COMMIT:
      return Commit(command);

    case keymap::CompositionState::COMMIT_FIRST_SUGGESTION:
      return CommitFirstSuggestion(command);

    case keymap::CompositionState::CONVERT:
      return Convert(command);

    case keymap::CompositionState::RETRY_CONVERSION:
      return RetryConversion(command);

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
      return on_reading(&Session::ConvertToHiragana);

    case keymap::CompositionState::CONVERT_TO_FULL_KATAKANA:
      return on_reading(&Session::ConvertToFullKatakana);

    case keymap::CompositionState::CONVERT_TO_HALF_KATAKANA:
      return on_reading(&Session::ConvertToHalfKatakana);

    case keymap::CompositionState::CONVERT_TO_HALF_WIDTH:
      return ConvertToHalfWidth(command);

    case keymap::CompositionState::CONVERT_TO_FULL_ALPHANUMERIC:
      return ConvertToFullASCII(command);

    case keymap::CompositionState::CONVERT_TO_HALF_ALPHANUMERIC:
      return ConvertToHalfASCII(command);

    case keymap::CompositionState::SWITCH_KANA_TYPE:
      return on_reading(&Session::SwitchKanaType);

    case keymap::CompositionState::DISPLAY_AS_HIRAGANA:
      return on_reading(&Session::DisplayAsHiragana);

    case keymap::CompositionState::DISPLAY_AS_FULL_KATAKANA:
      return on_reading(&Session::DisplayAsFullKatakana);

    case keymap::CompositionState::DISPLAY_AS_HALF_KATAKANA:
      return on_reading(&Session::DisplayAsHalfKatakana);

    case keymap::CompositionState::TRANSLATE_HALF_WIDTH:
      // Half-width numbers and letters use their spelling, not a reading
      // of the number or a phonetic transcription of the letters.
      if (context_->composer().editing_selection() &&
          Util::IsAscii(context_->composer().GetQueryForConversion())) {
        return TranslateHalfASCII(command);
      }
      return on_reading(&Session::TranslateHalfWidth);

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
      // Open on the displayed word. PredictAndConvert (Tab) can also use
      // ConvertNext, but its own binding still advances a candidate.
      return retry_round_ ? OpenListOnShownText(command) : ConvertNext(command);

    case keymap::ConversionState::CONVERT_PREV:
      return retry_round_ ? OpenListOnShownText(command) : ConvertPrev(command);

    case keymap::ConversionState::CONVERT_NEXT_PAGE:
      return ConvertNextPage(command);

    case keymap::ConversionState::CONVERT_PREV_PAGE:
      return ConvertPrevPage(command);

    case keymap::ConversionState::RETRY_CONVERSION:
      return RetryConversion(command);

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
    // A key the precomposition keymap does not bind goes to the application,
    // whatever it does elsewhere: Esc or Ctrl+Z ends the learning revert and
    // keeps the learning, as any other key does (#330). A keymap that binds
    // Revert to it keeps that role.
    return EchoBackAndClearUndoContext(command);
  }

  // Update the client context (if any) for later use. Note that the client
  // context is updated only here. In other words, we will stop updating the
  // client context once a conversion starts (mainly for performance reasons).
  const bool previous_private = context_->client_context().is_private_input() ||
                                context_->client_context().input_field_type() ==
                                    commands::Context::PASSWORD;
  if (command->has_input() && command->input().has_context()) {
    *context_->mutable_client_context() = command->input().context();

  } else {
    context_->mutable_client_context()->Clear();

  }
  if (previous_private && !input_blocks_persistence_) {
    commands::BreakPrivateHistoryLink(*context_->mutable_client_context());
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

bool Session::ResolveCompositionBinding(
    const commands::KeyEvent& binding_key,
    keymap::CommandSequence* sequence) const {
  const keymap::KeyMapManager& keymap = context_->GetKeyMapManager();
  return context_->converter().CheckState(EngineConverterInterface::SUGGESTION)
             ? keymap.GetCommandSequenceSuggestion(binding_key, sequence)
             : keymap.GetCommandSequenceComposition(binding_key, sequence);
}

bool Session::SendKeyCompositionState(const commands::KeyEvent& binding_key,
                                      commands::Command* command,
                                      const bool toggle_hiragana_katakana) {
  if (toggle_hiragana_katakana) {
    return ExecuteCommandSequence({HiraganaKatakanaToggleCommand()}, command);
  }
  keymap::CommandSequence command_sequence;
  if (!ResolveCompositionBinding(binding_key, &command_sequence)) {
    // The Mac layouts leave Shift+Space unbound. Use the same ASCII space
    // insertion as layouts that bind Shift+Space to Convert.
    if (binding_key.special_key() == commands::KeyEvent::SPACE &&
        KeyEventUtil::IsShift(KeyEventUtil::GetModifiers(binding_key)) &&
        HasMixedAsciiEnding(*context_, command->input(),
                            context_->composer().GetQueryForConversion())) {
      return Convert(command);
    }
    return DoNothing(command);
  }
  return ExecuteCommandSequence(command_sequence, command);
}

bool Session::BackspaceInConversion(commands::Command* command) {
  if (context_->use_live_conversion()) {
    TakeConversionAsLiveText();
    return Backspace(command);
  }
  if (!ConvertCancel(command)) {
    return false;
  }
  // Only the edited reading is reported.
  command->mutable_output()->Clear();
  context_->mutable_composer()->MoveCursorToEnd();
  return Backspace(command);
}

bool Session::CanContinueConversion(const commands::Input& input) const {
  const composer::Composer& composer = context_->composer();
  const auto mode = composer.GetInputMode();
  return context_->conversion_started_live() &&
         context_->use_live_conversion() &&
         context_->converter().CanResumeLiveEditing() &&
         composer.EnableInsert() &&
         composer.GetInputFieldType() == commands::Context::NORMAL &&
         input.context().input_field_type() == commands::Context::NORMAL &&
         mode != transliteration::HALF_ASCII &&
         mode != transliteration::FULL_ASCII &&
         input.key().input_style() == commands::KeyEvent::FOLLOW_MODE &&
         !ShouldCommitLiveConversionBeforeShiftAsciiInput(
             context_->GetConfig(), composer, input.key());
}

void Session::TakeConversionAsLiveText() {
  // What is shown, chosen candidates and kinds included, is the live text
  // that is edited on: the words whose reading is left stay, the word cut
  // or typed on shows its reading in kana, as while typing.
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
}

bool Session::AdoptChosenPrediction() {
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
  // The prediction's reading becomes the text, one segment shown in
  // hiragana, for the key to turn as on a segment.
  composer::Composer typed = context_->composer();
  ClearLiveConversionState();
  context_->mutable_converter()->Cancel();
  SetSessionState(ImeContext::COMPOSITION, context_.get());
  context_->mutable_composer()->EditErase();
  context_->mutable_composer()->InsertCharacterPreedit(key);
  if (!context_->mutable_converter()->ConvertToTransliteration(
          context_->composer(), context_->client_context(),
          transliteration::HIRAGANA)) {
    // The prediction is gone: the key acts on what was typed.
    LOG(ERROR) << "Conversion of the prediction failed.";
    *context_->mutable_composer() = std::move(typed);
    return true;
  }
  SetSessionState(ImeContext::CONVERSION, context_.get());
  context_->mutable_converter()->SetCandidateListVisible(false);
  return true;
}

struct Session::ConversionBinding {
  keymap::CommandSequence sequence;
  keymap::ConversionState::Commands first = keymap::ConversionState::NONE;
  bool prediction = false;
  bool legacy_backspace = false;

  bool ChangesKind() const {
    return sequence.size() == 1 && ChangesCharacterKind(first);
  }

  // Once the live text has been checked, choose how to enter the binding.
  // kExecute leaves the live presentation in place for the command itself.
  enum class Action {
    kExecute,
    kOpenList,
    kCommit,
    kPredict,
    kEndCheck,
    kPromote,
  };

  Action LiveAction(bool has_fix) const {
    switch (first) {
      case keymap::ConversionState::CONVERT_NEXT:
      case keymap::ConversionState::CONVERT_PREV:
        // The first candidate key opens the list on the text already shown.
        if (!prediction && sequence.size() == 1) return Action::kOpenList;
        break;
      case keymap::ConversionState::COMMIT:
        return Action::kCommit;
      case keymap::ConversionState::IME_OFF:
        if (has_fix) return Action::kExecute;
        break;
      case keymap::ConversionState::PREDICT_AND_CONVERT:
        return Action::kPredict;
      case keymap::ConversionState::DELETE_SELECTED_CANDIDATE:
        // While typing, there is no chosen candidate to delete.
        if (!has_fix) return Action::kEndCheck;
        break;
      case keymap::ConversionState::RETRY_CONVERSION:
      case keymap::ConversionState::COMMIT_FIRST_SUGGESTION:
      case keymap::ConversionState::BACKSPACE:
      case keymap::ConversionState::INSERT_CHARACTER:
        return Action::kExecute;
      default:
        break;
    }
    return Action::kPromote;
  }
};

// Resolve the binding against what is visible before waiting for a check.
// Keep the sequence intact: the dispatcher resolves later steps in the
// state produced by the preceding step.
Session::ConversionBinding Session::ResolveConversionBinding(
    const commands::KeyEvent& binding_key, const commands::KeyEvent& input_key,
    bool toggle_hiragana_katakana) const {
  ConversionBinding binding;
  binding.prediction =
      context_->converter().CheckState(EngineConverterInterface::PREDICTION);
  const auto& manager = context_->GetKeyMapManager();
  const bool live = live_conversion_active_ &&
                    context_->use_live_conversion();
  const bool fix = VisibleZenzFix() != nullptr;
  bool specialized = false;
  auto& sequence = binding.sequence;
  if (toggle_hiragana_katakana) {
    // Decide the direction on the prediction before adopting its reading.
    // Otherwise follow the hiragana path until the segment is chosen.
    sequence = {binding.prediction ? HiraganaKatakanaToggleCommand()
                                   : "DisplayAsHiragana"};
  } else if (binding.prediction) {
    manager.GetCommandSequencePrediction(binding_key, &sequence);
  } else if (live && fix) {
    manager.GetCommandSequenceZenzLiveConversion(binding_key, &sequence,
                                                 &specialized);
  } else if (fix || IsZenzSpaceFixShown()) {
    manager.GetCommandSequenceZenzConversion(binding_key, &sequence,
                                             &specialized);
  } else if (live) {
    manager.GetCommandSequenceLiveConversion(binding_key, &sequence,
                                             &specialized);
  } else {
    manager.GetCommandSequenceConversion(binding_key, &sequence);
  }

  // A passive suggestion can override only an ordinary fallback, and only
  // with a single suggestion action. Committing here takes the live text.
  if (live && !binding.prediction && !specialized && !toggle_hiragana_katakana &&
      IsPassiveLiveSuggestionCandidateWindow(live_suggestion_.candidate_window)) {
    keymap::CommandSequence suggestion;
    if (manager.GetCommandSequenceExplicitSuggestion(binding_key,
                                                     &suggestion) &&
        suggestion.size() == 1) {
      if (suggestion.front() == "CommitFirstSuggestion") {
        sequence = {"Commit"};
      } else if (suggestion.front() == "PredictAndConvert") {
        sequence = std::move(suggestion);
      }
    }
  }
  if (sequence.empty() ||
      !manager.ResolveConversionCommandName(sequence.front(), &binding.first)) {
    return {};
  }
  // Older custom tables bound plain Backspace to Cancel. An explicit
  // LiveConversion or ZenzConversion binding always takes precedence.
  binding.legacy_backspace =
      live && !specialized && IsPlainBackspaceKey(input_key) &&
      binding.first == keymap::ConversionState::CANCEL;
  return binding;
}

Session::LiveTextUse Session::GetLiveTextUse(
    keymap::ConversionState::Commands key_command,
    const commands::KeyEvent& key) const {
  switch (key_command) {
    case keymap::ConversionState::COMMIT_FIRST_SUGGESTION:
      // The result of trying the suggestion determines whether the currently
      // displayed text or its check can be discarded.
      return LiveTextUse::kPreserve;
    case keymap::ConversionState::RETRY_CONVERSION:
      // It compares what is shown before and after the wait.
      return LiveTextUse::kPreserve;
    // Commit all or part of the text shown.
    case keymap::ConversionState::COMMIT:
    case keymap::ConversionState::COMMIT_SEGMENT:
    case keymap::ConversionState::IME_OFF:
    case keymap::ConversionState::INSERT_SPACE:
    case keymap::ConversionState::INSERT_ALTERNATE_SPACE:
    case keymap::ConversionState::INSERT_HALF_SPACE:
    case keymap::ConversionState::INSERT_FULL_SPACE:
      return LiveTextUse::kCommit;
    // Use the checked conversion for navigation and input-mode changes.
    case keymap::ConversionState::SEGMENT_FOCUS_LEFT:
    case keymap::ConversionState::SEGMENT_FOCUS_RIGHT:
    case keymap::ConversionState::SEGMENT_FOCUS_FIRST:
    case keymap::ConversionState::SEGMENT_FOCUS_LAST:
    case keymap::ConversionState::SEGMENT_WIDTH_EXPAND:
    case keymap::ConversionState::SEGMENT_WIDTH_SHRINK:
    case keymap::ConversionState::CONVERT_NEXT_PAGE:
    case keymap::ConversionState::CONVERT_PREV_PAGE:
    case keymap::ConversionState::CONVERT_PREV:
    case keymap::ConversionState::CONVERT_NEXT:
    // SWITCH_COMPOSITION_MODE sent as a command leaves live text alone.
    case keymap::ConversionState::TOGGLE_ALPHANUMERIC_MODE:
    case keymap::ConversionState::COMPOSITION_MODE_HIRAGANA:
    case keymap::ConversionState::COMPOSITION_MODE_FULL_KATAKANA:
    case keymap::ConversionState::COMPOSITION_MODE_HALF_KATAKANA:
    case keymap::ConversionState::COMPOSITION_MODE_FULL_ALPHANUMERIC:
    case keymap::ConversionState::COMPOSITION_MODE_HALF_ALPHANUMERIC:
      return LiveTextUse::kUseConversion;
    // Shift+letter commits the text first (where it is set to).
    case keymap::ConversionState::INSERT_CHARACTER:
      return ShouldCommitLiveConversionBeforeShiftAsciiInput(
                 context_->GetConfig(), context_->composer(), key)
                 ? LiveTextUse::kCommit
                 : LiveTextUse::kUseShown;
    case keymap::ConversionState::BACKSPACE:
      return LiveTextUse::kUseShown;
    default:
      return LiveTextUse::kLeave;
  }
}

bool Session::SendKeyConversionState(const commands::KeyEvent& binding_key,
                                     commands::Command* command,
                                     const bool toggle_hiragana_katakana) {
  const auto& input_key = command->input().key();
  const ConversionBinding binding = ResolveConversionBinding(
      binding_key, input_key, toggle_hiragana_katakana);
  const auto& sequence = binding.sequence;
  if (sequence.empty()) {
    return DoNothing(command);
  }
  if (binding.prediction && binding.ChangesKind() && AdoptChosenPrediction()) {
    return ExecuteCommandSequence(sequence, command);
  }

  if (binding.legacy_backspace) {
    return Backspace(command);
  }

  const auto key_command = binding.first;
  const bool waits_for_check =
      live_conversion_active_ &&
      PrepareLiveText(GetLiveTextUse(key_command, input_key));

  const PendingZenzLiveCorrection* const shown_check = ZenzCheck();
  const ZenzLiveShown* const shown_fix = VisibleZenzFix();
  ZenzDebugOutput(absl::StrCat(
      "[zenz] SendKeyConversionState"
      " key_command=", static_cast<int>(key_command),
      " live_conversion_active=", ZenzBool(live_conversion_active_),
      " ", ZenzRedactedTextStats("live_key", live_conversion_key_),
      " ", ZenzRedactedTextStats("live_value", live_conversion_value_),
      " pending_zenz_pending=", ZenzBool(shown_check != nullptr),
      " pending_zenz_gen=", shown_check ? shown_check->generation : 0,
      " pending_context_class=",
      shown_check ? absl::string_view(shown_check->context_class) : "",
      " ", ZenzRedactedTextStats("pending_key",
                                  shown_check ? shown_check->key : ""),
      " ", ZenzRedactedTextStats("pending_value",
                                  shown_check ? shown_check->mozc_value : ""),
      " ", ZenzRedactedTextStats("zenz_key", shown_fix ? shown_fix->key : ""),
      " ", ZenzRedactedTextStats("zenz_value",
                                  shown_fix ? shown_fix->value : ""),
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

  // Act on the text now shown. The check may have added or removed a fix.
  if (key_command == keymap::ConversionState::REVERT_ZENZ_TO_MOZC) {
    return RevertShownZenzFix(command);
  }
  if (key_command == keymap::ConversionState::BACKSPACE &&
      !binding.prediction && !live_conversion_active_ &&
      context_->state() == ImeContext::CONVERSION &&
      context_->composer().source_text().empty() && sequence.size() == 1) {
    return BackspaceInConversion(command);
  }

  if (live_conversion_active_) {
    using Action = ConversionBinding::Action;
    const bool has_fix = VisibleZenzFix() != nullptr;
    switch (binding.LiveAction(has_fix)) {
      case Action::kOpenList:
        return OpenListOnShownText(command);
      case Action::kCommit:
        if (has_fix) {
          return CommitDisplayedCorrection(command) &&
                 ExecuteRemainingCommands(sequence, command);
        }
        break;
      case Action::kPredict:
        return PredictAndConvert(command, /*keep_live_on_failure=*/true) &&
               ExecuteRemainingCommands(sequence, command);
      case Action::kEndCheck:
        return FinishZenzCheckWithoutFix(command, "");
      case Action::kExecute:
        return ExecuteCommandSequence(sequence, command);
      case Action::kPromote:
        if (waits_for_check && !PromoteVisibleZenzFixToConversion() &&
            CommitShownZenzFixForKey(key_command, sequence, command)) {
          return true;
        }
        ClearZenzLiveCorrectionState();
        break;
    }
    // Commit and manual conversion operate on ordinary candidates.
    live_conversion_active_ = false;
    context_->mutable_converter()->SetCandidateListVisible(true);
    if (binding.ChangesKind()) {
      context_->mutable_converter()->SegmentFocusLast();
    }
  }
  if (toggle_hiragana_katakana && !binding.prediction) {
    return ExecuteCommandSequence({HiraganaKatakanaToggleCommand()}, command);
  }
  return ExecuteCommandSequence(sequence, command);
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
    if (ZenzLiveShown* const fix = VisibleZenzFix();
        fix != nullptr && !fix->kept_by_convert_next &&
        !PromoteVisibleZenzFixToConversion()) {
      // Promoting changes nothing of the fix when it fails.
      fix->kept_by_convert_next = true;
      return OutputShownLiveConversion(command);
    }
    ClearZenzLiveCorrectionState();
    live_conversion_active_ = false;
  }
  command->mutable_output()->set_consumed(true);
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

bool Session::CommitBeforeTurningOff(commands::Command* command) {
  // Turning off resets the entire composer. Refuse a prefix-only commit
  // before changing either the visible text or its learning/undo state.
  if (context_->converter().SelectedPartialPredictionId()) {
    Output(command);
    return false;
  }
  const std::optional<uint64_t> prior_id =
      HasUndoContext() ? std::optional(undo_contexts_.back().id) : std::nullopt;
  if (!Commit(command)) return false;
  // Clearing old Undo entries is part of leaving the mode, not part of
  // trying to commit. Keep the entry created by a successful final commit.
  if (HasUndoContext() && (!prior_id || undo_contexts_.back().id != *prior_id)) {
    while (undo_contexts_.size() > 1) {
      ResolveLearning(undo_contexts_.front().learning_id,
                      LearningDisposition::kKeep);
      undo_contexts_.pop_front();
    }
  } else {
    ClearUndoContext();
  }
  return true;
}

bool Session::IMEOff(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  if (!CommitBeforeTurningOff(command)) return false;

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
  if (command->input().has_command() &&
      command->input().command().has_composition_mode() &&
      (command->input().command().composition_mode() == commands::DIRECT)) {
    // This is invalid and unsupported usage.
    return false;
  }

  command->mutable_output()->set_consumed(true);
  if (context_->state() != ImeContext::DIRECT) {
    if (!CommitBeforeTurningOff(command)) return false;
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
  // Pass-through keys, an unbound cancel key among them (#330), end the
  // short reversible window and keep the learning.
  if (!IsPureModifierKeyEvent(key_event)) {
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
  if (CanPersistPersonalization()) {
    // The text stays in the document; a surrounding-text match cannot
    // mean that the canceled learning should be kept.
    ResolveLearning(LastCommitLearning(), LearningDisposition::kCancelLearning);
  }

  command->mutable_output()->set_consumed(true);
  Output(command);
  return true;
}

bool Session::Revert(commands::Command* command) {
  ClearPendingRerankedPreeditCommitAfterConvertCancel();

  if (context_->state() == ImeContext::PRECOMPOSITION) {
    if (CanPersistPersonalization()) {
      ResolveLearning(LastCommitLearning(), LearningDisposition::kUndoText);
      const auto& input = command->input();
      if (IsPlainBackspaceKey(input.key()) && input.context().has_revision() &&
          input.context().has_revision_after_delegation()) {
        delegated_backspace_revision_ =
            input.context().revision_after_delegation();
      }
    }
    return EchoBackAndClearUndoContext(command);
  }

  if (!(context_->state() &
        (ImeContext::COMPOSITION | ImeContext::CONVERSION))) {
    return DoNothing(command);
  }

  command->mutable_output()->set_consumed(true);
  // Canceling the composition, like editing it, keeps the last commit's
  // learning for Backspace (#330).
  ClearUndoForCompositionEdit();

  SetStateToPredompositionAndCancel(context_.get());
  ClearLiveConversionState();
  Output(command);
  return true;
}

bool Session::ResetContext(commands::Command* command) {
  delegated_backspace_revision_.reset();
  context_->mutable_converter()->RenewLearningContext(FieldLearningEnd());
  // A form submission can reset the context after a successful commit.
  // Only an actual revert or undo can roll back that learning.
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
  InvalidateShownConversion();
  if (!table) {
    return;
  }
  ClearUndoContext();
  DiscardRetry();
  context_->mutable_composer()->SetTable(std::move(table));
}

void Session::InvalidatePredictions() {
  live_suggestion_ = {};
  context_->mutable_converter()->InvalidatePredictions();
  for (auto& entry : undo_contexts_) {
    if (entry.context)
      entry.context->mutable_converter()->InvalidatePredictions();
  }
}

void Session::SetConfig(std::shared_ptr<const config::Config> config) {
  InvalidateShownConversion();
  DCHECK(config);
  ClearUndoContext();
  // A text the retry key put there stays as one chosen from the list does.
  const bool retried = live_conversion_active_ && retry_round_ != nullptr &&
                       retry_round_->next > 0;
  DiscardRetry();
  // Whether live conversion works here is not the user's setting: this client
  // can suppress it, and a caller can supply an unnormalized config. The
  // config stays what the user chose, for whatever shows or saves it.
  const bool live = config->use_live_conversion() &&
                    !config->use_auto_conversion() &&
                    !suppress_live_conversion_;

  const config::Config& old = context_->GetConfig();
  const bool correction_changed =
      old.use_zenz_live_correction() != config->use_zenz_live_correction();
  // A pending check holds a prompt and scores under one set of options.
  // Never mix those with a different local prompt or send an earlier
  // context to a new endpoint. Color and presentation settings are inert.
  const bool scoring_changed =
      ZenzCheck() != nullptr &&
      (GetZenzLiveCorrectionMinKeyLength(old) !=
           GetZenzLiveCorrectionMinKeyLength(*config) ||
       GetZenzLiveCorrectionLeftContextLength(old) !=
           GetZenzLiveCorrectionLeftContextLength(*config) ||
       old.zenz_live_correction_profile() !=
           config->zenz_live_correction_profile() ||
       old.zenz_live_correction_pipe_name() !=
           config->zenz_live_correction_pipe_name());
  const bool live_changed = context_->live_conversion() != live;
  const bool history_changed =
      old.history_learning_level() != config->history_learning_level() ||
      old.incognito_mode() != config->incognito_mode();
  if (history_changed ||
      old.use_history_suggest() != config->use_history_suggest() ||
      old.presentation_mode() != config->presentation_mode() ||
      (!port::IsMacos() &&
       old.use_realtime_conversion() != config->use_realtime_conversion()) ||
      old.use_dictionary_suggest() != config->use_dictionary_suggest()) {
    InvalidatePredictions();
  } else if (std::clamp<int>(old.suggestions_size(), 1, 9) !=
             std::clamp<int>(config->suggestions_size(), 1, 9)) {
    // Invalidate only passive rows. Tab may already have selected a row
    // from this list; the manual list has no automatic display limit.
    live_suggestion_ = {};
    if (context_->converter().CheckState(
            EngineConverterInterface::SUGGESTION)) {
      context_->mutable_converter()->InvalidatePredictions();
    }
  }
  // A permission granted halfway through an edit is for the next edit.
  // Reuse the existing write barrier, including for partial commits.
  if (history_changed &&
      (context_->state() &
       (ImeContext::COMPOSITION | ImeContext::CONVERSION)) &&
      old.history_learning_level() != config::Config::DEFAULT_HISTORY &&
      config->history_learning_level() == config::Config::DEFAULT_HISTORY) {
    context_->mutable_client_context()->set_is_private_input(true);
  }
  // Settings do not redraw the client. A normal conversion and a correction
  // both remain visible until the next output replaces them.
  LiveText shown;
  if (live_changed || correction_changed) {
    shown = ShownLiveConversionText();
    if (retried && !live) {
      ClearZenzLiveCorrectionState();
      live_conversion_active_ = false;
      context_->mutable_converter()->SetCandidateListVisible(false);
      shown = {};
    } else if (live_conversion_active_ && !live) {
      SetSessionState(ImeContext::COMPOSITION, context_.get());
      context_->mutable_converter()->Cancel();
      ClearLiveConversionState();
    } else {
      // Drop answers requested under the previous settings. In particular,
      // Space with live conversion off leaves the reading intact.
      ClearZenzLiveCorrectionState();
    }
  }
  if (correction_changed) {
    retry_score_pause_ = {};
    retry_reading_pause_ = {};
  }
  if (correction_changed && !config->use_zenz_live_correction()) {
    zenz_rejection_reverted_.reset();
    zenz_rejection_withheld_.clear();
  }
  context_->SetConfig(std::move(config), live);
  if (scoring_changed && ZenzCheck() != nullptr) {
    RefreshPendingConversionForPrivacy();
  }
  if (correction_changed) EndZenzFixTakenIfOver();
  RememberLiveTextUntilRedraw(std::move(shown));
}

void Session::SetRequest(std::shared_ptr<const commands::Request> request) {
  InvalidateShownConversion();
  DCHECK(request);
  ClearUndoContext();
  DiscardRetry();
  if (context_->GetRequest().is_incognito_mode() !=
      request->is_incognito_mode()) {
    InvalidatePredictions();
  }
  context_->SetRequest(std::move(request));
}

void Session::RefreshPendingConversionForPrivacy() {
  // Keep the user's Space or reconversion request. Its next callback or key
  // will convert under the new settings without waiting for the old answer.
  if (PendingZenzLiveCorrection* const check = ZenzCheck();
      check != nullptr && check->space) {
    *check = check->ConversionRequestOnly();
    if (zenz_live_corrector_) {
      zenz_live_corrector_->CancelPending();
    }
    return;
  }
  if (ZenzCheck() != nullptr) {
    CancelPendingZenzLiveCorrection();
  }
  // Only an unseen conversion can be re-ranked. Leave a visible spelling,
  // the user's selection and the candidate IDs in an open window alone.
  const bool unseen = held_live_conversion_display_.has_value() ||
                      (HasLiveTextUntilRedraw() && live_text_until_redraw_->held);
  if (!live_conversion_active_ || !unseen) {
    return;
  }
  LiveText shown = ShownLiveConversionText();
  commands::Command refreshed;
  if (ConvertLiveReading(&refreshed, context_->composer().GetQueryForConversion(),
                         context_->composer().GetStringForPreedit())) {
    // Continue typing from the held display. Navigation can use the new
    // conversion, just as it does after deletion.
    return;
  }
  SetSessionState(ImeContext::COMPOSITION, context_.get());
  if (context_->converter().IsActive()) {
    context_->mutable_converter()->Cancel();
  }
  ClearLiveConversionState();
  RememberLiveTextUntilRedraw(std::move(shown));
}

void Session::SetKeyMapManager(
    std::shared_ptr<const mozc::keymap::KeyMapManager> key_map_manager) {
  InvalidateShownConversion();
  DCHECK(key_map_manager);
  DiscardRetry();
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

  const bool defer = command->input().command().defer_reconversion();
  auto* composer = context_->mutable_composer();
  const bool ready = defer
                         ? composer->SetSelectionForReconversion(composition)
                         : LoadReconversionReading(composition, composition);
  if (!ready) {
    return DoNothing(command);
  }

  state_before_reconversion_ = context_->state();
  // Use the context of the selection, never the previous input field's.
  *context_->mutable_client_context() = command->input().context();
  ClearUndoContext();
  SetSessionState(ImeContext::COMPOSITION, context_.get());
  if (defer) {
    command->mutable_output()->set_consumed(true);
    OutputComposition(command);
    ResumeCommandSequenceAfterReconversion(command);
    return true;
  }
  return StartReconversion(command);
}

bool Session::LoadReconversionReading(absl::string_view text,
                                      std::string original) {
  std::string reading;
  auto* composer = context_->mutable_composer();
  if (!context_->mutable_converter()->GetReadingText(text, &reading) ||
      reading.empty() || Util::CharsLen(reading) > composer->max_length()) {
    return false;
  }
  composer->Reset();
  if (IsRomajiReadingForReverseConversion(*context_, reading)) {
    for (const char c : reading) {
      composer->InsertCharacter(std::string(1, c));
    }
  } else {
    composer->InsertCharacterPreedit(reading);
  }
  composer->set_source_text(original);
  return true;
}

// Materialize the reading of the current text, not a stale copy taken
// before the user edited the selection. Esc still restores the original.
bool Session::PrepareSelectionReading() {
  const auto& composer = context_->composer();
  if (!composer.editing_selection()) return true;
  return LoadReconversionReading(composer.GetStringForPreedit(),
                                 std::string(composer.source_text()));
}

bool Session::StartReconversion(commands::Command* command,
                                const bool show_list) {
  // Resolve Space synchronously so a failed lookup cannot replace an
  // existing marked selection or show a transient reading.
  if (MaybeStartZenzVerifyOnSpace(
          command, context_->converter().conversion_preferences(),
          /*show_candidate_window=*/show_list, /*initial_reconversion=*/true)) {
    // FinishZenzVerifyOnSpace() gives the output: the conversion, or the
    // selection left as it is.
    SettleZenzCheck(command);
    return true;
  }
  // start conversion here, with the text before the selection as on Space.
  if (!context_->mutable_converter()->Convert(
          context_->composer(), context_->client_context(),
          context_->converter().conversion_preferences())) {
    LOG(ERROR) << "Failed to start conversion for reverse conversion";
    return LeaveTheSelectionOnFailedReconversion(command);
  }

  command->mutable_output()->set_consumed(true);

  SetSessionState(ImeContext::CONVERSION, context_.get());
  context_->mutable_converter()->SetCandidateListVisible(show_list);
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
  if (!SupportsUndo(context_->state())) {
    return DoNothing(command);
  }

  // If undo context is empty, echoes back the key event so that it can be
  // handled by the application. b/5553298
  if (context_->state() == ImeContext::PRECOMPOSITION && !HasUndoContext()) {
    // The application's own Undo changes text Session cannot see: the
    // learning moved out of text Undo no longer meets its text.
    ResolveLearning(learning_outside_undo_, LearningDisposition::kKeep);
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

std::optional<commands::DeletionRange> Session::UndoRange(
    const commands::Input& input) const {
  const auto& request = input.command();
  const auto& capability =
      input.has_capability() ? input.capability() : context_->client_capability();
  if (!HasUndoContext() || !context_->output().has_result() ||
      (request.has_undo_id() && request.undo_id() != undo_contexts_.back().id) ||
      !(capability.text_deletion() &
        commands::Capability::DELETE_PRECEDING_TEXT)) {
    return std::nullopt;
  }
  const commands::Result& result = context_->output().result();
  const int64_t length = Util::CharsLen(result.value());
  const int64_t offset = -(length + result.cursor_offset());
  if (length > INT32_MAX || offset < INT32_MIN || offset > INT32_MAX) {
    return std::nullopt;
  }
  commands::DeletionRange range;
  range.set_length(static_cast<int32_t>(length));
  range.set_offset(static_cast<int32_t>(offset));
  return range;
}

bool Session::PrepareUndo(commands::Command* command) const {
  const commands::Input& input = command->input();
  if (!input.command().has_undo_id() || !SupportsUndo(context_->state()) ||
      ClientRevisionChanged(*command)) {
    return true;
  }
  const auto range = UndoRange(input);
  if (!range || range->length() == 0) {
    return true;
  }
  // Read the same snapshot that Undo will pop. Do not consume the
  // converter's output or expose an actionable candidate list yet.
  const ImeContext& before = *undo_contexts_.back().context;
  commands::Output preview;
  before.converter().FillOutput(before.composer(), &preview);
  if (preview.has_result() || !preview.has_preedit()) {
    return true;
  }
  AnnotateConversionPreedit(before, /*live=*/false, &preview);
  commands::Output* output = command->mutable_output();
  output->set_consumed(true);
  *output->mutable_deletion_range() = *range;
  *output->mutable_preedit() = std::move(*preview.mutable_preedit());
  return true;
}

bool Session::Undo(commands::Command* command) {
  if (!SupportsUndo(context_->state())) {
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

  // Check the ID again after the client applied the preview. An untagged
  // legacy Undo may also restore a snapshot with no committed text.
  const auto range = UndoRange(command->input());
  if (!range && (command->input().command().has_undo_id() ||
                 context_->output().has_result())) {
    OutputMode(command);
    return true;
  }

  // Validate before mutating any of the learning ledgers or undo snapshots.
  // A failed Undo (e.g. DELETE_PRECEDING_TEXT not supported by the client)
  // must not leave the committed text visible with its learning deleted.
  UndoEntry& entry = undo_contexts_.back();
  const bool can_persist = CanPersistPersonalization();
  UndoZenzRejections(entry, can_persist);
  ClearPendingRerankedPreeditCommitAfterConvertCancel();

  // Only the validated text operation can resolve a learning receipt.
  if (can_persist) {
    // A client that acknowledged a tagged replacement removed its whole
    // committed range. An identical preceding word is not that range. A
    // Finish after a submitted prefix can also learn text that stays put.
    const bool removed_all_learning_text =
        range && range->length() > 0 &&
        command->input().command().has_undo_id() &&
        !entry.context->converter().HasSubmittedSegments();
    ResolveLearning(entry.learning_id, removed_all_learning_text
                                           ? LearningDisposition::kUndoAllText
                                           : LearningDisposition::kUndoText);
  }

  PopUndoContext();
  if (input_blocks_persistence_) {
    context_->mutable_client_context()->set_is_private_input(true);
  }

  if (range && range->length() > 0) {
    *command->mutable_output()->mutable_deletion_range() = *range;
  }

  Output(command);
  command->mutable_output()->set_undo_restored_reading(context_->state() ==
                                                       ImeContext::COMPOSITION);
  return true;
}

bool Session::RestoreUndoneEdit(commands::Command* command) {
  // Only the client's replay asks for this, after the keys of the edit.
  if (!command->input().has_expected_replay_settings() ||
      !(context_->state() &
        (ImeContext::COMPOSITION | ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);
  // As in Undo: a replayed cancel must not teach the next commit.
  ClearPendingRerankedPreeditCommitAfterConvertCancel();
  // PopUndoContext leaves the edit without a live conversion or a check, even
  // if the same spelling was first shown as an automatic live conversion.
  ClearLiveConversionState();
  if (command->input().command().has_restore_reading()) {
    ReturnToReading(command->input().command().restore_reading(),
                    context_.get());
  }
  Output(command);
  return true;
}

namespace {

// IDs are scoped to a list. A renderer click also identifies the category
// and spelling, including for a transliteration in a cascading window.
bool MatchesCandidateRow(const commands::CandidateWindow& window,
                         const commands::SessionCommand& action) {
  if (action.has_candidate_category() &&
      action.candidate_category() != window.category()) {
    return window.has_sub_candidate_window() &&
           MatchesCandidateRow(window.sub_candidate_window(), action);
  }
  for (const auto& row : window.candidate()) {
    if (row.has_id() && row.id() == action.id() &&
        (!action.has_text() || row.value() == action.text())) {
      return true;
    }
  }
  return false;
}

}  // namespace

bool Session::PassiveSuggestionSnapshot::Matches(const ImeContext& input) const {
  if (!context || !IsPassiveLiveSuggestionCandidateWindow(candidate_window) ||
      !context->converter().CheckState(EngineConverterInterface::SUGGESTION) ||
      context->composer().GetQueryForConversion() !=
          input.composer().GetQueryForConversion()) {
    return false;
  }
  commands::Output output;
  context->converter().FillOutput(context->composer(), &output);
  return output.has_candidate_window() &&
         HaveSamePassiveSuggestionCandidates(candidate_window,
                                             output.candidate_window());
}

ImeContext* Session::LiveSuggestionForAction() {
  // Validate the original reading before replacing the snapshot's input.
  // A stale suggestion must never become valid by copying a new reading.
  if (!HasUsableLiveSuggestion()) {
    return nullptr;
  }
  live_suggestion_.context->RefreshSuggestionInput(*context_);
  return live_suggestion_.context.get();
}

ImeContext* Session::ResolveCandidateOwner(
    const commands::SessionCommand& action) {
  if (!action.has_id() ||
      action.has_candidate_category() != action.has_text() ||
      !(context_->state() & (ImeContext::CONVERSION | ImeContext::COMPOSITION |
                             ImeContext::PRECOMPOSITION))) {
    return nullptr;
  }
  // A password field can still have an explicit conversion. Suppress a
  // leftover suggestion, not deliberate conversion of password input.
  if (!IsZenzAllowedForInput() &&
      (live_conversion_active_ || context_->converter().CheckState(
                                      EngineConverterInterface::SUGGESTION |
                                      EngineConverterInterface::PREDICTION))) {
    return nullptr;
  }
  // Even ID-only clients must not act on an omitted row.
  const auto* owner =
      live_conversion_active_ ? live_suggestion_.context.get() : context_.get();
  if (owner && owner->converter().IsOmittedSuggestion(action.id()))
    return nullptr;
  // While typing, the visible suggestions belong to a separate converter.
  // The underlying live conversion can have a different word at the same ID.
  if (live_conversion_active_) {
    return MatchesCandidateRow(live_suggestion_.candidate_window, action)
               ? LiveSuggestionForAction()
               : nullptr;
  }
  if (!context_->converter().IsActive() ||
      context_->converter().HasRetiredPrediction()) {
    return nullptr;
  }
  if (!action.has_candidate_category()) {
    // ID-only clients can also address off-page rows and aliases.
    return context_.get();
  }
  commands::Output output;
  context_->converter().FillOutput(context_->composer(), &output);
  return output.has_candidate_window() &&
                 MatchesCandidateRow(output.candidate_window(), action)
             ? context_.get()
             : nullptr;
}

// An unapplied candidate action or old callback isn't an edit. Don't
// redraw on Mac or replace the timer. Report the display without popping a
// result, publishing a command or touching the suggestion snapshot.
void Session::OutputUnappliedAction(commands::Command* command) const {
  commands::Output* output = command->mutable_output();
  output->Clear();
  output->set_consumed(false);
  OutputMode(command);
  if (live_conversion_active_ && context_->state() == ImeContext::CONVERSION) {
    FillLiveDisplay(output);
    return;
  }
  output->set_zenz_live_correction_pending(ZenzCheck() != nullptr);
  if (ZenzSpaceChecking()) {
    OutputComposition(command);
    return;
  }
  commands::Output shown;
  context_->converter().FillOutput(context_->composer(), &shown);
  if (shown.has_preedit()) {
    output->mutable_preedit()->Swap(shown.mutable_preedit());
  }
  if (shown.has_candidate_window()) {
    output->mutable_candidate_window()->Swap(shown.mutable_candidate_window());
  }
}

void Session::AcceptCandidateSelection(commands::Command* command) {
  // A successful operation on a row supersedes the running check. Seeing
  // the row, consuming a key, or failing an attempted move does not.
  if (live_conversion_active_) {
    ClearLiveConversionState();
  } else if (ZenzCheck() != nullptr) {
    CancelPendingZenzLiveCorrection();
  }
  command->mutable_output()->set_consumed(true);
}

bool Session::UpdatePinnedCandidate(commands::Command* command, bool pin) {
  if (command->input().has_expected_replay_settings()) {
    return false;
  }
  const commands::SessionCommand& action = command->input().command();
  if (context_->state() != ImeContext::CONVERSION ||
      !context_->converter().CheckState(EngineConverterInterface::CONVERSION) ||
      !action.has_id() || !action.has_text() || action.text().empty() ||
      (action.has_candidate_category() &&
       action.candidate_category() != commands::CONVERSION) ||
      !action.has_pin_reading() || !CanPersistPersonalization() ||
      live_conversion_active_) {
    LOG(WARNING) << "[titiq-pin] rejected: unsupported session state";
    return false;
  }

  // Do not infer the reading from a candidate ID. IDs are transient and
  // detached Zenz suggestions can reuse the same integer in another context.
  std::vector<std::string> keys;
  if (!context_->converter().GetConversionSegmentKeys(&keys) ||
      keys.size() != 1 || keys[0].empty() ||
      keys[0] != action.pin_reading()) {
    LOG(WARNING) << "[titiq-pin] rejected: reading or segmentation mismatch";
    return false;
  }

  commands::Output snapshot;
  context_->converter().FillOutput(context_->composer(), &snapshot);
  if (!snapshot.has_candidate_window() ||
      snapshot.candidate_window().category() != commands::CONVERSION) {
    LOG(WARNING) << "[titiq-pin] rejected: no visible conversion list";
    return false;
  }

  if (!MatchesCandidateRow(snapshot.candidate_window(), action)) {
    LOG(WARNING) << "[titiq-pin] rejected: stale candidate identity";
    return false;
  }

  // The renderer's identity match alone cannot distinguish normal, meta,
  // command, or multi-segment candidates. Reject ineligible pins BEFORE any
  // persistent write; leave a previous valid pin for this reading intact.
  if (pin && !context_->converter().CanPinCandidate(
                 action.id(), keys[0], action.text())) {
    LOG(WARNING) << "[titiq-pin] rejected: candidate is not promotable";
    return false;
  }

  engine::PinnedCandidateStore& store =
      engine::PinnedCandidateStore::Instance();
  const bool saved = pin ? store.Pin(keys[0], action.text())
                         : store.Unpin(keys[0], action.text());
  if (!saved) {
    LOG(WARNING) << "[titiq-pin] rejected: store write or conditional unpin failed";
    return false;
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

Session::CandidateCommandOutcome Session::ExecuteCandidateCommand(
    commands::Command* command) {
  using Action = commands::SessionCommand;
  using Outcome = CandidateCommandOutcome;
  const auto& action = command->input().command();
  if (action.type() == Action::DELETE_CANDIDATE_FROM_HISTORY) {
    return DeleteCandidateFromHistory(command) ? Outcome::kApplied
                                               : Outcome::kIgnored;
  }
  if (action.type() == Action::PIN_CANDIDATE ||
      action.type() == Action::UNPIN_CANDIDATE) {
    return UpdatePinnedCandidate(command,
                                 action.type() == Action::PIN_CANDIDATE)
               ? Outcome::kApplied
               : Outcome::kIgnored;
  }
  ImeContext* owner = ResolveCandidateOwner(action);
  if (!owner) return Outcome::kIgnored;

  const bool submit = action.type() == Action::SUBMIT_CANDIDATE;
  if (submit && owner->state() != ImeContext::CONVERSION) {
    return SubmitSuggestion(command, owner, action.id()) ? Outcome::kApplied
                                                         : Outcome::kIgnored;
  }
  auto before = submit ? std::make_unique<ImeContext>(*owner) : nullptr;
  if (!owner->mutable_converter()->CandidateMoveToId(
          action.id(), owner->composer(),
          action.type() == Action::SELECT_CANDIDATE || submit)) {
    return Outcome::kIgnored;
  }
  if (owner != context_.get()) {
    DCHECK_EQ(owner, live_suggestion_.context.get());
    context_ = std::move(live_suggestion_.context);
  }
  AcceptCandidateSelection(command);
  if (submit) {
    // Moving to this row already succeeded. Keep the selected conversion
    // even when the independent prefix commit is rejected (#179).
    return CommitSegmentPrefix(command, /*through_focus=*/true,
                               std::move(before))
               ? Outcome::kApplied
               : Outcome::kSelectedOnly;
  }
  SetSessionState(ImeContext::CONVERSION, context_.get());
  if (action.type() == Action::HIGHLIGHT_CANDIDATE) {
    context_->mutable_converter()->SetCandidateListVisible(true);
  }
  Output(command);
  return Outcome::kApplied;
}

void Session::ClearLiveConversionState() {
  live_conversion_active_ = false;

  live_suggestion_ = {};
  ClearLiveConversionText();
  ClearZenzLiveCorrectionState();
}

void Session::ClearLiveConversionText() {
  live_conversion_key_.clear();
  live_conversion_preedit_.clear();
  live_conversion_value_.clear();
  live_conversion_preedit_output_.Clear();
  pending_live_conversion_presentation_.reset();
}

void Session::PrepareReadingEdit(ReadingEdit edit) {
  if (edit == ReadingEdit::kInsert && live_conversion_active_) {
    NoteZenzFixPutAside();
  }
  if (held_live_conversion_display_) {
    // The converter has already advanced to a result that was never shown.
    // Only the visible prefix can survive, including when it was empty.
    ClearLiveConversionText();
    pending_live_conversion_presentation_ =
        std::move(held_live_conversion_display_->prefix);
  } else if (edit == ReadingEdit::kDelete ||
             context_->GetConfig().use_zenz_live_correction()) {
    pending_live_conversion_presentation_ =
        CaptureShownLiveConversionPresentationForEditing();
  } else {
    pending_live_conversion_presentation_ =
        CapturePendingLiveConversionPresentationForContinuedInput();
  }
  ClearZenzLiveCorrectionState();

  if (!live_conversion_active_) {
    return;
  }

  live_conversion_active_ = false;

  SetSessionState(ImeContext::COMPOSITION, context_.get());
  context_->mutable_converter()->CancelForLiveEditing();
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

// While typing, resolve a trailing "n" after a fixed reading (にほ + n)
// for suggestions only. The composer being edited keeps its "n" so that a
// following vowel still makes な. After explicit conversion even "n" by
// itself is a complete reading and the next key starts a new syllable.
std::optional<composer::Composer> ResolveLoneTrailingN(
    const composer::Composer& composer, bool after_conversion = false) {
  if (composer.GetPendingRomanInputLength() != 1 ||
      (!after_conversion && composer.IsPendingRomanInputAtCompositionStart())) {
    return std::nullopt;
  }
  const std::string raw = composer.GetRawString();
  if (raw.empty() || raw.back() != 'n') {
    return std::nullopt;
  }
  composer::Composer resolved = composer;
  if (after_conversion) {
    // Apply the table's "nn" rule without adding a key to the raw input.
    resolved.InsertCharacterKeyAndPreedit("", "n");
  } else {
    resolved.InsertCharacter("n");
  }
  // Only when the table really turns "nn" into the ん the conversion uses.
  if (resolved.GetPendingRomanInputLength() != 0 ||
      resolved.GetQueryForPrediction() != composer.GetQueryForConversion()) {
    return std::nullopt;
  }
  return resolved;
}

// What is at the end was read as it is shown: the next key starts a new
// syllable. An n is ん then; other letters are closed as they are.
void EndTrailingSyllable(composer::Composer* composer) {
  if (auto resolved = ResolveLoneTrailingN(*composer,
                                           /*after_conversion=*/true)) {
    *composer = *std::move(resolved);
  }
  composer->ClosePendingInput();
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

void Session::OutputEditedReading(commands::Command* command, ReadingEdit edit,
                                  PassiveSuggestionSnapshot* held_suggestion) {
  if (MaybeStartLiveConversion(command, edit, held_suggestion)) {
    return;
  }

  // The client now sees the reading alone, even if it was shortened below
  // the live minimum. Retyping must not resurrect a discarded spelling.
  ClearLiveConversionText();
  if (held_suggestion != nullptr) {
    if (!held_suggestion->context &&
        context_->converter().CheckState(
            EngineConverterInterface::SUGGESTION)) {
      context_->mutable_converter()->InvalidatePredictions();
    }
    // Even an empty snapshot means the last list must stay as it was.
    // Output refreshes the reading without requesting a new prediction.
    Output(command);
  } else if (Suggest(command->input())) {
    Output(command);
  } else {
    OutputComposition(command);
  }
}

bool Session::MaybeStartLiveConversion(
    commands::Command* command, ReadingEdit edit,
    PassiveSuggestionSnapshot* held_suggestion) {
  // PrepareReadingEdit already retired the old check, even if the new
  // reading is below the minimum or the cursor is in the middle.
  const LiveConversionStart start = CheckLiveConversionStart(*context_);
  if (start.status != LiveConversionStart::kReady) {
    return false;
  }
  return StartLiveConversion(command, start.key, held_suggestion,
                             edit == ReadingEdit::kDelete);
}

void Session::ReleaseUncheckedLiveDisplay(const bool check) {
  if (!held_live_conversion_display_ || ZenzCheck() != nullptr ||
      !live_conversion_active_ || context_->state() != ImeContext::CONVERSION) {
    return;
  }
  LiveText shown = ShownLiveConversionText();
  auto held = std::exchange(held_live_conversion_display_, std::nullopt);
  commands::Command scratch;
  if (check && held->allow_check && MaybeScheduleZenzLiveCorrection(&scratch)) {
    // As after typing: the display stays while Zenz checks the new text.
    held->since = Clock::GetAbslTime();
    held_live_conversion_display_ = std::move(held);
    ZenzDebugOutput("[zenz] held display checked now");
    return;
  }
  // Mozc's text of the reading stands; a commit by this operation commits
  // what was on the screen.
  RememberLiveTextUntilRedraw(std::move(shown));
}

void Session::InvalidateShownConversion() {
  ConversionRevision::Invalidate();
  if (auto* pending = ZenzCheck()) {
    pending->captured.reset();
    pending->prepared_lookup.reset();
  }
}

bool Session::CanReuseConversion() const {
#if defined(TITIQ_VERIFY_INSTANCE)
  const char* mode = std::getenv("TITIQ_VERIFY_REUSE_SHOWN");
  if (mode && absl::string_view(mode) == "0") return false;
#endif
  return HasPlainConversionInput();
}

bool Session::HasPlainConversionInput() const {
  return FieldLearningEnd() == LearningEnd::kNow &&
         !context_->reconverting_selection() &&
         context_->composer().source_text().empty() &&
         !context_->converter().HasLiveEdits() &&
         !context_->converter().HasLiveChoices();
}

bool Session::MatchesConversion(
    const CapturedConversion& capture,
    const PendingZenzLiveCorrection& pending) const {
  return !pending.initial_reconversion && pending.reading_corrections.empty() &&
         !pending.preferences.checked_plan && CanReuseConversion() &&
         pending.key == context_->composer().GetQueryForConversion() &&
         capture.context == context_->client_context().SerializeAsString() &&
         MatchesTypedReading(capture.conversion, pending.key) &&
         absl::ToUnixSeconds(Clock::GetAbslTime()) == capture.second &&
         ConversionRevision::Current(capture.revision);
}

bool Session::MatchesShownConversion(
    const CapturedConversion& shown,
    const PendingZenzLiveCorrection& pending) const {
  return shown.prefix.empty() && !pending.space && !pending.verify_fixer &&
         (shown.conversion.segments.size() >= 2 ||
          (HasHomophonePair(shown.conversion, pending.key) &&
           pending.complete_compound_context && RerankEnabled() &&
           Clock::GetAbslTime() < pending.ReviewDeadline())) &&
         pending.key == live_conversion_key_ &&
         pending.mozc_value == live_conversion_value_ &&
         pending.mozc_value == shown.conversion.value &&
         MatchesConversion(shown, pending);
}

const engine::ConversionForCheck* Session::ReusableSuggestion(
    const PendingZenzLiveCorrection& pending) const {
  if (pending.user_word_places.empty()) return nullptr;
  const auto& capture = pending.captured;
  const auto& fixer = *pending.verify_fixer;
  // kCheckSuggestion adds vetoes to kConvert, never a different path on
  // kApplied. Preferences and keep_kanji_words belong to the same request.
  if (capture && !capture->prefix.empty() &&
      capture->prefix == fixer.prefix() &&
      capture->conversion.value == fixer.sentence() &&
      !pending.retry_protection && IsZenzAllowedForInput() &&
      pending.dictionary.Current() && MatchesConversion(*capture, pending)) {
    ZenzDebugOutput("[zenz] protected_reuse hit");
    return &capture->conversion;
  }
  ZenzDebugOutput("[zenz] protected_reuse fallback");
  return nullptr;
}

// Both the initial conversion and a refresh of an unseen result must
// preserve the same segment keys, symbol style and pending roman suffix.
bool Session::ConvertLiveReading(commands::Command* command,
                                 const std::string& live_conversion_key,
                                 const std::string& live_conversion_preedit,
                                 std::optional<CapturedConversion>* capture,
                                 bool rank_immediate_live) {
  // Keep ZIP lookup enabled during live conversion, while keeping the
  // numeric literal first. Space can then navigate the SAME candidate set.
  ConversionPreferences live_preferences = LiveConversionPreferences();
  live_preferences.rank_immediate_live = rank_immediate_live;
  // Use the same client context as ordinary conversion.  The compatibility
  // ConvertWithPreferences wrapper supplies an empty Context, which discards
  // preceding_text needed by the contextual particle reranker in live mode.
  auto* converter = context_->mutable_converter();
  const auto revision = capture ? ConversionRevision::Capture() : std::nullopt;
  if (revision) {
    const auto second = absl::ToUnixSeconds(Clock::GetAbslTime());
    std::string context = context_->client_context().SerializeAsString();
    std::optional<engine::ConversionForCheck> shown;
    if (!converter->ConvertAndCaptureForCheck(context_->composer(),
                                              context_->client_context(),
                                              live_preferences, &shown)) {
      return false;
    }
    if (shown) {
      capture->emplace(CapturedConversion{*revision, second, std::move(context),
                                          std::move(*shown)});
    }
  } else if (!converter->Convert(context_->composer(),
                                 context_->client_context(),
                                 live_preferences)) {
    return false;
  }
  ShowConversionAsLiveText(command, live_conversion_key,
                           live_conversion_preedit);
  return true;
}

void Session::ShowConversionAsLiveText(
    commands::Command* command, const std::string& live_conversion_key,
    const std::string& live_conversion_preedit) {
  // Live conversion is a temporary view of the same ongoing composition.
  // SetSessionState(CONVERSION) also calls Composer::ResetInputMode(), which
  // marks the next key as a new input. That separates a pending roman suffix
  // from a following symbol without its own table rule (e.g. n + ')'), even
  // when the custom table contains a combined rule such as n) -> ん）.
  // Preserve the composer input mode and chunk continuity for further typing.
  context_->set_state(ImeContext::CONVERSION);
  live_conversion_active_ = true;

  // Immediate output replaces the conversion window with a passive list.
  // Skip building the discarded window, but keep it ready for Space.
  const bool immediate = command->input().context().immediate_live_conversion();
  auto* converter = context_->mutable_converter();
  converter->SetCandidateListVisible(!immediate);
  Output(command);
  if (immediate) converter->SetCandidateListVisible(true);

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
}

bool Session::StartLiveConversion(
    commands::Command* command, const std::string& live_conversion_key,
    PassiveSuggestionSnapshot* held_suggestion, const bool deleting) {
  // Capture the raw composition before Convert(). These strings are the stable
  // source for the next pending-suffix display.
  const std::string live_conversion_preedit =
      context_->composer().GetStringForPreedit();

  // Keep the words whose reading still matches and show the rest as kana.
  std::optional<HeldLiveConversionDisplay> held;
  const bool allow_check =
      !command->input().context().immediate_live_conversion();
  if (deleting ||
      (allow_check && context_->GetConfig().use_zenz_live_correction())) {
    commands::Command shown;
    PendingLiveConversionPresentation stable;
    const bool kept =
        OutputPendingLiveConversion(&shown, &stable) &&
        shown.output().has_preedit();
    if (!kept) {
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
      if (stable.view().IsComplete()) {
        held->prefix = std::move(stable);
      }
    }
  }

  const commands::Input live_conversion_suggestion_input = command->input();

  std::optional<CapturedConversion> captured;
  // The session chooses when the ranked path can save a second lookup.
  // A single segment is reusable only for a contextual homophone check.
  const auto& config = context_->GetConfig();
  const bool capture =
      !deleting && allow_check && command->input().has_key() &&
      config.use_zenz_live_correction() &&
      (config.use_rinna_reranking() || Util::CharsLen(live_conversion_key) >=
                                           ZenzVerifyFixer::kMinReviewChars) &&
      CanReuseConversion();
  const auto& input = command->input();
  const bool rank_immediate_live =
      !allow_check && !deleting && input.has_key() &&
      config.use_zenz_live_correction() &&
      !input.context().is_private_input() &&
      input.context().input_field_type() == commands::Context::NORMAL &&
      HasPlainConversionInput();
  if (!ConvertLiveReading(command, live_conversion_key, live_conversion_preedit,
                          capture ? &captured : nullptr, rank_immediate_live)) {
    if (ShouldKeepPendingLiveConversionForTransientSokuon(live_conversion_key) &&
        OutputPendingLiveConversion(command)) {
      ClearZenzLiveCorrectionState();
      return true;
    }

    ClearLiveConversionText();
    OutputComposition(command);
    return true;
  }

  pending_live_conversion_presentation_.reset();

  ClearZenzLiveCorrectionState();

  // Passive suggestion belongs to the current composer query.
  const bool should_suppress_shifted_ascii_suggestion =
      ShouldSuppressShiftedAsciiAutoSuggestion(context_->GetConfig(),
                                               context_->composer());

  if (should_suppress_shifted_ascii_suggestion) {
    live_suggestion_ = {};
    command->mutable_output()->clear_candidate_window();
  } else if (held_suggestion != nullptr) {
    // Only the list visible before this keystroke can be held. An empty
    // snapshot must also replace any cached list from an earlier reading.
    live_suggestion_ = std::move(*held_suggestion);
    AttachPassiveSuggestionSnapshot(live_conversion_suggestion_input,
                                    &live_suggestion_, command->mutable_output());
  } else {
    AttachLiveConversionSuggestionCandidateWindow(
        live_conversion_suggestion_input, command->mutable_output());
  }

  // Deletion holds the display until the next edit. Typing holds it only
  // while a check runs, and starts the check even without a display to hold.
  const bool scheduled =
      !deleting && allow_check && MaybeScheduleZenzLiveCorrection(command);
  if (scheduled && captured) {
    auto& pending = *ZenzCheck();
    if (MatchesShownConversion(*captured, pending)) {
      pending.captured = std::move(captured);
    }
  }
  if ((deleting || scheduled) && held.has_value()) {
    held->allow_check = allow_check;
    held->since = Clock::GetAbslTime();
    held_live_conversion_display_ = std::move(held);
    FillLiveDisplay(command->mutable_output());
    ZenzDebugOutput(deleting ? "[zenz] live text held for deletion"
                             : "[zenz] live text held");
  }
  return true;
}

live_conversion::ConversionView Session::LiveConversionBaseline() const {
  return {live_conversion_key_, live_conversion_preedit_, live_conversion_value_,
          live_conversion_preedit_output_};
}

bool Session::OutputPendingLiveConversion(
    commands::Command* command,
    PendingLiveConversionPresentation* stable_presentation) const {
  using Action = live_conversion::PendingPrefix::Action;
  const std::string key = context_->composer().GetQueryForConversion();
  const std::string raw_preedit = context_->composer().GetStringForPreedit();
  auto prefix = live_conversion::ResolvePendingPrefix(
      key, raw_preedit, LiveConversionBaseline(),
      pending_live_conversion_presentation_, stable_presentation);
  if (prefix.action == Action::kReconvert) {
    // Let the caller convert immediately without flashing raw hiragana.
    return false;
  }

  OutputComposition(command);
  commands::Output* output = command->mutable_output();
  output->clear_candidate_window();
  output->set_live_conversion(true);
  output->set_live_conversion_pending(true);

  if (prefix.action == Action::kExtend) {
    const auto suffix_key = absl::string_view(key).substr(prefix.key_bytes);
    const auto suffix = absl::string_view(raw_preedit).substr(prefix.raw_bytes);
    commands::Preedit* preedit = output->mutable_preedit();
    *preedit = std::move(prefix.preedit);
    if (!suffix.empty()) {
      const size_t cursor = preedit->cursor() + Util::CharsLen(suffix);
      AddPreeditSegmentWithPendingRomanTail(
          suffix_key.empty() ? suffix : suffix_key, suffix,
          context_->composer().GetPendingRomanDisplayLength(), preedit);
      preedit->set_cursor(cursor);
    }
  }
  if (output->has_preedit()) {
    RestorePreeditSegmentKeysForSymbolStyle(raw_preedit,
                                           output->mutable_preedit());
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
  return live_conversion::MergeStableSpans(LiveConversionBaseline(),
                                           visible_value, previous_spans);
}

std::optional<Session::PendingLiveConversionPresentation>
Session::CapturePendingLiveConversionPresentationForContinuedInput() const {
  const std::string key = context_->composer().GetQueryForConversion();
  const std::string raw_preedit = context_->composer().GetStringForPreedit();

  // Prediction trims a trailing romaji fragment. Don't promote it to a new
  // stable display: e.g. "s" will be rewritten in place by "u" to "す".
  const auto& pending = pending_live_conversion_presentation_;
  if (pending && context_->composer().GetQueryForPrediction() != key &&
      pending->view().MatchesReading(key, raw_preedit)) {
    return pending;
  }

  if (const ZenzLiveShown* const fix = VisibleZenzFix()) {
    commands::Preedit preedit = BuildZenzLivePreedit();
    const live_conversion::ConversionView shown{key, raw_preedit, fix->value,
                                                preedit};
    if (shown.IsComplete()) {
      return PendingLiveConversionPresentation{
          key, raw_preedit, fix->value, std::move(preedit),
          MergeStablePresentationSpans(fix->value, fix->stable_spans)};
    }
  }
  return pending;
}

std::optional<Session::PendingLiveConversionPresentation>
Session::CaptureShownLiveConversionPresentationForEditing() const {
  // When the ordinary live result is on screen its boundaries take priority
  // over a presentation retained for an earlier pending romaji fragment.
  if (!live_conversion_active_ || VisibleZenzFix() != nullptr ||
      live_conversion_key_.empty() || live_conversion_value_.empty() ||
      live_conversion_preedit_output_.segment_size() == 0) {
    return CapturePendingLiveConversionPresentationForContinuedInput();
  }
  return live_conversion::CaptureConversion(LiveConversionBaseline());
}

bool Session::OutputShownLiveConversion(commands::Command* command) const {
  commands::Output* output = command->mutable_output();
  output->set_consumed(true);

  if (live_conversion_active_ && context_->state() == ImeContext::CONVERSION) {
    // A Zenz fix has its own underlined reading and does not publish the
    // converter's hidden candidate list.
    const bool fixed =
        !held_live_conversion_display_ && VisibleZenzFix() != nullptr;
    if (!fixed) FillCurrentEdit(command);
    FillLiveDisplay(output);
    if (fixed) output->set_zenz_live_correction_debug("zenz_live_fixed");
  } else if (ZenzSpaceChecking()) {
    OutputComposition(command);
    output->clear_candidate_window();
    output->set_zenz_live_correction_pending(true);
  } else {
    FillCurrentEdit(command);
  }
  return true;
}

void Session::FillCurrentEdit(commands::Command* command) const {
  OutputMode(command);
  if (context_->state() == ImeContext::DIRECT) return;

  commands::Output presentation;
  context_->converter().FillOutput(context_->composer(), &presentation);
  // Converter output can carry a pending one-shot commit/config update.
  // A redraw neither takes ownership nor publishes it.
  presentation.clear_result();
  presentation.clear_config();
  MaybeUpdateCandidateActionFooter(&presentation);
  AnnotateConversionPreedit(*context_, live_conversion_active_, &presentation);
  presentation.set_pre_live_conversion_reading(
      presentation.has_preedit() &&
      ShouldExposePreLiveConversionReading(*context_));
  command->mutable_output()->MergeFrom(presentation);
}

const Session::ZenzLiveShown* Session::VisibleZenzFix() const {
  const ZenzLiveShown* const fix = std::get_if<ZenzLiveShown>(&zenz_live_);
  if (fix == nullptr || fix->key.empty() || fix->value.empty() ||
      fix->mozc.value.empty()) {
    return nullptr;
  }
  if (!live_conversion_active_ ||
      context_->state() != ImeContext::CONVERSION) {
    return nullptr;
  }
  // The live text must still be the one the fix was taken for.
  if (live_conversion_key_ != fix->key ||
      live_conversion_value_ != fix->mozc.value) {
    return nullptr;
  }
  return fix;
}

Session::ZenzLiveShown* Session::VisibleZenzFix() {
  return const_cast<ZenzLiveShown*>(std::as_const(*this).VisibleZenzFix());
}

void Session::CancelPendingZenzLiveCorrection() {
  ++zenz_live_generation_;
  // Only a check ends: a fix taken stays.
  if (ZenzCheck() != nullptr) {
    zenz_live_ = std::monostate();
  }

  if (zenz_live_corrector_ != nullptr) {
    zenz_live_corrector_->CancelPending();
  }
}

void Session::ClearZenzLiveCorrectionState() {
  if (const PendingZenzLiveCorrection* const check = ZenzCheck()) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] dropped generation=", check->generation, " verifies=",
        check->verify_fixer ? check->verify_fixer->verifies() : 0));
  }
  CancelPendingZenzLiveCorrection();

  zenz_live_ = std::monostate();
  // Nothing is held for a check that is gone.
  held_live_conversion_display_.reset();
}

Session::ZenzRefusal Session::RefuseZenz(absl::string_view key) {
  const config::Config& config = context_->GetConfig();
  // In secret mode Zenz checks as in every other scene; only the turned-down
  // changes are neither read nor written.  Password fields are not checked.
  if (!config.use_zenz_live_correction() || !IsZenzAllowedForInput()) {
    return {.refused = true};
  }
  // Letters are being typed: only a live text there is still checked.
  const auto mode = context_->composer().GetInputMode();
  if (!live_conversion_active_ && (mode == transliteration::HALF_ASCII ||
                                   mode == transliteration::FULL_ASCII)) {
    return {.refused = true};
  }
  if (IsZenzVerifyUnsupported()) {
    return {.refused = true, .reason = "zenz_verify_unsupported"};
  }
  if (const ZenzTextPrivacyDecision privacy =
          EvaluateZenzLiveKeyPrivacy(key, kMaxZenzVerifyKeyChars);
      !privacy.allow) {
    return {.refused = true,
            .reason = absl::StrCat("skipped_key_privacy_", privacy.reason)};
  }
  if (Util::CharsLen(key) < GetZenzLiveCorrectionMinKeyLength(config)) {
    return {.refused = true};
  }
  return {};
}

bool Session::MaybeScheduleZenzLiveCorrection(commands::Command* command) {
  if (!context_->use_live_conversion() || !live_conversion_active_ ||
      context_->state() != ImeContext::CONVERSION ||
      live_conversion_key_.empty() || live_conversion_value_.empty()) {
    return false;
  }

  if (const ZenzRefusal refusal = RefuseZenz(live_conversion_key_);
      refusal.refused) {
    if (!refusal.reason.empty()) {
      ZenzDebugOutput(
          absl::StrCat("[zenz] skip ", refusal.reason, " ",
                       ZenzRedactedTextStats("key", live_conversion_key_)));
      SetZenzNotSentReason(refusal.reason, command);
    }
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

  PendingZenzLiveCorrection pending;
  pending.key = live_conversion_key_;
  pending.mozc_value = live_conversion_value_;
  pending.symbol_style_source = live_conversion_preedit_.empty()
                                    ? live_conversion_key_
                                    : live_conversion_preedit_;
  pending.reading_corrections = std::move(*reading_corrections);
  pending.preferences = LiveConversionPreferences();
  BeginZenzCheck(std::move(pending), corrected_key,
                 /*space_conversion=*/nullptr);

  uint32_t delay_msec = kZenzLiveCorrectionDelayMsec;
#if defined(TITIQ_VERIFY_INSTANCE)
  // Checker builds only: another wait, to measure it.
  if (const char* const value = std::getenv("TITIQ_VERIFY_ZENZ_DELAY_MSEC");
      value != nullptr && value[0] >= '0' && value[0] <= '9') {
    delay_msec = static_cast<uint32_t>(std::strtoul(value, nullptr, 10));
  }
#endif  // TITIQ_VERIFY_INSTANCE
  ZenzDebugOutput(absl::StrCat("[zenz] scheduled delay_msec=", delay_msec,
                               " generation=", ZenzCheck()->generation));
  ZenzCheck()->AttachCallback(command, delay_msec);
  command->mutable_output()->set_zenz_live_correction_pending(true);
  return true;
}

namespace {
std::string CheckedPrompt(const config::Config& config,
                          absl::string_view corrected_key,
                          const std::string& left_context) {
  ZenzPromptOptions prompt_options;
  prompt_options.left_context = left_context;
  // Only the field of interest is editable. Older topic, style and settings
  // values stay in Config but never affect a check or its invalidation.
  prompt_options.profile = config.zenz_live_correction_profile();
  return ZenzPromptBuilder().Build(corrected_key, prompt_options);
}
}  // namespace

std::string Session::ZenzPrompt(absl::string_view corrected_key,
                                ZenzAssembledContext* before,
                                bool* empty_left_context) const {
  // Only ordinary input can fall back to Mozc's last commit. A selection
  // still owns its original range after Esc or a change of character kind;
  // its reading does not make that last commit the text before the range.
  const config::Config& config = context_->GetConfig();
  const std::string committed_before =
      context_->reconverting_selection()
          ? std::string()
          : context_->converter().GetHistoryValue();
  const auto& client = context_->client_context();
  const auto left = GetZenzPrecedingText(client, committed_before);
  if (empty_left_context)
    *empty_left_context = left.empty() && client.preceding_text().empty();
  *before = zenz_context_assembler_.Assemble(
      left, GetZenzLiveCorrectionLeftContextLength(config));
  return CheckedPrompt(config, corrected_key, before->prompt_context);
}

void Session::BeginZenzCheck(PendingZenzLiveCorrection pending,
                             absl::string_view corrected_key,
                             engine::ConversionForCheck* space_conversion) {
  ZenzAssembledContext assembled_context;
  bool empty_left_context = false;
  pending.prompt =
      ZenzPrompt(corrected_key, &assembled_context, &empty_left_context);
  pending.generation = ++zenz_live_generation_;
  pending.context_class = assembled_context.context_class;
  const bool has_context = !assembled_context.prompt_context.empty();
  pending.has_prompt_context = has_context;
  pending.complete_compound_context =
      has_context && assembled_context.prompt_context ==
                         context_->client_context().preceding_text();
  if (empty_left_context && !has_context && pending.context_class == "empty") {
    using Standalone = PendingZenzLiveCorrection::Standalone;
    // BreakPrivateHistoryLink supplies an empty general field and clears
    // the scorer field. Only the client can report both as explicitly empty.
    const auto& client = context_->client_context();
    pending.standalone =
        client.has_preceding_text() && client.has_zenz_preceding_text()
            ? Standalone::kReported
            : Standalone::kInferred;
  }
  pending.keep_kanji_words =
      !has_context &&
      Util::CharsLen(pending.key) <= kZenzConfidenceShortKeyChars;
  if (space_conversion != nullptr) {
    pending.space = true;
    pending.BeginVerification(std::move(*space_conversion));
  } else {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] scheduled ", ZenzRedactedTextStats("key", pending.key), " ",
        ZenzRedactedTextStats("mozc_value", pending.mozc_value),
        " context_class=", pending.context_class,
        " context_allowed=", ZenzBool(assembled_context.allowed_for_prompt),
        " context_reason=", assembled_context.reason));
  }
  pending.scheduled_at = Clock::GetAbslTime();
  pending.issued_at = pending.scheduled_at;
  // A new text is being checked: what was turned down was another text.
  zenz_rejection_reverted_.reset();
  // An edit ended any fix shown before this check (PrepareReadingEdit()).
  DCHECK(std::holds_alternative<std::monostate>(zenz_live_));
  zenz_live_ = std::move(pending);
}

void Session::PendingZenzLiveCorrection::BeginVerification(
    engine::ConversionForCheck&& conversion) {
  if (HasReportedEmptyContext() && keep_kanji_words && !initial_reconversion &&
      reading_corrections.empty() && conversion.user_ranges.empty() &&
      conversion.proper_nouns.empty() && MatchesTypedReading(conversion, key)) {
    standalone = Standalone::kReportedPlainSource;
  }
  auto protection = ProtectionForCheck(conversion);
  user_word_places = std::move(protection.words);
  sentence_segments.emplace_back(conversion.value, ZenzSegmentsOf(conversion));
  const bool enable_review =
      !initial_reconversion && reading_corrections.empty() &&
      conversion.user_ranges.empty() &&
      (conversion.proper_nouns.empty() || !conversion.checked_heads.empty()) &&
      Util::CharsLen(key) >= ZenzVerifyFixer::kMinReviewChars;
  ZenzProtectedRanges collocations;
  const auto& heads = conversion.checked_heads;
  if (!initial_reconversion && reading_corrections.empty() &&
      conversion.user_ranges.empty() && conversion.value == mozc_value &&
      heads.size() >= 2 && heads.size() == conversion.segments.size() &&
      MatchesTypedReading(conversion, key)) {
    absl::string_view rest = mozc_value;
    size_t offset = 0;
    for (size_t i = 0; i < heads.size(); ++i) {
      const auto& head = heads[i];
      const auto& part = conversion.segments[i];
      // A checked head can carry a retry or a user word even when the
      // segment still reports the typed reading. Validate the whole path.
      if (head.ReadsAsAnother() || !head.user_dictionary_spans.empty() ||
          head.key != part.key || head.value != part.value ||
          !absl::ConsumePrefix(&rest, head.value)) {
        collocations.clear();
        break;
      }
      const size_t end = offset + Util::CharsLen(head.value);
      const auto matches = [&](size_t left) {
        return head.collocation_id == converter::Candidate::CollocationId(
                                          heads[left], heads[left + 1]);
      };
      if (head.collocation_id &&
          ((i && matches(i - 1)) || (i + 1 < heads.size() && matches(i)) ||
           (i && i + 1 < heads.size() &&
            head.collocation_id == converter::Candidate::CollocationId(
                                       heads[i - 1], head, heads[i + 1]))))
        collocations.emplace_back(offset, end);
      offset = end;
    }
    if (!rest.empty()) collocations.clear();
  }
  contextual_word = has_prompt_context && !initial_reconversion &&
                    reading_corrections.empty() &&
                    conversion.value == mozc_value &&
                    PlainSingleWordWithReading(conversion, key);
  verify_fixer.emplace(
      mozc_value, ZenzConfidenceMarginFor(key, has_prompt_context),
      std::move(protection.ranges), enable_review, std::move(collocations));
  if (contextual_word && complete_compound_context &&
      Util::CharsLen(key) <= kZenzConfidenceShortKeyChars &&
      IsZenzKanjiPair(mozc_value) &&
      IsZenzKanjiPair(conversion.preceding_compound))
    verify_fixer->OfferCompound(std::move(conversion.preceding_compound));
  if (contextual_word && complete_compound_context &&
      !verify_fixer->checking_compound() && HasHomophonePair(conversion, key))
    homophones = std::move(conversion.homophones);
  SaveChoices(std::move(conversion));
}

void Session::PendingZenzLiveCorrection::SaveChoices(
    engine::ConversionForCheck&& conversion) {
  // A later path may confirm a kana correction, never introduce a
  // single-word comparison into an unrelated multi-segment check.
  const auto eligible_single = [&] {
    if (!HasEmptyLeftContext() || conversion.checked_heads.front().key != key)
      return false;
    if (!checked.empty()) return checked.front().size() == 1;
    const auto& groups = conversion.review_groups;
    if (groups.size() != 1 || groups[0].size() != 2 || groups[0][1].empty())
      return false;
    return HasReportedEmptyContext() ||
           Util::GetFirstScriptType(groups[0][1]) == Util::KANJI;
  };
  if (conversion.checked_heads.size() == 1 && !eligible_single()) {
    conversion.checked_heads.clear();
    conversion.review_groups.clear();
  }
  if (checked.empty() && !conversion.proper_nouns.empty() &&
      Util::CharsLen(key) < ZenzVerifyFixer::kMinReviewChars) {
    named_groups.swap(conversion.review_groups);
  }
  verify_fixer->SupplyFocus(std::move(conversion.focus_groups), checked.size(),
                            std::move(conversion.review_groups));
  checked.push_back(std::move(conversion.checked_heads));
}

namespace {

// Both ZenzSegment and ConversionForCheck::Segment carry the content word.
// Locate it on each side: a segment may include a prefix and a particle.
// Reading offsets are bytes, user_ranges count characters in the result.
struct CheckedWord {
  absl::string_view key;
  absl::string_view value;
  size_t key_start;
  size_t value_start;
};

CheckedWord WordInSegment(const auto& segment, size_t key_offset,
                          size_t value_offset) {
  const size_t k = segment.key.find(segment.content_key);
  const size_t v = segment.value.find(segment.content_value);
  if (segment.content_key.empty() || segment.content_value.empty() ||
      k == std::string::npos || v == std::string::npos) {
    return {segment.key, segment.value, key_offset, value_offset};
  }
  return {segment.content_key, segment.content_value, key_offset + k,
          value_offset +
              Util::CharsLen(absl::string_view(segment.value).substr(0, v))};
}

// Word boundaries can move during conversion. Look at the original content
// words overlapping this reading, so the の in Kojimaの alone never counts.
bool ReplacesJapanese(const CheckedWord& word,
                      const std::vector<engine::ZenzSegment>& original) {
  size_t offset = 0;
  for (const auto& segment : original) {
    if (offset >= word.key_start + word.key.size()) {
      break;
    }
    const CheckedWord prior = WordInSegment(segment, offset, 0);
    offset += segment.key.size();
    if (prior.key_start < word.key_start + word.key.size() &&
        word.key_start < prior.key_start + prior.key.size() &&
        ContainsJapaneseScriptSignal(prior.value)) {
      return true;
    }
  }
  return false;
}

}  // namespace

// Compare with the original conversion even after an intermediate fix.
// Use the reading so せいか typed as seika, seica or kana works alike.
bool Session::PendingZenzLiveCorrection::WouldRomanizeJapanese(
    const engine::ConversionForCheck& fix) const {
  if (sentence_segments.empty()) {
    return false;
  }
  size_t key_offset = 0;
  size_t value_offset = 0;
  for (const auto& segment : fix.segments) {
    const CheckedWord word = WordInSegment(segment, key_offset, value_offset);
    key_offset += segment.key.size();
    value_offset += Util::CharsLen(segment.value);
    const std::string ascii = japanese::FullWidthAsciiToHalfWidthAscii(word.value);
    if (ascii.empty() || !Util::IsUpperAscii(ascii) ||
        japanese::RomanjiToHiragana(absl::AsciiStrToLower(ascii)) != word.key) {
      continue;
    }
    // Don't override a choice, including a learned or pinned spelling.
    const bool chosen = std::any_of(
        fix.user_ranges.begin(), fix.user_ranges.end(), [&](const auto& range) {
          return range.first <= word.value_start &&
                 range.second >= word.value_start + ascii.size();
        });
    if (!chosen && ReplacesJapanese(word, sentence_segments.front().second)) {
      return true;
    }
  }
  return false;
}

Session::PendingZenzLiveCorrection
Session::PendingZenzLiveCorrection::ConversionRequestOnly() const {
  PendingZenzLiveCorrection kept;
  kept.generation = generation;
  // The text on screen, which the callback and the conversion are for.
  kept.key = key;
  kept.mozc_value = mozc_value;
  kept.scheduled_at = scheduled_at;
  kept.issued_at = issued_at;
  kept.preferences = preferences;
  kept.keep_kanji_words = keep_kanji_words;
  kept.space = space;
  kept.space_show_candidate_window = space_show_candidate_window;
  kept.initial_reconversion = initial_reconversion;
  // A change of protection keeps the conversion request, not its retry round.
  return kept;
}

uint32_t Session::PendingZenzLiveCorrection::WaitMsec() const {
  return space ? kZenzVerifyOnSpaceWaitMsec : kZenzLiveHoldMaxMsec;
}

absl::Time Session::PendingZenzLiveCorrection::Deadline() const {
  return issued_at + absl::Milliseconds(WaitMsec());
}

absl::Time Session::PendingZenzLiveCorrection::ReviewDeadline() const {
  return std::min(Deadline(), scheduled_at + absl::Milliseconds(100));
}

std::optional<absl::Time> Session::HeldZenzCheckDeadline() const {
  // A deletion holds the view but doesn't spend a check's budget until a
  // later operation starts verification.
  const PendingZenzLiveCorrection* const check = ZenzCheck();
  if (check == nullptr || check->space || !held_live_conversion_display_) {
    return std::nullopt;
  }
  return held_live_conversion_display_->since +
         absl::Milliseconds(check->WaitMsec());
}

bool Session::PendingZenzLiveCorrection::Comparing() const {
  return verify_fixer &&
         (verify_fixer->reranking() ||
          (!space && verify_fixer->focusing() &&
           verify_fixer->stop() == ZenzVerifyFixer::Stop::kDirectComparison));
}

absl::Time Session::CurrentZenzCheckDeadline() const {
  const auto& check = *ZenzCheck();
  const absl::Time request =
      check.verify_fixer &&
              (check.verify_fixer->reviewing() || check.Comparing() ||
               check.verify_fixer->boundary_shift())
          ? check.ReviewDeadline()
          : check.Deadline();
  return std::min(request, HeldZenzCheckDeadline().value_or(request));
}

absl::string_view Session::ExpiredZenzCheckReason(absl::Time now) const {
  if (const auto held = HeldZenzCheckDeadline(); held && now >= *held) {
    return "zenz_hold_timeout";
  }
  if (now >= ZenzCheck()->Deadline()) {
    return ZenzCheck()->space ? "zenz_verify_space_timeout"
                              : "zenz_async_timeout";
  }
  return {};
}

namespace {
absl::Time ToZenzWorkerDeadline(absl::Time session_deadline) {
  // Session time can be simulated. The worker waits on real time.
  return absl::Now() + std::max(session_deadline - Clock::GetAbslTime(),
                                absl::ZeroDuration());
}
}  // namespace

void Session::PendingZenzLiveCorrection::AttachCallback(
    commands::Command* command, uint32_t delay_msec) const {
  commands::Output::Callback* callback =
      command->mutable_output()->mutable_callback();
  commands::SessionCommand* session_command =
      callback->mutable_session_command();
  session_command->set_type(
      commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION);
  session_command->set_live_conversion_generation(generation);
  session_command->set_live_conversion_key(key);
  callback->set_delay_millisec(delay_msec);
  callback->set_automatic_live_correction(!space);
}

bool Session::IsCurrentZenzLiveCorrectionCallback(
    const commands::Command& command) const {
  const PendingZenzLiveCorrection* const check = ZenzCheck();
  const commands::SessionCommand& callback = command.input().command();
  const auto stale = [&](absl::string_view reason) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] stale reason=", reason,
        " callback_gen=", callback.has_live_conversion_generation()
                              ? absl::StrCat(callback.live_conversion_generation())
                              : "(none)",
        " pending_gen=", check ? check->generation : 0,
        " ", ZenzRedactedTextStats("callback_key", callback.live_conversion_key()),
        " ", ZenzRedactedTextStats("pending_key", check ? check->key : ""),
        " ", ZenzRedactedTextStats("pending_value",
                                    check ? check->mozc_value : ""),
        " ", ZenzRedactedTextStats("live_key", live_conversion_key_),
        " ", ZenzRedactedTextStats("live_value", live_conversion_value_),
        " context_class=",
        check ? absl::string_view(check->context_class) : "",
        " state=", static_cast<int>(context_->state())));
    return false;
  };

  // A callback identifies one request, even if the same reading was retyped.
  if (check == nullptr) return stale("no_pending_zenz");
  const PendingZenzLiveCorrection& pending = *check;
  if (!command.input().has_command()) return stale("no_input_command");
  if (!callback.has_live_conversion_generation() ||
      callback.live_conversion_generation() != pending.generation) {
    return stale("generation_mismatch");
  }
  if (!callback.has_live_conversion_key() ||
      callback.live_conversion_key() != pending.key) {
    return stale("callback_key_mismatch");
  }

  // A check on Space belongs to the composition. A live check also depends
  // on the exact conversion shown when the check started.
  if (pending.space) {
    return context_->state() == ImeContext::COMPOSITION &&
           context_->composer().GetQueryForConversion() == pending.key;
  }
  if (context_->state() != ImeContext::CONVERSION) {
    return stale("state_not_conversion");
  }
  if (!live_conversion_active_) return stale("live_conversion_not_active");
  if (live_conversion_key_ != pending.key) return stale("live_key_mismatch");
  if (live_conversion_value_ != pending.mozc_value) {
    return stale("live_value_mismatch");
  }
  return true;
}

void Session::FillLiveDisplay(commands::Output* output) const {
  DCHECK(live_conversion_active_ &&
         context_->state() == ImeContext::CONVERSION);
  // These are independently adopted facts. A deletion can hold the
  // display without any request, and a check can run without a held view.
  const bool held = held_live_conversion_display_.has_value();
  output->set_live_conversion(true);
  output->set_live_conversion_pending(held);
  output->set_zenz_live_correction_pending(ZenzCheck() != nullptr);
  if (held) {
    *output->mutable_preedit() = held_live_conversion_display_->preedit;
  } else if (VisibleZenzFix() != nullptr) {
    *output->mutable_preedit() = BuildZenzLivePreedit();
  } else if (live_conversion_preedit_output_.segment_size() > 0) {
    *output->mutable_preedit() = live_conversion_preedit_output_;
  } else if (output->has_preedit()) {
    RestorePreeditSegmentKeysForSymbolStyle(live_conversion_preedit_.empty()
                                                ? live_conversion_key_
                                                : live_conversion_preedit_,
                                            output->mutable_preedit());
  }
  CopyCachedLiveSuggestion(output);
}

bool Session::FinishZenzCheckWithoutFix(commands::Command* command,
                                        absl::string_view reason) {
  if (ZenzSpaceChecking()) {
    return FinishZenzVerifyOnSpace(command, "", reason);
  }
  CancelPendingZenzLiveCorrection();
  // Adopt the Mozc view, not the display that existed while waiting.
  held_live_conversion_display_.reset();
  OutputShownLiveConversion(command);
  if (!reason.empty()) {
    command->mutable_output()->set_zenz_live_correction_debug(
        std::string(reason));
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

void Session::UpdateZenzRejections(const commands::Command& command,
                                   UndoEntry* undo_entry) {
  const std::vector<engine::ZenzSegment> selected =
      std::move(zenz_commit_segments_);
  zenz_commit_segments_.clear();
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
  // Read in private input, but written only from input that may be recorded.
  if (CanPersistPersonalization()) {
    std::vector<engine::ZenzChange> rejected;
    std::vector<engine::ZenzChange> lifted;
    if (zenz_rejection_reverted_.has_value()) {
      // The changes the user put back to Mozc's text.
      rejected =
          committed_changes(*zenz_rejection_reverted_, /*mozc_side=*/true);
    }
    for (const ZenzRejectionCandidate& withheld : zenz_rejection_withheld_) {
      // The user chose the text Zenz's fix would have shown.
      for (engine::ZenzChange& change :
           committed_changes(withheld, /*mozc_side=*/false)) {
        lifted.push_back(std::move(change));
      }
    }
    if (!rejected.empty() || !lifted.empty()) {
      auto receipt = engine::ZenzRejectionStore::Instance().Record(
          rejected, lifted, undo_entry != nullptr);
      if (undo_entry != nullptr) {
        undo_entry->zenz_rejection_decisions = std::move(receipt);
      }
    }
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
  if (!input.has_key() && !input.context().has_input_field_type()) {
    // Metadata-only commands and callbacks are not a field change.
    return;
  }
  zenz_password_input_ =
      input.context().input_field_type() == commands::Context::PASSWORD;
  if (!zenz_password_input_) {
    return;
  }
  if (live_conversion_active_ &&
      context_->state() == ImeContext::CONVERSION &&
      (ZenzCheck() != nullptr || VisibleZenzFix() != nullptr)) {
    // Zenz gives nothing in the password field: a check begun before it is
    // dropped, and a fix gives way to Mozc's text.  But the operation that
    // brought the field was pressed on what was shown then (the fix, or the
    // display held while the check ran): a commit by it commits that.
    LiveText shown = ShownLiveConversionText();
    ClearZenzLiveCorrectionState();
    RememberLiveTextUntilRedraw(std::move(shown));
    return;
  }
  if (ZenzCheck() != nullptr) {
    // Space's check (live conversion off): the kana stay shown.
    CancelPendingZenzLiveCorrection();
  }
}

Session::LiveText Session::ShownLiveConversionText() const {
  if (!live_conversion_active_ || context_->state() != ImeContext::CONVERSION) {
    return {};
  }
  // A held display ends in the typed input after the stable prefix.
  // A conversion, in contrast, may already have consumed that input
  // (e.g. the final n in Amazon, read あまぞん).
  LiveText shown;
  shown.reading = context_->composer().GetQueryForConversion();
  if (held_live_conversion_display_) {
    for (const auto& segment : held_live_conversion_display_->preedit.segment()) {
      shown.value += segment.value();
    }
    shown.held = true;
  } else {
    const ZenzLiveShown* const fix = VisibleZenzFix();
    shown.value = fix != nullptr ? fix->value : live_conversion_value_;
  }
  return shown;
}

void Session::RememberLiveTextUntilRedraw(LiveText shown) {
  // Multiple changes can happen without any output. Only the first display
  // was actually seen by the user.
  if (live_text_until_redraw_ || shown.value.empty()) {
    return;
  }
  const std::string current = context_->state() == ImeContext::CONVERSION
                                  ? ShownLiveConversionText().value
                                  : context_->composer().GetStringForPreedit();
  if (shown.value != current) {
    live_text_until_redraw_ = std::move(shown);
  }
}

bool Session::HasLiveTextUntilRedraw() const {
  return live_text_until_redraw_ &&
         (context_->state() &
          (ImeContext::COMPOSITION | ImeContext::CONVERSION)) &&
         live_text_until_redraw_->reading ==
             context_->composer().GetQueryForConversion();
}

std::optional<Session::LiveText> Session::TakeLiveTextUntilRedraw() {
  return HasLiveTextUntilRedraw()
             ? std::exchange(live_text_until_redraw_, std::nullopt)
             : std::nullopt;
}

void Session::UpdateLiveTextAfterOutput(const commands::Output& output) {
  if (output.has_preedit() || output.has_result() || !HasLiveTextUntilRedraw()) {
    live_text_until_redraw_.reset();
  }
}

bool Session::IsZenzFixUnseen() const {
  // A fix taken ends its check: a check running has shown none.
  return ZenzCheck() != nullptr;
}

bool Session::IsZenzAllowedForInput() const {
  return !zenz_password_input_ &&
         context_->composer().GetInputFieldType() !=
             commands::Context::PASSWORD;
}

bool Session::CanReadZenzMemory() const {
  return IsZenzAllowedForInput() && !IsIncognito(*context_);
}

LearningEnd Session::FieldLearningEnd() const {
  const auto& edit = context_->client_context();
  const bool protected_edit =
      (context_->state() &
       (ImeContext::COMPOSITION | ImeContext::CONVERSION)) &&
      (edit.is_private_input() ||
       edit.input_field_type() == commands::Context::PASSWORD);
  return CanPersistPersonalization() && !protected_edit
             ? LearningEnd::kNow
             : LearningEnd::kWhenAllowed;
}

bool Session::CanPersistPersonalization() const {
  return !private_input_field_ && !input_blocks_persistence_ &&
         IsZenzAllowedForInput() && !IsIncognito(*context_);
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

void Session::UndoZenzRejections(UndoEntry& entry, bool can_persist) {
  if (can_persist && entry.zenz_rejection_decisions) {
    engine::ZenzRejectionStore::Instance().Undo(entry.zenz_rejection_decisions);
  }
  entry.zenz_rejection_decisions.reset();
  // The pending changes belong to the edit even when saving is blocked.
  auto& turn_down = entry.zenz_turn_down;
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
  if (!IsCurrentZenzLiveCorrectionCallback(*command)) {
    if (auto* pending = ZenzCheck()) {
      pending->captured.reset();
      pending->prepared_lookup.reset();
    }
    ZenzDebugOutput("[zenz] stale zenz callback");
    OutputUnappliedAction(command);
    return true;
  }

  // On an explicit Space, avoid a polling gap between the initial check
  // and its follow-up. Keep the same overall deadline and the shorter
  // callback bound for typing, live conversion and other requests.
  uint32_t wait_msec = ZenzCheck() && RerankEnabledOnSpace()
                           ? 4 * kZenzCheckPollMsec
                           : kZenzCheckAnswerWaitMsec;
#if defined(TITIQ_VERIFY_INSTANCE)
  // Checker builds: other waits, to compare them.
  if (const char* env = std::getenv("TITIQ_VERIFY_ZENZ_ANSWER_WAIT_MSEC")) {
    wait_msec = static_cast<uint32_t>(std::atoi(env));
  }
#endif  // TITIQ_VERIFY_INSTANCE
  // The answers that come within the wait are taken in this call, the next
  // check's too (a fix is checked again).
  const absl::Time wait_end = absl::Now() + absl::Milliseconds(wait_msec);
  const auto wait_for_answer = [&] {
    if (ZenzCheck() == nullptr) {
      return false;
    }
    const absl::Time deadline =
        ToZenzWorkerDeadline(CurrentZenzCheckDeadline());
    return WaitForZenzCheckAnswer(std::min(wait_end, deadline));
  };
  wait_for_answer();
  bool result = AdvancePendingZenzLiveCorrection(command,
                                                 /*live_callback=*/true);
  while (wait_for_answer()) {
    command->clear_output();
    result = AdvancePendingZenzLiveCorrection(command);
  }
  return result;
}

bool Session::WaitForZenzCheckAnswer(const absl::Time wait_end) {
  const PendingZenzLiveCorrection* const check = ZenzCheck();
  if (zenz_live_corrector_ == nullptr || check == nullptr ||
      !check->verify_fixer) {
    return false;
  }
  absl::Time until = wait_end;
  if (check->verify_fixer->reviewing()) {
    until = std::min(until, ToZenzWorkerDeadline(CurrentZenzCheckDeadline()));
  }
  const absl::Time began = absl::Now();
  if (began >= until) {
    return false;
  }
  const bool answered =
      zenz_live_corrector_->WaitForResult(check->generation, until);
  ZenzDebugOutput(absl::StrCat(
      "[zenz] answer wait us=", absl::ToInt64Microseconds(absl::Now() - began),
      " answered=", ZenzBool(answered)));
  return answered;
}

bool Session::AdvancePendingZenzLiveCorrection(commands::Command* command,
                                               bool live_callback) {
  command->mutable_output()->set_consumed(true);

  const absl::Time now = Clock::GetAbslTime();
  // Every path below ends by returning what may end the check: `pending` is
  // not used after it.
  PendingZenzLiveCorrection& pending = *ZenzCheck();
  if (!pending.verify_fixer) {
    if (pending.space) {
      return FinishZenzVerifyOnSpace(command, "", "zenz_privacy_changed");
    }
    // The scheduled live check hasn't sent a request yet. Don't start one
    // after its display budget was already spent waiting for this callback.
    if (const auto held = HeldZenzCheckDeadline(); held && now >= *held) {
      return FinishZenzCheckWithoutFix(command, "zenz_hold_timeout");
    }
    // The user's words in the shown text, from the same conversion.
    // A change before this point is handled by re-converting below. From
    // here to the last replay, all saved heads must use the same dictionary.
    pending.dictionary = DictionarySnapshot{};
    std::optional<engine::ConversionForCheck> shown;
    if (live_callback && pending.captured &&
        MatchesShownConversion(*pending.captured, pending)) {
      pending.homophone_revision = pending.captured->revision;
      shown = std::move(pending.captured->conversion);
      ZenzDebugOutput("[zenz] shown_reuse hit");
    }
    pending.captured.reset();
    if (!shown) {
      ZenzDebugOutput("[zenz] shown_reuse fallback");
      pending.homophone_revision = ConversionRevision::Capture();
      shown = context_->converter().ConvertForCheck(
          context_->composer(), context_->client_context(), pending.preferences,
          nullptr, nullptr);
    }
    if (!shown.has_value() || shown->value != pending.mozc_value) {
      // The check would not start from the text shown: Mozc's text stays.
      ZenzDebugOutput("[zenz] verify skipped: shown text differs");
      return FinishZenzCheckWithoutFix(command,
                                       "zenz_verify_shown_text_differs");
    }
    pending.issued_at = now;
    pending.BeginVerification(std::move(*shown));
    return AdvanceZenzVerifyCorrection(command);
  }

  if (zenz_live_corrector_ == nullptr) {
    ZenzDebugOutput("[zenz] async corrector missing");
    return FinishZenzCheckWithoutFix(command, "zenz_async_corrector_missing");
  }

  if (pending.verify_fixer->boundary_shift() &&
      (!RerankEnabled() || now >= CurrentZenzCheckDeadline())) {
    zenz_live_corrector_->CancelPending();
    return FinishZenzCheckWithoutFix(command, "zenz_verify_mozc_stands");
  }
  const bool local_comparison =
      pending.verify_fixer->stop() == ZenzVerifyFixer::Stop::kLocalComparison;
  if (pending.Comparing() &&
      (!(local_comparison ? ReviewAllowed() : CanRerankSentence()) ||
       now >= CurrentZenzCheckDeadline())) {
    zenz_live_corrector_->CancelPending();
    pending.verify_fixer->AbortFocus();
    return AdvanceZenzVerifyCorrection(command);
  }
  if (pending.verify_fixer->reviewing() &&
      (now >= CurrentZenzCheckDeadline() || !CanPersistPersonalization())) {
    ZenzDebugOutput(now >= CurrentZenzCheckDeadline()
                        ? "[zenz] context_review timeout stage=wait"
                        : "[zenz] context_review aborted");
    zenz_live_corrector_->CancelPending();
    pending.verify_fixer->AbortFocus();
    return AdvanceZenzVerifyCorrection(command);
  }
  std::optional<ZenzLiveResponse> response =
      zenz_live_corrector_->TakeResult(pending.generation);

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

    if (!pending.verify_fixer->reranking())
      pending.verify_fixer->RecordPromptCoverage(response->debug);
    if (pending.verify_fixer->focusing()) {
      const bool expired = Clock::GetAbslTime() >= CurrentZenzCheckDeadline();
      if (!response->ok || response->timeout || expired) {
#if defined(TITIQ_VERIFY_INSTANCE)
        // A timely transport reply can still miss the focus deadline.
        if (expired) ZenzDebugOutput("[zenz] focus timeout");
#endif
        if (pending.verify_fixer->reviewing()) {
          if (response->timeout) {
            ZenzDebugOutput("[zenz] context_review timeout stage=response");
          } else {
            ZenzDebugOutput(expired ? "[zenz] context_review timeout stage=late"
                                    : "[zenz] context_review aborted");
          }
        }
        pending.verify_fixer->AbortFocus();
      } else if (pending.verify_fixer->reranking()) {
        const size_t index =
            response->value.size() == 1
                ? static_cast<unsigned char>(response->value[0])
                : 0;
        pending.verify_fixer->FinishRerank(index);
        ZenzDebugOutput("[zenz] rerank complete");
      } else {
        const bool reviewing = pending.verify_fixer->reviewing();
        pending.verify_fixer->ScoreFocus(response->tokens);
        if (reviewing && !pending.verify_fixer->reviewing() &&
            !pending.verify_fixer->HasReviewWinner()) {
          LogReviewPrune(*pending.verify_fixer);
          ZenzDebugOutput("[zenz] context_review rejected");
        }
      }
      return AdvanceZenzVerifyCorrection(command);
    }
    if (!response->ok && response->debug == "socket_verify_unsupported") {
      zenz_verify_unsupported_ = true;
      return FinishZenzCheckWithoutFix(command, "socket_verify_unsupported");
    }
    if (response->ok && !response->timeout) {
      if (pending.verify_fixer->verifies() == 0)
        pending.branch = response->branch;
      using Rerank = PendingZenzLiveCorrection::Rerank;
      if (pending.rerank != Rerank::kClosed &&
          pending.rerank != Rerank::kSubmitted) {
        pending.rerank = absl::EndsWith(response->debug, " rinna=1")
                             ? Rerank::kReady
                             : Rerank::kUnavailable;
      }
      // A retry can take ownership after the initial conversion was made.
      std::optional<float> initial_margin;
      if (pending.contextual_word && pending.verify_fixer->verifies() == 0 &&
          !pending.retry_protection && HasPlainConversionInput()) {
        initial_margin = ZenzConfidenceMarginFor(
            pending.key, pending.has_prompt_context, pending.mozc_value);
      }
      // A subsequent verification never sends or replaces this batch.
      if (!pending.homophones.empty() && !pending.verify_fixer->verifies()) {
        const uint8_t index = response->homophone_index;
        if (initial_margin && index && index < pending.homophones.size() &&
            pending.rerank == Rerank::kReady && CanCompareHomophones()) {
          const auto form = zenz::HomophoneForm::Parse(pending.mozc_value);
          if (form &&
              form == zenz::HomophoneForm::Parse(pending.homophones[index])) {
            pending.homophone_index = index;
            pending.homophone_lower_mask = response->homophone_lower_mask;
          }
        }
        if (!pending.homophone_index) pending.homophones.clear();
      }
      const bool compound = pending.verify_fixer->checking_compound();
      pending.verify_fixer->OnVerified(std::move(response->tokens),
                                       initial_margin);
      if (compound && !pending.verify_fixer->fixes())
        pending.sentence_segments.pop_back();
    } else {
      pending.verify_fixer->OnVerified(std::nullopt);
    }
    return AdvanceZenzVerifyCorrection(command);
  }

  ++pending.poll_count;
  const uint32_t max_poll_count = pending.WaitMsec() / kZenzCheckPollMsec + 2;
  absl::string_view reason = ExpiredZenzCheckReason(now);
  if (reason.empty() && !pending.space &&
      pending.poll_count >= max_poll_count) {
    reason = "zenz_async_poll_exhausted";
  }
  if (!reason.empty()) {
    if (pending.verify_fixer->focusing()) {
      if (pending.verify_fixer->reviewing()) {
        ZenzDebugOutput("[zenz] context_review timeout stage=poll_limit");
      }
      pending.verify_fixer->AbortFocus();
      return AdvanceZenzVerifyCorrection(command);
    }
    ZenzDebugOutput(absl::StrCat(
        "[zenz] async no result reason=", reason,
        " generation=", pending.generation, " poll_count=", pending.poll_count,
        " async_wait_msec=", pending.WaitMsec(), " ",
        ZenzRedactedTextStats("key", pending.key),
        " context_class=", pending.context_class));
    return FinishZenzCheckWithoutFix(command, reason);
  }
  ZenzDebugOutput(absl::StrCat(
      "[zenz] async pending generation=", pending.generation,
      " poll_count=", pending.poll_count, " ",
      ZenzRedactedTextStats("key", pending.key),
      " context_class=", pending.context_class));
  return OutputPendingZenzCheck(command);
}

bool Session::OutputPendingZenzCheck(commands::Command* command) const {
  OutputShownLiveConversion(command);
  // The callback itself waits for the answer. A full poll interval
  // between checks can consume the budget for the last comparison.
  // A positive delay yields to keystrokes. This changes neither the live
  // callback wait nor the reserves used for scoring and replay.
  constexpr uint32_t kResumeMsec = 1;
  ZenzCheck()->AttachCallback(
      command, RerankEnabled() ? kResumeMsec : kZenzCheckPollMsec);
  return true;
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
    const bool show_candidate_window, const bool initial_reconversion) {
  if ((context_->use_live_conversion() && !initial_reconversion) ||
      context_->state() != ImeContext::COMPOSITION) {
    return false;
  }
  const composer::Composer& composer = context_->composer();
  const std::string key = composer.GetQueryForConversion();
  if (key.empty() || RefuseZenz(key).refused) return false;
  PendingZenzLiveCorrection pending;
  // Space may be the first conversion in this process. Loading the pin
  // store during ranking would otherwise stale the first lookup itself.
  const auto& client = context_->client_context();
  if (!initial_reconversion && context_->GetConfig().use_rinna_reranking() &&
      !client.preceding_text().empty() && HasPlainConversionInput() &&
      client.input_field_type() == commands::Context::NORMAL &&
      composer.GetInputFieldType() == commands::Context::NORMAL &&
      (!client.has_zenz_preceding_text() ||
       client.zenz_preceding_text() == client.preceding_text()) &&
      Util::CharsLen(key) <= 12 && Util::IsScriptType(key, Util::HIRAGANA)) {
    pending.homophone_revision =
        engine::PinnedCandidateStore::Instance().CaptureUnpinnedRevision(key);
  }
  std::optional<engine::ConversionForCheck> mozc =
      context_->converter().ConvertForCheck(
          composer, context_->client_context(), preferences, nullptr, nullptr);
  if (!mozc.has_value() || mozc->value.empty() ||
      !EvaluateZenzLiveValuePrivacy(mozc->value,
                                    kMaxZenzVerifyValueChars)
           .allow) {
    return false;
  }

  CancelPendingZenzLiveCorrection();
  pending.key = key;
  pending.mozc_value = mozc->value;
  pending.preferences = preferences;
  pending.space_show_candidate_window = show_candidate_window;
  pending.initial_reconversion = initial_reconversion;
  // Only the reading is shown until conversion completes. Retire the old
  // suggestions now, keeping history and manual edits even if the check is
  // later cancelled (for example by a settings change).
  if (context_->converter().CheckState(EngineConverterInterface::SUGGESTION)) {
    context_->mutable_converter()->CancelForLiveEditing();
  }
  BeginZenzCheck(std::move(pending), ReadingOfConversion(*mozc), &*mozc);
  ZenzDebugOutput("[zenz] verify on space started");
  return AdvanceZenzVerifyCorrection(command);
}

bool Session::FinishZenzVerifyOnSpace(commands::Command* command,
                                      std::string prefix,
                                      const absl::string_view reason) {
  command->mutable_output()->set_consumed(true);
  // The check ends below: what is needed of it is copied first.
  const PendingZenzLiveCorrection& check = *ZenzCheck();
  const ConversionPreferences preferences = check.preferences;
  const auto replay = check.replay;
  const bool show_candidate_window = check.space_show_candidate_window;
  const bool initial_reconversion = check.initial_reconversion;
  const bool starts_retry = check.retry_protection.has_value();
  SurfacePrefixConstraint constraint;
  constraint.prefix = std::move(prefix);
  constraint.keep_kanji_words = check.keep_kanji_words;
  // Zenz's changes to Mozc's text, which Ctrl+Delete brings back and turns
  // down.  Picking Mozc's words from the candidates turns nothing down.
  std::optional<ZenzRejectionCandidate> turn_down;
  if (!constraint.prefix.empty() && check.verify_fixer &&
      !check.sentence_segments.empty()) {
    const std::string& fixed = check.verify_fixer->sentence();
    for (const auto& [sentence, segments] : check.sentence_segments) {
      if (sentence == fixed) {
        turn_down = ZenzRejectionCandidate{
            check.mozc_value,
            engine::ZenzPlacedChangesBetween(
                check.sentence_segments.front().second, segments)};
        break;
      }
    }
  }
  CancelPendingZenzLiveCorrection();
  zenz_space_fix_.reset();
  zenz_fix_taken_.reset();

  bool converted = false;
  bool missed_replay = false;
  if (!constraint.prefix.empty()) {
    SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
    // Keep the plan local to this conversion, outside the undo record.
    auto current = preferences;
    current.checked_plan = replay;
    converted = context_->mutable_converter()->ConvertWithSurfacePrefix(
        context_->composer(), context_->client_context(), current, constraint,
        &outcome);
    ZenzDebugOutput(absl::StrCat(
        "[zenz] verify on space applied=",
        ZenzBool(outcome == SurfacePrefixOutcome::kApplied)));
    missed_replay = replay && replay->ChecksPublication() &&
                    outcome != SurfacePrefixOutcome::kApplied;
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
    if (initial_reconversion) {
      return LeaveTheSelectionOnFailedReconversion(command);
    }
    OutputComposition(command);
    return true;
  }
  ClearPendingRerankedPreeditCommitAfterConvertCancel();
  SetSessionState(ImeContext::CONVERSION, context_.get());
  if (starts_retry) {
    BeginRetryDisplay();
  } else if (show_candidate_window) {
    context_->mutable_converter()->SetCandidateListVisible(true);
  }
  Output(command);
  command->mutable_output()->set_zenz_live_correction_debug(
      missed_replay ? "zenz_verify_mozc_stands" : std::string(reason));
  if (initial_reconversion) {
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

namespace {

bool AllowedZenzText(absl::string_view text) {
  return EvaluateZenzLiveValuePrivacy(text, kMaxZenzVerifyValueChars).allow;
}

bool AllowedZenzReview(absl::string_view original, absl::string_view full,
                       ZenzVerifyFixer::LocalTexts local) {
  return AllowedZenzText(original) && AllowedZenzText(full) &&
         (local.reading.empty() ||
          (EvaluateZenzLiveKeyPrivacy(local.reading).allow &&
           AllowedZenzText(local.original) &&
           AllowedZenzText(local.alternative)));
}

// Width folding can turn adjacent words into a domain. Inspect the exact
// wire target and the whole source in the same width, even when the target
// is a prefix or an edit that would remove the sensitive part.
bool AllowedZenzVerification(const ZenzVerifyFixer& fixer,
                             absl::string_view original,
                             absl::string_view target) {
  if (!fixer.reviewing()) {
    const auto folded = japanese::FullWidthAsciiToHalfWidthAscii(original);
    return AllowedZenzText(target) &&
           (folded == target || AllowedZenzText(folded));
  }
  // Check both views of each edit before even its first local score.
  const auto local = fixer.ReviewLocalTexts();
  const auto full = fixer.ReviewFullText();
  return (target == full || AllowedZenzText(target)) &&
         AllowedZenzReview(fixer.ReviewOriginalText(), full, local);
}

// An earlier verification can have selected a different source. Locate
// each original name by its reading offset, even when other words changed.
bool KeepsSelectedNames(const std::vector<converter::Candidate>& original,
                        const std::vector<converter::Candidate>& source) {
  size_t key_offset = 0;
  size_t source_offset = 0;
  auto next = source.begin();
  for (const auto& head : original) {
    if (!head.user_dictionary_spans.empty()) return false;
    if (!head.proper_noun_spans.empty()) {
      while (next != source.end() && source_offset < key_offset) {
        source_offset += next->key.size();
        ++next;
      }
      if (next == source.end() || source_offset != key_offset ||
          head.key != next->key || head.value != next->value ||
          head.proper_noun_spans != next->proper_noun_spans) {
        return false;
      }
    }
    key_offset += head.key.size();
  }
  return true;
}

absl::string_view DigitReading(absl::string_view reading,
                               const std::vector<engine::ZenzSegment>& parts,
                               absl::string_view prefix) {
  prefix.remove_suffix(1);  // First ASCII digit.
  for (const auto& part : parts) {
    if (prefix.empty()) return reading;
    const auto value = japanese::FullWidthAsciiToHalfWidthAscii(part.value);
    if (absl::ConsumePrefix(&prefix, value)) {
      if (!absl::ConsumePrefix(&reading, part.key)) return {};
      continue;
    }
    // A particle may be the first kana of the following number.
    if (!absl::StartsWith(value, prefix)) return {};
    const auto tail = absl::string_view(value).substr(prefix.size());
    if (!absl::EndsWith(part.key, tail) || !absl::StartsWith(reading, part.key))
      return {};
    return reading.substr(part.key.size() - tail.size());
  }
  return {};
}

}  // namespace

// Only a context review can replay a path with selected names. Ordinary
// focus validates such a sentence against the unmodified preferences.
bool Session::NeedsFocusPlan() const {
  const auto& check = *ZenzCheck();
  const auto& fixer = *check.verify_fixer;
  if (fixer.FocusSource() >= check.checked.size()) return false;
  const auto& source = check.checked[fixer.FocusSource()];
  return !source.empty() &&
         (fixer.HasReviewWinner() ||
          std::none_of(source.begin(), source.end(), [](const auto& c) {
            return !c.proper_noun_spans.empty();
          }));
}

// Scheduling is only an estimate. Capture a fresh revision immediately
// before the full lookup and check it again before reusing the result.
std::optional<uint64_t> Session::CaptureFocusRevision() const {
  const auto& check = *ZenzCheck();
  if (check.user_word_places.empty() || check.verify_fixer->HasReviewWinner() ||
      check.preferences.checked_plan || check.retry_protection ||
      check.initial_reconversion || !check.reading_corrections.empty() ||
      !CanReuseConversion() || !check.dictionary.Current())
    return std::nullopt;
  return ConversionRevision::Capture();
}

// Optional work uses the original deadline and pending generation. Never
// overwrite the checked sentence while another score is outstanding.
bool Session::SubmitFocusCandidate(const std::string& baseline) {
  auto& check = *ZenzCheck();
  auto& fixer = *check.verify_fixer;
  using FocusContext = ZenzVerifyFixer::FocusContext;
  auto context = check.has_prompt_context ? FocusContext::kWithPrompt
                                          : FocusContext::kNoPrompt;
  // A count can be checked by Zenz alone. Never pass a discarded
  // intermediate path (or its text) to the second model.
  std::vector<std::string> readings, initial_readings;
  if (!fixer.focusing() && fixer.stop() == ZenzVerifyFixer::Stop::kPassed &&
      CanStartReview() && fixer.VerifiedSource() < check.checked.size()) {
    const auto& first = check.checked.front();
    const auto& current = check.checked[fixer.VerifiedSource()];
    // After a correction, only a short pair can propose another local edit.
    const bool standalone =
        check.HasEmptyLeftContext() && first.size() >= 2 &&
        ((fixer.verifies() == 1 && !fixer.fixes()) ||
         (first.size() == 2 &&
          Util::CharsLen(check.key) <= kZenzConfidenceShortKeyChars));
    const bool needs_readings =
        fixer.fixes() == 1 ||
        (fixer.fixes() > 0 &&
         baseline.find_first_of("0123456789") != std::string::npos);
    const auto eligible = [](const auto& path) {
      return !path.empty() &&
             std::none_of(path.begin(), path.end(), [](const auto& head) {
               return head.ReadsAsAnother() ||
                      !head.user_dictionary_spans.empty() ||
                      !head.proper_noun_spans.empty();
             });
    };
    if ((standalone || needs_readings) && eligible(first) &&
        (fixer.VerifiedSource() == 0 || eligible(current))) {
      const auto matches_key = [&] {
        absl::string_view reading = check.key;
        for (const auto& part : first)
          if (!absl::ConsumePrefix(&reading, part.key)) return false;
        return reading.empty();
      };
      if (standalone && matches_key()) context = FocusContext::kStandalone;
      if (needs_readings ||
          (context == FocusContext::kStandalone && first.size() == 2)) {
        for (const auto& part : current) readings.push_back(part.key);
        for (const auto& part : first) initial_readings.push_back(part.key);
      }
    }
  }
  fixer.StartFocus(baseline, CanRerankSentence(), readings, context,
                   initial_readings,
                   /*prune_rejected=*/check.space || ReviewAllowed());
  // Normally reserve four polls for validation and final conversion.
  constexpr int64_t kReserveMsec = 4 * kZenzCheckPollMsec;
  // A previously verified sentence can reappear after a fallback. Consume
  // hits one at a time so the ordinary stopping rule still runs between them.
  while (fixer.HasReusableFocusScore() &&
         Clock::GetAbslTime() + absl::Milliseconds(kReserveMsec) <
             CurrentZenzCheckDeadline()) {
    const auto target = fixer.FocusTarget();
    if (!AllowedZenzVerification(fixer, baseline, target)) {
      fixer.AbortFocus();
      return false;
    }
    if (!fixer.ReuseFocusScore()) break;
    ZenzDebugOutput("[zenz] focus_score reused");
  }
  bool first_review_request = false;
  if (fixer.CanStartContextReview() &&
      fixer.FocusSource() < check.checked.size() &&
      !check.checked[fixer.FocusSource()].empty() && !check.retry_protection &&
      !context_->reconverting_selection() && CanPersistPersonalization()) {
    if (Clock::GetAbslTime() >= check.ReviewDeadline()) {
      ZenzDebugOutput("[zenz] context_review timeout stage=before_start");
      fixer.FinishFocus();
      return false;
    }
    const auto& source = check.checked[fixer.FocusSource()];
    if (fixer.FocusSource() != 0 &&
        !KeepsSelectedNames(check.checked.front(), source)) {
      return false;
    }
    // A name fixes the entire segment containing it. The original ranges
    // remain in effect for all checks, including the final conversion.
    std::vector<std::string> readings;
    std::vector<size_t> fixed_segments;
    std::string key;
    std::string value;
    for (const auto& head : source) {
      if (!head.user_dictionary_spans.empty()) return false;
      if (!head.proper_noun_spans.empty()) {
        fixed_segments.push_back(readings.size());
      }
      key += head.key;
      value += head.value;
      readings.push_back(head.key);
    }
    if (key == check.key && value == baseline) {
      fixer.StartContextReview(readings, fixed_segments, AllowedZenzReview);
      first_review_request = fixer.reviewing();
      if (!first_review_request) LogReviewPrune(fixer);
    }
  }
  if (!fixer.focusing()) return false;

  const absl::Time now = Clock::GetAbslTime();
  const bool direct = fixer.stop() == ZenzVerifyFixer::Stop::kDirectComparison;
  const bool live_direct = direct && !check.space;
  if (live_direct && (!CanStartReview() || !CanRerankSentence())) {
    fixer.FinishFocus();
    return false;
  }
  // Without a follow-up in SubmitRerank or SubmitNamedWindow, a context
  // review needs only the same validation reserve as a final rerank.
  const bool no_follow_up =
      !direct && !fixer.HasRerankChoices() &&
      (check.named_groups.empty() || baseline == check.mozc_value) &&
      ReviewAllowed();
  const bool final_review = no_follow_up && fixer.reviewing();
  // With one full lookup instead of two, keep three polls for validation.
  const bool one_lookup = check.space && no_follow_up && !fixer.reviewing() &&
                          fixer.FocusScored() == 0 &&
                          fixer.stop() != ZenzVerifyFixer::Stop::kNoPath &&
                          CaptureFocusRevision() && !NeedsFocusPlan();
  // Run the 8 ms score and 12 ms dictionary lookup together, leaving
  // one poll after the worker for the final protection and rejection checks.
  const bool overlap = one_lookup && fixer.FocusWinner().empty() &&
                       fixer.FocusTargetUnfolded() &&
                       check.generation == zenz_live_generation_ &&
                       baseline == fixer.sentence();
  const int64_t remaining =
      absl::ToInt64Milliseconds(CurrentZenzCheckDeadline() - now) -
      (live_direct || final_review ? kReplayReserveMsec
       : direct || overlap         ? kZenzCheckPollMsec
       : one_lookup                ? 3 * kZenzCheckPollMsec
                                   : kReserveMsec);
  const int64_t rounds = std::max<int64_t>(
      1, fixer.verifies() + static_cast<int64_t>(fixer.FocusScored()));
  const int64_t elapsed = absl::ToInt64Milliseconds(now - check.issued_at);
  const int64_t cost =
      std::max<int64_t>(kZenzCheckPollMsec, (elapsed + rounds - 1) / rounds);
  // Local requests are usually shorter than a full verification. Keep
  // the validation reserve and bound the worker by the remaining time.
  // The first full check includes prompt decoding and converter work.
  // Its average is a poor estimate for a same-prompt first alternative.
  // Give it priority over the optional batch within the same deadline.
  const bool first_review = fixer.FocusScored() == 0 && ReviewAllowed();
  const bool retry_suffix =
      first_review && fixer.stop() == ZenzVerifyFixer::Stop::kNoPath;
  const int64_t next_cost = (fixer.reviewing() || retry_suffix || direct)
                                ? kZenzCheckPollMsec
                            : first_review ? 2 * kZenzCheckPollMsec
                                           : cost;
  if (fixer.FocusDecided() ||
      remaining < (live_direct ? kMinScoreMsec : next_cost)) {
    if (fixer.reviewing()) {
      ZenzDebugOutput(
          first_review_request
              ? "[zenz] context_review timeout stage=start_budget"
              : "[zenz] context_review timeout stage=continue_budget");
    }
    // Only completed scores can proceed to full validation.
    fixer.FinishFocus();
    return false;
  }

  ZenzLiveRequest request;
  request.generation = check.generation;
  request.branch = check.branch;
  request.key = check.key;
  request.prompt = check.prompt;
  request.pipe_name = context_->GetConfig().zenz_live_correction_pipe_name();
  request.verify = true;
  request.verify_target = fixer.FocusTarget();
  if (!AllowedZenzVerification(fixer, baseline, request.verify_target)) {
    if (fixer.reviewing()) ZenzDebugOutput("[zenz] context_review aborted");
    fixer.AbortFocus();
    return false;
  }
  if (!fixer.ReviewReading().empty()) {
    // Only the current composition can supply local left context. Its
    // selection, length limit and sanitization follow the usual rules.
    const auto& config = context_->GetConfig();
    const auto before = zenz_context_assembler_.Assemble(
        fixer.ReviewContext(), GetZenzLiveCorrectionLeftContextLength(config));
    request.prompt =
        CheckedPrompt(config, fixer.ReviewReading(), before.prompt_context);
  }
  request.timeout_msec = std::min<int64_t>(remaining, check.WaitMsec());
  if (first_review_request) ZenzDebugOutput("[zenz] context_review start");
#if defined(TITIQ_VERIFY_INSTANCE)
  ZenzDebugOutput(
      absl::StrCat("[zenz] focus submit generation=", check.generation));
#endif
  EnsureZenzLiveCorrector()->Submit(std::move(request));
  if (overlap) {
    const auto target = fixer.FocusTarget();
    PrepareZenzLookup(check, LookupPurpose::kFocus, baseline, target, target);
  }
  if (live_direct) check.RecordComparison();
  if (const auto* pair = fixer.DistantPair();
      check.space && pair && remaining >= kReserveMsec)
    PrepareReplay(baseline, *pair);
  return true;
}

bool Session::RerankEnabled() const {
  const auto& check = *ZenzCheck();
  const auto& config = context_->GetConfig();
  const bool mode =
      check.space ? !config.use_live_conversion()
                  : context_->use_live_conversion() && live_conversion_active_;
  return mode && check.rerank != PendingZenzLiveCorrection::Rerank::kClosed &&
         config.use_rinna_reranking() && config.use_zenz_live_correction() &&
         !check.initial_reconversion && !check.retry_protection &&
         check.reading_corrections.empty() && check.withheld.empty() &&
         !context_->reconverting_selection() && CanPersistPersonalization() &&
         IsZenzAllowedForInput();
}

bool Session::CanCompareHomophones() const {
  const auto& check = *ZenzCheck();
  const auto& client = context_->client_context();
  return check.homophone_revision &&
         ConversionRevision::Current(*check.homophone_revision) &&
         RerankEnabled() && HasPlainConversionInput() &&
         !client.preceding_text().empty() &&
         (!client.has_zenz_preceding_text() ||
          client.zenz_preceding_text() == client.preceding_text()) &&
         check.prompt == CheckedPrompt(context_->GetConfig(), check.key,
                                       client.preceding_text()) &&
         check.dictionary.Current() && ReviewBudgetMsec() > 0 &&
         !engine::PinnedCandidateStore::Instance().Lookup(check.key);
}

bool Session::RerankEnabledOnSpace() const {
  return ZenzCheck()->space && RerankEnabled();
}

int64_t Session::ReviewBudgetMsec() const {
  return absl::ToInt64Milliseconds(
      std::min(ZenzCheck()->ReviewDeadline(), CurrentZenzCheckDeadline()) -
      Clock::GetAbslTime());
}

bool Session::ReviewAllowed() const {
  const auto& check = *ZenzCheck();
  using Rerank = PendingZenzLiveCorrection::Rerank;
  if ((check.rerank != Rerank::kReady && check.rerank != Rerank::kSubmitted) ||
      !RerankEnabled())
    return false;
  if (!check.checked.empty() && check.checked.front().size() == 1) {
    if (!check.verify_fixer || !check.verify_fixer->done() ||
        check.verify_fixer->stop() != ZenzVerifyFixer::Stop::kPassed ||
        check.checked.size() > 2 || check.checked.back().size() != 1 ||
        check.checked.back().front().value != check.key ||
        context_->converter().HasLiveEdits() ||
        engine::PinnedCandidateStore::Instance().Lookup(check.key) ||
        Clock::GetAbslTime() >= check.ReviewDeadline())
      return false;
    return true;
  }
  return check.space ||
         (!check.checked.empty() && check.checked.front().size() >= 2 &&
          Clock::GetAbslTime() < check.ReviewDeadline());
}

// Check the budget before replacing ordinary verification with an
// optional comparison. Recheck it at submission after any dictionary work.
bool Session::CanStartReview() const {
  const auto& check = *ZenzCheck();
  return check.rerank == PendingZenzLiveCorrection::Rerank::kReady &&
         ReviewAllowed() &&
         (check.space ||
          ReviewBudgetMsec() >= kMinScoreMsec + kReplayReserveMsec);
}

bool Session::CanRerankSentence() const {
  const auto& check = *ZenzCheck();
  if (!ReviewAllowed() || check.checked.empty() ||
      check.checked.front().empty())
    return false;
  // A rejected verification is not a source of candidates. Its heads
  // may be absent even though every retained path can be replayed.
  const auto& fixer = *check.verify_fixer;
  for (size_t i = 0; i < check.checked.size(); ++i) {
    if (fixer.stop() == ZenzVerifyFixer::Stop::kScoreWorse &&
        i > fixer.VerifiedSource())
      break;
    const auto& source = check.checked[i];
    if (source.empty()) return false;
    for (const auto& head : source) {
      if (head.ReadsAsAnother() || !head.user_dictionary_spans.empty() ||
          !head.proper_noun_spans.empty())
        return false;
    }
  }
  return true;
}

// Only these local readings and values cross the worker boundary. Full
// candidates stay in the fixer for privacy checks and dictionary replay.
bool Session::SubmitLocalComparison(ZenzVerifyFixer::LocalComparison plan,
                                    const std::string& reading,
                                    const std::vector<std::string>& values) {
  auto& check = *ZenzCheck();
  auto& fixer = *check.verify_fixer;
  if (!CanStartReview() || reading.empty() ||
      !EvaluateZenzLiveKeyPrivacy(reading).allow || values.size() < 2 ||
      values.size() != plan.candidates.size())
    return false;
  ZenzLiveRequest request;
  request.generation = check.generation;
  request.branch = check.branch;
  request.key = reading;
  request.prompt = ZenzPromptBuilder().Build(reading, ZenzPromptOptions{});
  request.pipe_name = context_->GetConfig().zenz_live_correction_pipe_name();
  request.verify = true;
  request.rerank = true;
  const bool combined =
      plan.policy == ZenzVerifyFixer::LocalComparison::Policy::kCombined;
  request.verify_target = combined ? "C" : "B";
  for (size_t i = 0; i < values.size(); ++i) {
    const auto& local = values[i];
    if (local.empty() || local.find('\0') != std::string::npos ||
        !AllowedZenzVerification(fixer, fixer.sentence(), local) ||
        !AllowedZenzVerification(
            fixer, check.mozc_value,
            japanese::FullWidthAsciiToHalfWidthAscii(plan.candidates[i].text)))
      return false;
    if (i) request.verify_target += '\0';
    request.verify_target += local;
  }
  // Only Space can overlap a speculative dictionary lookup with scoring.
  const auto remaining =
      ReviewBudgetMsec() - (combined || !check.space ? kReplayReserveMsec : 2);
  if (remaining < (combined ? kMinScoreMsec : 2 * kMinScoreMsec) ||
      request.verify_target.size() > zenz::kZenzWireMaxVerifyTargetBytes)
    return false;
  request.timeout_msec = remaining;
  check.RecordComparison();
  fixer.StartLocalComparison(std::move(plan));
  ZenzDebugOutput(combined ? "[zenz] rerank submit window"
                           : "[zenz] rerank submit local");
  EnsureZenzLiveCorrector()->Submit(std::move(request));
  return true;
}

bool Session::SubmitNearbySpellings() {
  auto& check = *ZenzCheck();
  auto& fixer = *check.verify_fixer;
  if (check.checked.size() != 1 || check.checked.front().empty() ||
      fixer.sentence() != check.mozc_value)
    return false;
  const auto& source = check.checked.front();
  auto plan = fixer.NearbySpellings();
  if (!plan || plan->segment >= source.size()) return false;
  const size_t i = plan->segment;
  bool name = false;
  std::string key;
  std::string value;
  for (size_t j = 0; j < source.size(); ++j) {
    const auto& part = source[j];
    if (part.ReadsAsAnother() || !part.user_dictionary_spans.empty())
      return false;
    if (!part.proper_noun_spans.empty()) {
      if (j == i || j == i - 1) return false;
      name = true;
    }
    key += part.key;
    value += part.value;
  }
  if (!name || key != check.key || value != check.mozc_value) return false;
  const auto reading = source[i - 1].key + source[i].key;
  std::vector<std::string> values;
  for (const auto& candidate : plan->candidates) {
    const auto& word = candidate.changed.empty()
                           ? source[i].value
                           : candidate.changed.front().second;
    values.push_back(
        japanese::FullWidthAsciiToHalfWidthAscii(source[i - 1].value + word));
  }
  // The least highly ranked alternative may disappear on a prefix
  // reconversion. Check its dictionary path during the worker wait.
  // Bound speculation to one conversion and keep all choices in the score.
  const auto backup = plan->candidates.back();
  if (!SubmitLocalComparison(std::move(*plan), reading, values)) return false;
  if (check.space) PrepareReplay(check.mozc_value, backup);
  return true;
}

void Session::PrepareReplay(const std::string& baseline,
                            const ZenzVerifyFixer::FocusSentence& candidate,
                            size_t source) {
  auto& check = *ZenzCheck();
  if (check.prepared_replay || source >= check.checked.size() ||
      check.checked[source].empty() || !check.dictionary.Current() ||
      Clock::GetAbslTime() >= check.ReviewDeadline())
    return;
  auto preferences = check.preferences;
  const bool restore =
      check.verify_fixer->stop() == ZenzVerifyFixer::Stop::kDirectComparison;
  auto plan = std::make_shared<engine::CheckedSegmentPlan>(
      engine::CheckedSegmentPlan{check.checked[source], candidate.changed, true,
                                 check.dictionary, restore});
  plan->replay = candidate.replay;
  preferences.checked_plan = std::move(plan);
  auto path = CheckFocusPath(baseline, candidate.text, preferences);
  if (path && path->value == candidate.text) {
    check.prepared_replay.emplace(PendingZenzLiveCorrection::PreparedReplay{
        source, baseline, std::move(preferences.checked_plan),
        std::move(*path)});
    ZenzDebugOutput("[zenz] replay prepared");
  }
}

namespace {

// Name-bearing segments are opaque, including their particles. Compare a
// single changed gap between those anchors; other gaps must be identical.
struct ScoreWindow {
  std::string reading;
  std::string prefix;
  std::string suffix;
  size_t first;
  size_t limit;

  std::string Extract(absl::string_view text) const {
    if (!absl::ConsumePrefix(&text, prefix) ||
        !absl::ConsumeSuffix(&text, suffix))
      return {};
    return japanese::FullWidthAsciiToHalfWidthAscii(text);
  }
};

using ScorePath = std::vector<converter::Candidate>;

bool EligiblePath(const ScorePath& path, absl::string_view reading,
                  absl::string_view text) {
  if (path.empty()) return false;
  for (const auto& head : path) {
    if (head.key.empty() || head.value.empty() || head.ReadsAsAnother() ||
        !head.user_dictionary_spans.empty() ||
        !absl::ConsumePrefix(&reading, head.key) ||
        !absl::ConsumePrefix(&text, head.value))
      return false;
  }
  return reading.empty() && text.empty();
}

// A kana prefix can also match a simple respelling of the second word.
// Require the dictionary to move exactly that kana across the boundary.
bool MatchesBoundaryShift(const ZenzVerifyFixer::BoundaryShift& shift,
                          const ScorePath& before,
                          const engine::ConversionForCheck& after,
                          absl::string_view key, absl::string_view original) {
  if (!shift.right || shift.right >= before.size() ||
      before.size() != after.segments.size() ||
      before.size() != after.checked_heads.size() ||
      !after.user_ranges.empty() || !after.proper_nouns.empty() ||
      !MatchesTypedReading(after, key) ||
      !EligiblePath(before, key, original) ||
      !EligiblePath(after.checked_heads, key, after.value))
    return false;
  using engine::CheckedSegmentPlan;
  for (size_t i = 0; i < before.size(); ++i) {
    const auto& old = before[i];
    const auto& part = after.segments[i];
    const auto& head = after.checked_heads[i];
    if (!CheckedSegmentPlan::IsBoundaryWord(old) ||
        !CheckedSegmentPlan::IsBoundaryWord(head) || part.key != head.key ||
        part.value != head.value)
      return false;
    if (i + 1 == shift.right) {
      if (part.key != absl::StrCat(old.key, shift.kana) ||
          part.value != absl::StrCat(old.value, shift.kana))
        return false;
    } else if (i == shift.right) {
      char32_t first;
      if (old.key != absl::StrCat(shift.kana, part.key) ||
          !Util::SplitFirstChar32(part.value, &first, nullptr) ||
          !zenz::NonNumericKanji(first))
        return false;
    } else if (old.key != part.key || old.value != part.value) {
      return false;
    }
  }
  return true;
}

// A word left alone after hiding its neighbor can reverse the full
// sentence's decision simply because a different homophone is common.
// Require unchanged context on each edge touching a name: context
// across the edit cannot stand in for the hidden part of a compound.
bool SharedContext(const converter::Candidate& a,
                   const converter::Candidate& b) {
  if (a.key != b.key || a.value != b.value) return false;
  for (const auto c : Util::Utf8ToUtf32(a.value)) {
    const auto type = Util::GetScriptType(c);
    if (type == Util::KANJI || type == Util::KATAKANA || type == Util::NUMBER)
      return true;
  }
  return false;
}

std::optional<ScoreWindow> ChangedWindow(const ScorePath& initial,
                                         const ScorePath& current,
                                         const std::string& original) {
  std::optional<ScoreWindow> window;
  size_t i = 0, j = 0, offset = 0;
  bool named = false;
  while (i < initial.size() || j < current.size()) {
    const size_t first = i, start = offset, other = j;
    std::string reading, next_reading, next;
    while (i < initial.size() && initial[i].proper_noun_spans.empty()) {
      reading += initial[i].key;
      offset += initial[i++].value.size();
    }
    while (j < current.size() && current[j].proper_noun_spans.empty()) {
      next_reading += current[j].key;
      next += current[j++].value;
    }
    if (reading != next_reading) return std::nullopt;
    if (original.compare(start, offset - start, next) != 0) {
      if (window || i - first < 2 || i - first > 3 || j - other < 2 ||
          j - other > 3 ||
          (first > 0 && !SharedContext(initial[first], current[other])) ||
          (i < initial.size() &&
           !SharedContext(initial[i - 1], current[j - 1])))
        return std::nullopt;
      window = ScoreWindow{reading, original.substr(0, start),
                           original.substr(offset), first, i};
    }
    if (i == initial.size() || j == current.size()) break;
    named = true;
    offset += initial[i++].value.size();
    ++j;
  }
  if (!named || i != initial.size() || j != current.size()) return std::nullopt;
  return window;
}
}  // namespace

bool Session::SubmitNamedWindow(const std::string& baseline) {
  auto& check = *ZenzCheck();
  auto& fixer = *check.verify_fixer;
  if (check.named_groups.empty() || !ReviewAllowed() ||
      fixer.stop() != ZenzVerifyFixer::Stop::kPassed ||
      fixer.has_kept_spelling() || !fixer.FocusWinner().empty() ||
      baseline == check.mozc_value || baseline != fixer.sentence() ||
      fixer.VerifiedSource() + 1 != check.checked.size())
    return false;
  const auto& initial = check.checked.front();
  const auto& current = check.checked.back();
  if (initial.size() != check.named_groups.size() ||
      !EligiblePath(initial, check.key, check.mozc_value) ||
      !EligiblePath(current, check.key, baseline))
    return false;
  for (const auto& path : check.checked) {
    if (!KeepsSelectedNames(initial, path) ||
        !KeepsSelectedNames(path, initial))
      return false;
    for (const auto& part : path)
      if (part.ReadsAsAnother()) return false;
  }
  const auto window = ChangedWindow(initial, current, check.mozc_value);
  if (!window) return false;
  auto choices = ZenzVerifyFixer::InitialAlternatives(
      check.named_groups, check.mozc_value, baseline);
  if (choices.size() < 2) return false;
  std::vector<std::string> values;
  for (const auto& candidate : choices) {
    for (const auto& change : candidate.changed)
      if (change.first < window->first || change.first >= window->limit)
        return false;
    values.push_back(window->Extract(candidate.text));
  }
  return SubmitLocalComparison(
      {window->first, std::move(choices),
       ZenzVerifyFixer::LocalComparison::Policy::kCombined},
      window->reading, values);
}

bool Session::SubmitRerank(const std::string& baseline) {
  auto& check = *ZenzCheck();
  auto& fixer = *check.verify_fixer;
  if (!CanStartReview() || !CanRerankSentence() || baseline != fixer.sentence())
    return false;
  const auto choices = fixer.StartRerank();
  if (choices.empty()) return false;
  ZenzLiveRequest request;
  request.generation = check.generation;
  request.branch = check.branch;
  request.key = check.key;
  request.prompt = check.prompt;
  request.pipe_name = context_->GetConfig().zenz_live_correction_pipe_name();
  request.verify = true;
  request.rerank = true;
  const size_t strict = fixer.FirstStrictChoice();
  if (fixer.TwoWordChoice() == 2 && choices.size() == 3) {
    request.verify_target = "G";
  } else if (const size_t linked = fixer.FirstLinkedChoice()) {
    request.verify_target =
        absl::StrCat("E", strict, linked, fixer.LinkedSourceChoice());
  } else if (fixer.ReviewsBeforeCounter()) {
    request.verify_target = "D";
  } else if (fixer.ConfirmScoredPair()) {
    request.verify_target = "A";
  } else if (strict == 1) {
    request.verify_target = "B";
  } else if (strict == choices.size()) {
    request.verify_target = "C";
  } else if (strict < choices.size() && strict <= 9) {
    request.verify_target.assign(1, static_cast<char>('0' + strict));
  } else {
    fixer.AbortFocus();
    return false;
  }
  // Both stem comparisons require exact replay before scoring.
  const bool single = check.checked.front().size() == 1;
  if (single || fixer.stop() == ZenzVerifyFixer::Stop::kKeptWord) {
    const auto* candidate = fixer.InitialReplayCandidate();
    const auto reserve = check.space && !single ? 0 : kReplayReserveMsec;
    if (!candidate ||
        (candidate->replay == SegmentReplay::kSingleKana) != single ||
        check.prepared_replay || ReviewBudgetMsec() < kMinScoreMsec + reserve) {
      fixer.AbortFocus();
      return false;
    }
    request.verify_target = "F";
    PrepareReplay(baseline, *candidate);
    if (!check.prepared_replay || !check.dictionary.Current() ||
        !check.prepared_replay->conversion.user_ranges.empty() ||
        !check.prepared_replay->conversion.proper_nouns.empty() ||
        check.WouldRomanizeJapanese(check.prepared_replay->conversion)) {
      fixer.AbortFocus();
      return false;
    }
  }
  const size_t header_size = request.verify_target.size();
  for (const auto& text : choices) {
    if (text.empty() || text.find('\0') != std::string::npos ||
        !AllowedZenzVerification(fixer, baseline, text) ||
        !AllowedZenzVerification(fixer, check.mozc_value, text)) {
      fixer.AbortFocus();
      return false;
    }
    if (request.verify_target.size() > header_size)
      request.verify_target += '\0';
    request.verify_target += text;
  }
  // Rechecking the first word after a rejected edit can require an
  // isolated full-prompt decode. Overlap this with dictionary replay
  // even when the first pass finished early.
  // All candidates still compete. A miss must pass normal validation
  // within the same deadline, even if the worker answered in time.
  if (single && (!CanRerankSentence() || !check.dictionary.Current())) {
    fixer.AbortFocus();
    return false;
  }
  const auto budget = ReviewBudgetMsec();
  const bool limited = budget < 2 * (kMinScoreMsec + kReplayReserveMsec);
  // Speculative dictionary work on the typing thread is Space-only.
  const auto* backup = !check.space || single ? nullptr
                       : limited              ? fixer.InitialReplayCandidate()
                                              : fixer.LeadingReplayCandidate();
  const auto remaining = budget - (backup ? 2 : kReplayReserveMsec);
  if (remaining < kMinScoreMsec ||
      request.verify_target.size() > zenz::kZenzWireMaxVerifyTargetBytes) {
    fixer.AbortFocus();
    return false;
  }
  request.timeout_msec = remaining;
  check.RecordComparison();
  ZenzDebugOutput("[zenz] rerank submit");
  EnsureZenzLiveCorrector()->Submit(std::move(request));
  if (backup) {
    PrepareReplay(baseline, *backup);
  } else if (check.space && limited) {
    // Keep the original timeout even if the speculative lookup misses.
    if (auto strict_choice = fixer.StrictReplayChoice())
      PrepareReplay(baseline, strict_choice->candidate, strict_choice->source);
  }
  return true;
}

std::optional<engine::ConversionForCheck> Session::CheckFocusPath(
    const std::string& baseline, const std::string& target,
    const engine::ConversionPreferences& preferences, bool homophone) const {
  const auto& check = *ZenzCheck();
  SurfacePrefixConstraint constraint;
  constraint.prefix = target;
  constraint.purpose = SurfacePrefixConstraint::Purpose::kCheckSuggestion;
  constraint.keep_kanji_words = check.keep_kanji_words;
  constraint.reviewed_value = baseline;
  if (homophone)
    constraint.spelling_check = SurfacePrefixConstraint::SpellingCheck::kBoth;
  SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
  auto converted = context_->converter().ConvertForCheck(
      context_->composer(), context_->client_context(), preferences,
      &constraint, &outcome);
  if (outcome != SurfacePrefixOutcome::kApplied) return std::nullopt;
  return converted;
}

namespace {

// The first conversion can separate the number and its counter, then
// join them after a later correction. Reuse only actual dictionary heads
// at the same reading offset. The final replay still checks both segments.
void RestoreCounterBoundary(const std::vector<converter::Candidate>& initial,
                            engine::CheckedSegmentPlan& plan) {
  if (!plan.require_exact_replay || !plan.restore_focus_source ||
      plan.changed.size() != 1)
    return;
  auto& [i, value] = plan.changed.front();
  if (i >= plan.original.size() || i + 1 >= initial.size()) return;
  const auto n = value.find_first_not_of("0123456789");
  if (n == 0 || n == std::string::npos) return;
  for (size_t j = 0; j < i; ++j)
    if (initial[j].key != plan.original[j].key ||
        initial[j].value != plan.original[j].value)
      return;
  const auto& number = initial[i];
  const auto& suffix = initial[i + 1];
  const auto& old = plan.original[i];
  if (number.key.empty() || suffix.key.empty() ||
      number.key + suffix.key != old.key ||
      number.value + suffix.value != old.value ||
      suffix.value != value.substr(n))
    return;
  value.resize(n);
  plan.original[i] = number;
  plan.original.insert(plan.original.begin() + i + 1, suffix);
}

}  // namespace

bool Session::ValidateFocusCandidate(const std::string& baseline,
                                     std::vector<size_t>* offsets,
                                     bool homophone) {
  auto& check = *ZenzCheck();
  auto& fixer = *check.verify_fixer;
  auto preferences = check.preferences;
  std::optional<engine::ConversionForCheck> converted;
  const auto replay = fixer.WinnerReplay();
  if ((replay == SegmentReplay::kSingleKana ||
       replay == SegmentReplay::kShortPair) &&
      (!CanRerankSentence() || !check.dictionary.Current()))
    return false;
  if (check.prepared_replay && fixer.HasReviewWinner() &&
      check.prepared_replay->plan->replay == replay &&
      fixer.FocusSource() == check.prepared_replay->source &&
      baseline == check.prepared_replay->baseline &&
      check.prepared_replay->conversion.value == fixer.FocusWinner() &&
      check.prepared_replay->plan->changed == fixer.FocusChanges() &&
      check.prepared_replay->plan->dictionary.Current()) {
    preferences.checked_plan = std::move(check.prepared_replay->plan);
    converted = std::move(check.prepared_replay->conversion);
    ZenzDebugOutput("[zenz] replay reused");
  } else if (NeedsFocusPlan()) {
    auto& source = check.checked[fixer.FocusSource()];
    auto plan =
        std::make_shared<engine::CheckedSegmentPlan>(engine::CheckedSegmentPlan{
            std::move(source), fixer.FocusChanges(), fixer.HasReviewWinner(),
            check.dictionary,
            fixer.stop() == ZenzVerifyFixer::Stop::kDirectComparison});
    plan->replay = replay;
    if (fixer.FocusSource() != 0)
      RestoreCounterBoundary(check.checked.front(), *plan);
    preferences.checked_plan = std::move(plan);
  }
  // For ordinary focus with no replay plan, the lookup below uses the
  // same full prefix and preferences as the protection check. A suggestion
  // may veto the path, but cannot change it when it returns kApplied.
  const auto revision = !converted && !preferences.checked_plan
                            ? CaptureFocusRevision()
                            : std::nullopt;
  const auto second = revision ? absl::ToUnixSeconds(Clock::GetAbslTime()) : 0;
  if (revision)
    converted = TakeZenzLookup(check, LookupPurpose::kFocus, baseline,
                               fixer.FocusWinner());
  if (!converted)
    converted =
        CheckFocusPath(baseline, fixer.FocusWinner(), preferences, homophone);
  if (!converted || converted->value != fixer.FocusWinner() ||
      (homophone && (!PlainHomophoneWithReading(*converted, check.key) ||
                     !CanCompareHomophones())) ||
      check.WouldRomanizeJapanese(*converted)) {
    return false;
  }
  if (fixer.HasReviewWinner()) {
    // Equal text alone cannot prove replay: conversion can split the
    // reading differently or select a protected spelling.
    if (!preferences.checked_plan || !converted->user_ranges.empty()) {
      return false;
    }
    const auto& plan = *preferences.checked_plan;
    const bool joined = replay == SegmentReplay::kJoinLastEdits;
    if (converted->segments.size() + (joined ? 1 : 0) != plan.original.size())
      return false;
    size_t key_offset = 0;
    size_t value_offset = 0;
    size_t names = 0;
    for (size_t i = 0; i < converted->segments.size(); ++i) {
      const auto& part = converted->segments[i];
      if (joined) {
        if (part.reading != part.key ||
            !plan.MatchesJoinedPath(i, part.key, part.value))
          return false;
        continue;
      }
      const auto& old = plan.original[i];
      const auto change =
          std::find_if(plan.changed.begin(), plan.changed.end(),
                       [i](const auto& edit) { return edit.first == i; });
      if (part.key != old.key || part.reading != old.key ||
          part.value !=
              (change == plan.changed.end() ? old.value : change->second)) {
        return false;
      }
      // Name offsets in the conversion are absolute. Rebase the original
      // per-segment evidence on the *new* spelling of preceding segments.
      for (auto name : old.proper_noun_spans) {
        name.key_offset += key_offset;
        name.value_offset += value_offset;
        if (change != plan.changed.end() ||
            names >= converted->proper_nouns.size() ||
            name != converted->proper_nouns[names++]) {
          return false;
        }
      }
      key_offset += part.key.size();
      value_offset += part.value.size();
    }
    if (names != converted->proper_nouns.size()) return false;
  }
  // Validate the complete alternative before changing the checked sentence.
  std::vector<size_t> candidate_offsets;
  // Recheck protected words with the same strict plan Space would use.
  // Ordinary focus and the baseline still use the unmodified preferences.
  const bool same_lookup =
      revision && MatchesTypedReading(*converted, check.key) &&
      check.key == context_->composer().GetQueryForConversion() &&
      check.dictionary.Current() && ConversionRevision::Current(*revision) &&
      second == absl::ToUnixSeconds(Clock::GetAbslTime());
#if defined(TITIQ_VERIFY_INSTANCE)
  if (same_lookup) ZenzDebugOutput("[zenz] focus_protected_reuse hit");
#endif
  const bool local = fixer.HasReviewWinner() &&
                     fixer.stop() == ZenzVerifyFixer::Stop::kLocalComparison;
  if (CheckZenzFix(fixer.FocusWinner(), fixer.FocusWinner(),
                   fixer.HasReviewWinner() ? preferences : check.preferences,
                   &candidate_offsets,
                   same_lookup || local ? &*converted : nullptr)) {
    return false;
  }
  // A timely turn-down adds to withheld so manual selection can lift
  // it later. Check eligibility before recording that decision, not after.
  if (!check.space &&
      check.rerank == PendingZenzLiveCorrection::Rerank::kSubmitted &&
      !RerankEnabled())
    return false;
  const size_t n = check.sentence_segments.size();
  const size_t withheld = check.withheld.size();
  const bool accepted =
      TakeZenzFixUnlessTurnedDown(baseline, *converted, &check);
  if (!ExpiredZenzCheckReason(Clock::GetAbslTime()).empty() ||
      (homophone &&
       (ReviewBudgetMsec() <= 0 || !check.homophone_revision ||
        !ConversionRevision::Current(*check.homophone_revision))) ||
      (fixer.HasReviewWinner() &&
       (Clock::GetAbslTime() >= check.ReviewDeadline() ||
        !CanPersistPersonalization()))) {
    check.sentence_segments.resize(n);
    check.withheld.resize(withheld);
    return false;
  }
  // Keep a timely rejection so a manual selection can lift it on commit.
  if (!accepted) return false;
  if (homophone) {
    auto plan = std::make_shared<engine::CheckedSegmentPlan>();
    plan->dictionary = check.dictionary;
    plan->require_exact_replay = true;
    plan->homophone = engine::CheckedSegmentPlan::Homophone{
        check.key, fixer.FocusWinner(),
        check.space ? check.homophone_revision : std::nullopt};
    if (check.space)
      plan->publish_before =
          std::min(check.ReviewDeadline(), CurrentZenzCheckDeadline());
    preferences.checked_plan = std::move(plan);
  }
  check.replay = std::move(preferences.checked_plan);
  fixer.UseFocusWinner();
  *offsets = std::move(candidate_offsets);
  return true;
}

// One speculative lookup per request. Prefix suggestions use both
// spelling vetoes, full sentences use the ordinary focus path verbatim.
void Session::PrepareZenzLookup(PendingZenzLiveCorrection& check,
                                LookupPurpose purpose,
                                const std::string& baseline, std::string prefix,
                                const std::string& expected) {
  // Even a failed or cancelled lookup supersedes the preceding one.
  check.prepared_lookup.reset();
  if (!check.space || check.generation != zenz_live_generation_ ||
      !CanReuseConversion() || !check.dictionary.Current() ||
      ReviewBudgetMsec() < kReplayReserveMsec)
    return;
  const auto revision = ConversionRevision::Capture();
  if (!revision) return;
  const auto second = absl::ToUnixSeconds(Clock::GetAbslTime());
  auto context = context_->client_context().SerializeAsString();
  std::optional<engine::ConversionForCheck> converted;
#if defined(TITIQ_VERIFY_INSTANCE)
  ZenzDebugOutput(purpose == LookupPurpose::kFocus
                      ? "[zenz] prepared_focus start"
                      : "[zenz] prepared_suggestion start");
#endif
  if (purpose == LookupPurpose::kFocus) {
    converted = CheckFocusPath(baseline, expected, check.preferences);
  } else {
    SurfacePrefixConstraint constraint{
        .prefix = prefix,
        .keep_kanji_words = check.keep_kanji_words,
        .purpose = SurfacePrefixConstraint::Purpose::kCheckSuggestion,
        .reviewed_value = baseline,
        .spelling_check = SurfacePrefixConstraint::SpellingCheck::kBoth};
    SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
    converted = context_->converter().ConvertForCheck(
        context_->composer(), context_->client_context(), check.preferences,
        &constraint, &outcome);
    if (outcome != SurfacePrefixOutcome::kApplied) return;
  }
  if (converted && converted->value == expected)
    check.prepared_lookup.emplace(
        PreparedLookup{purpose,
                       baseline,
                       {*revision, second, std::move(context),
                        std::move(*converted), std::move(prefix)}});
}

std::optional<engine::ConversionForCheck> Session::TakeZenzLookup(
    PendingZenzLiveCorrection& check, LookupPurpose purpose,
    const std::string& baseline, const std::string& prefix) {
  auto prepared = std::exchange(check.prepared_lookup, std::nullopt);
  if (!prepared || prepared->purpose != purpose ||
      prepared->baseline != baseline || prepared->path.prefix != prefix ||
      !check.space || check.generation != zenz_live_generation_ ||
      !RerankEnabled() || !check.dictionary.Current() ||
      !MatchesConversion(prepared->path, check) || ReviewBudgetMsec() <= 0)
    return std::nullopt;
#if defined(TITIQ_VERIFY_INSTANCE)
  ZenzDebugOutput(purpose == LookupPurpose::kFocus
                      ? "[zenz] prepared_focus hit"
                      : "[zenz] prepared_suggestion hit");
#endif
  return std::move(prepared->path.conversion);
}

// Check one prefix without changing the composition or its learning.
void Session::CheckZenzSuggestion(PendingZenzLiveCorrection& check) {
  auto& fixer = *check.verify_fixer;
  if (fixer.boundary_shift() &&
      (!check.HasEmptyLeftContext() || !RerankEnabled() ||
       !HasPlainConversionInput() || check.checked.size() != 1 ||
       !check.dictionary.Current() ||
       ReviewBudgetMsec() < kMinScoreMsec + kReplayReserveMsec ||
       !std::all_of(check.checked.front().begin(), check.checked.front().end(),
                    engine::CheckedSegmentPlan::IsBoundaryWord))) {
    fixer.OnConverted({});
    return;
  }
  if (fixer.checking_compound() &&
      (check.retry_protection || !HasPlainConversionInput())) {
    fixer.OnConverted({});
    return;
  }
  auto constraint = fixer.SuggestionConstraint(check.keep_kanji_words);
  constraint.initial_standalone =
      check.standalone ==
          PendingZenzLiveCorrection::Standalone::kReportedPlainSource &&
      fixer.verifies() == 1 && !fixer.fixes() && !fixer.has_kept_spelling() &&
      !check.retry_protection && !context_->reconverting_selection() &&
      !context_->converter().HasLiveEdits() &&
      !context_->converter().HasLiveChoices();
  check.captured.reset();
  const auto revision =
      !check.user_word_places.empty() && !check.retry_protection &&
              !check.initial_reconversion &&
              check.reading_corrections.empty() &&
              !check.preferences.checked_plan && CanReuseConversion()
          ? ConversionRevision::Capture()
          : std::nullopt;
  const auto second = revision ? absl::ToUnixSeconds(Clock::GetAbslTime()) : 0;
  std::string context =
      revision ? context_->client_context().SerializeAsString() : std::string();
  SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
  std::optional<engine::ConversionForCheck> converted;
  // kBoth runs the identical word check as kWord plus an earlier whole-
  // reading veto (KeepsDictionarySpelling). Only kApplied passes both;
  // a veto or a miss always requires the actual proposal's own lookup.
  using Check = SurfacePrefixConstraint::SpellingCheck;
  if (check.prepared_lookup && !constraint.initial_standalone &&
      !fixer.has_kept_spelling() &&
      (constraint.spelling_check == Check::kBoth ||
       constraint.spelling_check == Check::kWord) &&
      !check.sentence_segments.empty() &&
      check.sentence_segments.back().first == constraint.reviewed_value)
    converted = TakeZenzLookup(check, LookupPurpose::kSuggestion,
                               constraint.reviewed_value, constraint.prefix);
  if (converted) {
    outcome = SurfacePrefixOutcome::kApplied;
  } else {
    // An ineligible first suggestion cannot lend its path to a retry.
    check.prepared_lookup.reset();
    converted = context_->converter().ConvertForCheck(
        context_->composer(), context_->client_context(), check.preferences,
        &constraint, &outcome);
  }
  // This optional proposal must not suppress a comparison that the
  // untouched sentence already qualified for, even on a spelling veto.
  if (fixer.boundary_shift() &&
      (ReviewBudgetMsec() < kMinScoreMsec + kReplayReserveMsec || !converted ||
       outcome != SurfacePrefixOutcome::kApplied ||
       !MatchesBoundaryShift(*fixer.boundary_shift(), check.checked.front(),
                             *converted, check.key, check.mozc_value))) {
    fixer.OnConverted({});
    return;
  }
  if (converted && outcome == SurfacePrefixOutcome::kKeepSpelling) {
    fixer.OnKeptSpelling();
    return;
  }
  ZenzVerifyFixer::ConversionResult result;
  if (converted && outcome == SurfacePrefixOutcome::kApplied) {
    // A prefix alone cannot certify the complete spelling or its reading.
    // Reject the path before recording any changes or offering it for review.
    if (fixer.IsContextualProposal() &&
        (!IsZenzKanjiPair(converted->value) ||
         (fixer.checking_compound() && converted->value != constraint.prefix) ||
         !PlainSingleWordWithReading(*converted, check.key))) {
      fixer.OnConverted(result);
      return;
    }
    // Romanization is never a user rejection.
    if (check.WouldRomanizeJapanese(*converted)) {
      result.kept_word = true;
    } else if (TakeZenzFixUnlessTurnedDown(fixer.sentence(), *converted,
                                           &check)) {
      // A later replay cannot certify an intermediate dictionary path.
      // Keep ordinary corrections, but permanently disallow overriding
      // them if any step (including a rolled-back one) loses eligibility.
      if (check.homophone_lower_mask &&
          !PlainHomophoneWithReading(*converted, check.key))
        check.homophone_lower_mask = 0;
      result.applied = true;
      result.value = converted->value;
      result.protected_ranges = ProtectionForCheck(*converted).ranges;
      if (revision) {
        check.captured.emplace(CapturedConversion{
            *revision, second, std::move(context), std::move(*converted),
            std::move(constraint.prefix)});
      }
      // SaveChoices takes only the alternatives, leaving the selected
      // segments and protected ranges for CheckZenzFix.
      if (!fixer.checking_compound())
        check.SaveChoices(
            std::move(revision ? check.captured->conversion : *converted));
    }
  } else {
    result.kept_word = converted && outcome == SurfacePrefixOutcome::kKeptWord;
  }
  fixer.OnConverted(result);
  // A protected later word stays untouched. A romanization veto must
  // never start a new comparison.
  if (result.kept_word && outcome == SurfacePrefixOutcome::kKeptWord &&
      CanRerankSentence() && check.dictionary.Current() &&
      Clock::GetAbslTime() < check.ReviewDeadline())
    fixer.OfferEarlierCompound();
}

bool Session::AdvanceZenzVerifyCorrection(commands::Command* command) {
  // The paths that end the check return at once: `check` and `fixer` are
  // not used after them (ShowZenzLiveFix() takes a copy of the sentence).
  PendingZenzLiveCorrection& check = *ZenzCheck();
  ZenzVerifyFixer& fixer = *check.verify_fixer;
  if (!check.dictionary.Current()) {
    return FinishZenzCheckWithoutFix(command, "zenz_dictionary_changed");
  }
  while (!fixer.done()) {
    if (fixer.NeedsDigitDraft() && CanStartReview() &&
        !check.sentence_segments.empty()) {
      const auto& [text, parts] = check.sentence_segments.back();
      if (text == fixer.sentence()) {
        fixer.DraftDigits(
            DigitReading(check.key, parts, fixer.NextStep().text));
      }
    }
    const ZenzVerifyFixer::Step step = fixer.NextStep();
    if (step.kind == ZenzVerifyFixer::Step::Kind::kConvert) {
      if (!fixer.boundary_shift() && CanStartReview()) {
        const bool sentence = CanRerankSentence();
        if (((check.space || sentence) && fixer.PreferCheckedAlternative()) ||
            (fixer.verifies() == 1 && sentence && fixer.PreferDistantPair()))
          break;
        if (SubmitNearbySpellings()) return OutputPendingZenzCheck(command);
      }
      if (fixer.has_kept_spelling()) {
        const auto reason = ExpiredZenzCheckReason(Clock::GetAbslTime());
        if (!reason.empty()) return FinishZenzCheckWithoutFix(command, reason);
      }
      CheckZenzSuggestion(check);
      continue;
    }
    if (step.kind != ZenzVerifyFixer::Step::Kind::kVerify) {
      break;
    }

    // A new verification also ends the previous suggestion's lifetime.
    check.prepared_lookup.reset();
    // Finish an already available answer above, but do not request a
    // further verification if that same check has used up its budget.
    if (const auto reason = ExpiredZenzCheckReason(Clock::GetAbslTime());
        !reason.empty()) {
      return FinishZenzCheckWithoutFix(command, reason);
    }
    const config::Config& config = context_->GetConfig();
    ZenzLiveRequest request;
    request.generation = check.generation;
    request.branch = check.branch;
    request.key = check.key;
    request.prompt = check.prompt;
    request.pipe_name = config.zenz_live_correction_pipe_name();
    // The check may take as long as its answer is waited for.
    request.timeout_msec = check.WaitMsec();
    if (fixer.boundary_shift()) {
      const auto remaining = ReviewBudgetMsec() - kReplayReserveMsec;
      if (!RerankEnabled() || remaining < kMinScoreMsec)
        return FinishZenzCheckWithoutFix(command, "zenz_verify_mozc_stands");
      request.timeout_msec = remaining;
    }
    request.verify = true;
    // The scorer reports availability only in its first reply.
    // Isolate only a short initial candidate with no left context. Longer
    // checks need the ordinary cache for the remaining verification steps.
    if (fixer.verifies() == 0 && RerankEnabled()) {
      request.preload = check.space ? ZenzLiveRequest::Preload::kSpace
                                    : ZenzLiveRequest::Preload::kLive;
      request.stable_prefix =
          check.space && check.context_class == "empty" &&
          Util::CharsLen(step.text) <= kZenzConfidenceShortKeyChars;
    }
    request.verify_target = step.text;
    if (!check.homophones.empty() && !fixer.verifies()) {
      if (step.text == check.mozc_value && CanCompareHomophones() &&
          ReviewBudgetMsec() >= kMinScoreMsec + kReplayReserveMsec &&
          std::all_of(check.homophones.begin(), check.homophones.end(),
                      AllowedZenzText))
        request.homophones = check.homophones;
      else
        check.homophones.clear();
    }
    if (!AllowedZenzVerification(fixer, fixer.sentence(),
                                 request.verify_target)) {
      return FinishZenzCheckWithoutFix(command, "zenz_verify_value_privacy");
    }
    // Warm the scorer and dictionary. Every correction, including a hit,
    // still goes through CheckZenzSuggestion and its own verification.
    std::optional<ZenzVerifyFixer::WordLookup> lookup;
    if (!fixer.boundary_shift() && check.branch.batch_verify &&
        check.checked.size() >= 2 && check.dictionary.Current() &&
        CanStartReview() && Clock::GetAbslTime() < check.ReviewDeadline()) {
      const auto& before = check.checked[check.checked.size() - 2];
      const auto& after = check.checked.back();
      if (EligiblePath(after, check.key, fixer.sentence()) &&
          KeepsSelectedNames(before, after) &&
          KeepsSelectedNames(after, before)) {
        const bool same_readings = std::equal(
            before.begin(), before.end(), after.begin(), after.end(),
            [](const auto& a, const auto& b) { return a.key == b.key; });
        auto alternative = fixer.VerifyAlternative(same_readings);
        if (!alternative.empty()) {
          if (AllowedZenzVerification(fixer, fixer.sentence(), alternative)) {
            if (alternative.starts_with(fixer.prefix())) {
              const auto prefix = Util::Utf8SubString(
                  alternative, 0, Util::CharsLen(fixer.prefix()) + 1);
              lookup.emplace(ZenzVerifyFixer::WordLookup{std::string(prefix),
                                                         alternative});
            }
            request.verify_alternative = std::move(alternative);
          }
        } else if (check.space) {
          lookup = fixer.NextWordLookup(same_readings);
          if (lookup &&
              !AllowedZenzVerification(fixer, fixer.sentence(), lookup->value))
            lookup.reset();
        }
      }
    }
    ZenzDebugOutput(
        absl::StrCat("[zenz] verify submit generation=", check.generation,
                     " space=", ZenzBool(check.space)));
    EnsureZenzLiveCorrector()->Submit(std::move(request));
    if (lookup)
      PrepareZenzLookup(check, LookupPurpose::kSuggestion, fixer.sentence(),
                        std::move(lookup->prefix), lookup->value);
    return OutputPendingZenzCheck(command);
  }

  if (check.prepared_lookup &&
      check.prepared_lookup->purpose == LookupPurpose::kSuggestion)
    check.prepared_lookup.reset();
  ZenzDebugOutput(absl::StrCat(
      "[zenz] verify done stop=", static_cast<int>(fixer.stop()),
      " verifies=", fixer.verifies(), " fixes=", fixer.fixes(),
      " generation=", check.generation, " ",
      ZenzRedactedTextStats("value", fixer.sentence())));
  const bool changed = fixer.sentence() != check.mozc_value;
  std::vector<size_t> reading_correction_offsets;
  std::optional<std::string> failed =
      changed
          ? CheckZenzFix(fixer.sentence(), fixer.prefix(), check.preferences,
                         &reading_correction_offsets, ReusableSuggestion(check))
          : std::nullopt;
  bool fixed = changed && !failed.has_value();
  if (!fixer.boundary_shift() && !check.initial_reconversion &&
      check.withheld.empty() && IsZenzAllowedForInput() &&
      ExpiredZenzCheckReason(Clock::GetAbslTime()).empty()) {
    const std::string baseline = fixed ? fixer.sentence() : check.mozc_value;
    // Consume the decision once, even if a later review resumes here.
    const uint8_t index = std::exchange(check.homophone_index, 0);
    const bool homophone =
        index && !failed && CanCompareHomophones() &&
        fixer.OfferScoredHomophone(std::move(check.homophones), index,
                                   check.homophone_lower_mask);
    if (!homophone && (SubmitFocusCandidate(baseline) ||
                       SubmitRerank(baseline) || SubmitNamedWindow(baseline)))
      return OutputPendingZenzCheck(command);
    if (fixer.HasReviewWinner() && fixer.FocusChanges().empty() &&
        fixer.FocusWinner() == check.mozc_value &&
        (fixer.stop() == ZenzVerifyFixer::Stop::kLocalComparison
             ? ReviewAllowed()
             : CanRerankSentence()) &&
        Clock::GetAbslTime() < check.ReviewDeadline()) {
      // Keep the untouched dictionary result. No edit to reject or learn.
      fixed = false;
      failed.reset();
    } else if (!fixer.FocusWinner().empty() &&
               fixer.FocusWinner() != check.mozc_value &&
               ValidateFocusCandidate(baseline, &reading_correction_offsets,
                                      homophone)) {
      if (fixer.HasReviewWinner()) {
        ZenzDebugOutput("[zenz] context_review accepted");
      }
      failed.reset();
      fixed = true;
    } else if (fixer.HasReviewWinner()) {
      ZenzDebugOutput(Clock::GetAbslTime() >= check.ReviewDeadline()
                          ? "[zenz] context_review timeout stage=validation"
                          : "[zenz] context_review rejected");
    }
  }
  // The fixes passed over because the user turned them down.
  zenz_rejection_withheld_ = std::move(check.withheld);
  check.withheld.clear();
  const bool turned_down = !fixed && !zenz_rejection_withheld_.empty();
  std::string stop_reason = turned_down          ? "zenz_verify_turned_down"
                            : failed.has_value() ? *failed
                                                 : "zenz_verify_mozc_stands";
#if defined(TITIQ_VERIFY_INSTANCE)
  // A failed transport and an agreeing scorer both leave the same text.
  // Only a real answer satisfies the checkers' zenz_settled assertion.
  if (fixer.verifies() == 0 || fixer.stop() == ZenzVerifyFixer::Stop::kFailed) {
    stop_reason = "zenz_verify_failed";
  }
#endif
  if (failed.has_value()) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] fix not taken reason=", *failed, " ",
        ZenzRedactedTextStats("value", fixer.sentence()), " ",
        ZenzRedactedTextStats("mozc_value", check.mozc_value)));
  }
  if (!check.dictionary.Current()) {
    return FinishZenzCheckWithoutFix(command, "zenz_dictionary_changed");
  }
  if (!fixed) {
    return FinishZenzCheckWithoutFix(command, stop_reason);
  }
  if (fixer.boundary_shift()) {
    if (check.checked.size() != 2 || !RerankEnabled() ||
        !HasPlainConversionInput() ||
        !EligiblePath(check.checked.back(), check.key, fixer.sentence()) ||
        Clock::GetAbslTime() >= CurrentZenzCheckDeadline())
      return FinishZenzCheckWithoutFix(command, "zenz_verify_mozc_stands");
    auto plan =
        std::make_shared<engine::CheckedSegmentPlan>(engine::CheckedSegmentPlan{
            std::move(check.checked.back()), {}, true, check.dictionary});
    plan->replay = SegmentReplay::kBoundaryShift;
    if (check.space) plan->publish_before = CurrentZenzCheckDeadline();
    check.replay = std::move(plan);
  }
  if (check.space) {
    return FinishZenzVerifyOnSpace(
        command, fixer.boundary_shift() ? fixer.sentence() : fixer.prefix(),
        "zenz_verify_space_fixed");
  }
  return ShowZenzLiveFix(fixer.sentence(),
                         std::move(reading_correction_offsets), command);
}

std::optional<std::string> Session::CheckZenzFix(
    absl::string_view fixed, absl::string_view prefix,
    const engine::ConversionPreferences& preferences,
    std::vector<size_t>* reading_correction_offsets,
    const engine::ConversionForCheck* replay) const {
  reading_correction_offsets->clear();
  const PendingZenzLiveCorrection& check = *ZenzCheck();
  const ZenzTextPrivacyDecision key_privacy =
      EvaluateZenzLiveKeyPrivacy(check.key, kMaxZenzVerifyKeyChars);
  if (!key_privacy.allow) {
    return absl::StrCat("key_privacy_", key_privacy.reason);
  }
  // Every word of the user's that Mozc's text has stays, in its place: the
  // conversion that made the fix has it at the same place in the reading,
  // not merely its characters somewhere in the text.  Mozc's places are
  // those of the conversion the check started from (the text shown), so
  // only the fix is converted here.
  if (!check.user_word_places.empty()) {
    if (!check.verify_fixer.has_value()) {
      return "zenz_verify_user_word_changed";
    }
    SurfacePrefixConstraint constraint;
    constraint.prefix = std::string(prefix);
    constraint.keep_kanji_words = check.keep_kanji_words;
    SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
    const std::optional<engine::ConversionForCheck> fix =
        replay || constraint.prefix.empty()
            ? std::nullopt
            : context_->converter().ConvertForCheck(
                  context_->composer(), context_->client_context(), preferences,
                  &constraint, &outcome);
    if (!replay && fix && outcome == SurfacePrefixOutcome::kApplied)
      replay = &*fix;
    if (!replay || replay->value != fixed)
      return "zenz_verify_user_word_changed";
    const auto kept = ProtectionForCheck(*replay).words;
    for (const auto& word : check.user_word_places) {
      if (word.first.has_value() &&
          std::find(kept.begin(), kept.end(), word) == kept.end()) {
        return "zenz_verify_user_word_changed";
      }
    }
  }
  // Every typing/spelling correction shown keeps its surface in place.
  if (!check.reading_corrections.empty()) {
    std::optional<std::vector<size_t>> located =
        LocateReadingCorrections(check.mozc_value, fixed,
                                 check.reading_corrections);
    commands::Preedit corrected_preedit;
    if (!located.has_value() ||
        !BuildPreeditWithReadingCorrections(
            check.key, fixed,
            check.reading_corrections, *located,
            commands::Preedit::Segment::HIGHLIGHT, &corrected_preedit)) {
      return "reading_correction_not_preserved";
    }
    *reading_correction_offsets = std::move(*located);
  }
  // Zenz may correct ordinary Japanese, but it must not turn a
  // CANDIDATE_ONLY spelling into an automatic English commit.
  const auto* rule = CandidateOnlyEnglishRule(*context_, context_->composer());
  if (rule != nullptr && rule->preferred() == fixed) {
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
      " ", ZenzRedactedTextStats("old_mozc_value", ZenzCheck()->mozc_value),
      " context_class=", ZenzCheck()->context_class));

  const PendingZenzLiveCorrection& check = *ZenzCheck();
  const absl::string_view symbol_style_source =
      check.symbol_style_source.empty() ? check.key : check.symbol_style_source;
  ZenzLiveShown shown;
  shown.key = check.key;
  shown.display_key = ZenzOutputValidator::RestoreUserVisibleSymbolStyle(
      symbol_style_source, check.mozc_value, check.key);
  shown.value = zenz_value;
  shown.replay = check.replay;
  shown.mozc.value = check.mozc_value;
  // The words of Zenz's text, from the conversion that made it.
  const std::vector<engine::ZenzSegment>* zenz_segments = nullptr;
  if (!check.sentence_segments.empty()) {
    for (const auto& [sentence, segments] : check.sentence_segments) {
      if (sentence == zenz_value) {
        shown.mozc.changes = engine::ZenzPlacedChangesBetween(
            check.sentence_segments.front().second, segments);
        zenz_segments = &segments;
        break;
      }
    }
  }
  shown.reading_corrections = check.reading_corrections;
  shown.reading_correction_offsets = std::move(reading_correction_offsets);

  // Preserve previously proven reading/value boundaries across Zenz rounds.
  // A newly computed Mozc result is allowed to extend this prefix, but its
  // current segmentation must not coarsen an unchanged old boundary.
  if (pending_live_conversion_presentation_.has_value()) {
    shown.stable_spans = MergeStablePresentationSpans(
        zenz_value, pending_live_conversion_presentation_->stable_spans);
  } else {
    shown.stable_spans = BuildStablePresentationSpans(zenz_value);
  }
  // Zenz's words where they differ from Mozc's are proven by the conversion
  // that made Zenz's text: they stay shown while a longer reading is checked
  // (肩が + こ shows 肩がこ, not かたがこ).
  if (zenz_segments != nullptr) {
    std::vector<StablePresentationSpan> spans =
        StablePresentationSpansOf(*zenz_segments, zenz_value);
    if (spans.size() > 0 &&
        SpansValueLength(spans) > SpansValueLength(shown.stable_spans)) {
      shown.stable_spans = std::move(spans);
    }
  }
  // The check is answered: the fix takes its place, and the check goes with
  // its prompt and the segments `check` and zenz_segments pointed into. Its
  // generation is not advanced, as no request of it is still out (#338).
  if (shown.replay && shown.replay->ChecksPublication() &&
      ((shown.replay->homophone && !CanCompareHomophones()) ||
       !shown.replay->dictionary.Current() ||
       Clock::GetAbslTime() >= CurrentZenzCheckDeadline()))
    return FinishZenzCheckWithoutFix(command, "zenz_verify_mozc_stands");
  zenz_live_ = std::move(shown);
  zenz_fix_put_aside_.clear();
  pending_live_conversion_presentation_.reset();

  held_live_conversion_display_.reset();
  return OutputShownLiveConversion(command);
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
  live_conversion::RemainingText rest{current_key, raw_preedit, value};
  for (const engine::ZenzSegment& segment : segments) {
    // The reading as typed: only where it is the segment's reading itself
    // (not a corrected reading, nor romaji not yet made kana).
    if (!rest.Consume(segment.key, segment.key, segment.value)) {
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
  }
  return spans;
}

commands::Preedit Session::BuildZenzLivePreedit() const {
  commands::Preedit preedit;
  const ZenzLiveShown& fix = *VisibleZenzFix();
  const absl::string_view display_key =
      fix.display_key.empty() ? fix.key : fix.display_key;

  // Corrections describe the accepted result, not a reconstructed choice
  // in the underlying converter.
  const bool split_at_corrections =
      !fix.reading_corrections.empty() &&
      BuildPreeditWithReadingCorrections(
          fix.key, fix.value, fix.reading_corrections,
          fix.reading_correction_offsets,
          commands::Preedit::Segment::HIGHLIGHT, &preedit);
  if (!split_at_corrections) {
    AddPreeditSegment(display_key, fix.value,
                      commands::Preedit::Segment::HIGHLIGHT, &preedit);
  }
  MarkPendingRomanTailOnPreedit(context_->composer(), &preedit, /*live=*/true);
  preedit.set_cursor(Util::CharsLen(fix.value));
  return preedit;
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

void Session::EndZenzFixTakenIfOver() {
  // With another text it ends for good, also when the user chooses the same
  // again.
  if (zenz_fix_taken_ &&
      (context_->state() != ImeContext::CONVERSION || live_conversion_active_ ||
       !context_->GetConfig().use_zenz_live_correction() ||
       zenz_fix_taken_->protected_input != input_blocks_persistence_ ||
       SelectedConversionText() != zenz_fix_taken_->shown)) {
    zenz_fix_taken_.reset();
  }
}

void Session::NoteZenzFixPutAside() {
  NoteZenzRevertedChanges(zenz_fix_put_aside_);
  zenz_fix_put_aside_.clear();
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
  return !context_->converter().IsCandidateListVisible() &&
         IsTextOfZenzSpaceFix();
}

bool Session::RevertZenzSpaceFix(commands::Command* command) {
  ZenzSpaceFix fix = std::move(*zenz_space_fix_);
  zenz_space_fix_.reset();
  zenz_fix_taken_.reset();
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
      (VisibleZenzFix() != nullptr || IsZenzSpaceFixShown())) {
    // The fix came while the key waited for the check: the user has not
    // seen it, and it is shown as it is, not brought back.
    ZenzDebugOutput("[zenz] revert skipped: the fix was not seen");
    return DoNothing(command);
  }
  if (VisibleZenzFix() != nullptr) {
    return RevertZenzLiveCorrectionToNormalConversion(command);
  }
  if (IsZenzSpaceFixShown()) {
    return RevertZenzSpaceFix(command);
  }
  return DoNothing(command);
}

bool Session::RevertZenzLiveCorrectionToNormalConversion(
    commands::Command* command) {
  const ZenzLiveShown* const fix = VisibleZenzFix();
  if (fix == nullptr) {
    return false;
  }

  ZenzDebugOutput(absl::StrCat(
      "[zenz] revert zenz correction to mozc normal conversion ",
      ZenzRedactedTextStats("key", fix->key),
      " ", ZenzRedactedTextStats("zenz_value", fix->value),
      " ", ZenzRedactedTextStats("mozc_value", fix->mozc.value)));

  const commands::Preedit live_preedit = live_conversion_preedit_output_;
  const std::string live_value = live_conversion_value_;

  NoteZenzRevertedChanges(fix->mozc.changes);
  // Committed as it is, Mozc's text turns Zenz's changes down.
  if (CanReadZenzMemory()) {
    zenz_rejection_reverted_ = fix->mozc;
  }

  // Reverting the Zenz presentation does not inherently terminate live
  // composition: the live Mozc snapshot is kept.
  const bool keep_live_conversion =
      context_->use_live_conversion() &&
      live_conversion_active_;
  if (keep_live_conversion) {
    // Cancel stale asynchronous results but retain live Mozc key/value/preedit
    // and the converter's existing segments for continued input or Backspace.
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

// Reconstruct the visible conversion only when there is a user's choice
// to learn. The prefix constraint excludes automatic fixes from learning.
bool Session::PrepareLiveChoiceForLearning(absl::string_view shown) {
  return context_->converter().HasLiveChoices() &&
         (VisibleZenzFix() == nullptr ||
          PromoteVisibleZenzFixToConversion()) &&
         SelectedConversionText() == shown;
}

bool Session::CommitDisplayedCorrection(commands::Command* command) {
  std::string reading;
  std::string value;
  if (auto shown = TakeLiveTextUntilRedraw()) {
    reading = std::move(shown->reading);
    value = std::move(shown->value);
  } else {
    const ZenzLiveShown* const fix = VisibleZenzFix();
    if (fix == nullptr) {
      return false;
    }
    if (PrepareLiveChoiceForLearning(fix->value)) {
      return CommitNotTriggeringZeroQuerySuggest(command);
    }
    reading = fix->key;
    value = fix->value;
  }

  // The converter may not be able to write this text, so Undo cannot always
  // restore it as a conversion. The reading can be edited in any case.
  ClearLiveConversionState();
  CommitStringDirectly(reading, value, command, DirectCommitUndo::kReading);
  return true;
}

// Let the input table finish a syllable (n. -> ん。) or consume it (z/ -> ・).
std::string Session::LiveText::WithPunctuation(
    const composer::Composer& before, const composer::Composer& after,
    bool reading_unchanged) const {
  const std::string submitted = after.GetStringForSubmission();
  if (value.empty()) {
    return submitted;
  }
  // The converter already resolved the reading. Only raw input or a
  // change to the reading itself can require replacing its final letters.
  const size_t pending_roman = before.GetPendingRomanInputLength();
  if ((held || !reading_unchanged) && pending_roman > 0 &&
      pending_roman <= before.GetLength()) {
    const size_t start = before.GetLength() - pending_roman;
    const std::string display = before.GetStringForPreedit();
    const auto prefix = Util::Utf8SubString(display, 0, start);
    const auto tail = Util::Utf8SubString(display, start);
    if (absl::StartsWith(submitted, prefix) && !tail.empty()) {
      absl::string_view stem = value;
      const std::string raw = before.GetRawSubString(start, pending_roman);
      if (absl::ConsumeSuffix(&stem, tail) ||
          (!raw.empty() && absl::ConsumeSuffix(&stem, raw))) {
        return absl::StrCat(stem,
                            absl::string_view(submitted).substr(prefix.size()));
      }
    }
  }
  return absl::StrCat(value,
                      Util::Utf8SubString(submitted, after.GetLength() - 1));
}

// Commit before cancelling the conversion. After a deletion or during a
// check, the display includes kana beyond the reusable conversion prefix.
// Only the display is the complete text, whether or not the user chose a word.
bool Session::MaybeCommitLivePunctuation(commands::Command* command) {
  if ((!live_conversion_active_ && !live_text_until_redraw_) ||
      !context_->GetConfig().use_direct_commit()) {
    return false;
  }
  const auto& key = command->input().key();
  composer::Composer after = context_->composer();
  after.InsertCharacterKeyEvent(key);
  if (!CanDirectCommitAfterPunctuation(key, after)) {
    return false;
  }

  const auto dropped = TakeLiveTextUntilRedraw();
  if (!live_conversion_active_ && !dropped) {
    return false;
  }
  const LiveText shown = dropped ? *dropped : ShownLiveConversionText();
  const std::string after_key = after.GetQueryForConversion();
  absl::string_view stem;
  // The converter still contains the old reading. Never learn a
  // replaced suffix or a conversion that was not on screen.
  const bool reading_unchanged =
      Util::SplitLastChar32(after_key, &stem, nullptr) && stem == shown.reading;
  uint64_t learning = 0;
  if (!dropped && reading_unchanged &&
      PrepareLiveChoiceForLearning(shown.value)) {
    if (context_->mutable_converter()->Commit(context_->composer(),
                                              command->input().context()) ==
        EngineConverterInterface::ConversionCommit::kCommitted) {
      learning = context_->mutable_converter()->TakeLearningUndoId();
    }
  }
  const std::string value =
      shown.WithPunctuation(context_->composer(), after, reading_unchanged);
  ClearPendingRerankedPreeditCommitAfterConvertCancel();
  ClearLiveConversionState();
  CommitDirectlyHoldingLearning(after_key, value, learning, command);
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

std::optional<uint64_t>
Session::CommitPendingRerankedPreeditAfterConvertCancelForDirectCommit(
    const composer::Composer& composer, const commands::Context& context) {
  if (!pending_reranked_preedit_commit_after_convert_cancel_) {
    return std::nullopt;
  }

  if (!ShouldMarkPreeditCommitAsRerankedAfterConvertCancel(composer)) {
    ClearPendingRerankedPreeditCommitAfterConvertCancel();
    return std::nullopt;
  }

  const std::vector<std::string> segment_keys =
      pending_reranked_preedit_commit_segment_keys_;
  context_->mutable_converter()->CommitPreedit(
      composer, context, true, segment_keys);
  const uint64_t learning =
      context_->mutable_converter()->TakeLearningUndoId();
  ClearPendingRerankedPreeditCommitAfterConvertCancel();
  return learning;
}

void Session::RefreshClientContextAfterCommitForNextInput(
    commands::Command& command) {
  // The physical key initiating the next composition may carry the document
  // context from before the result committed on this same keypress.
  if (command.input().has_context()) {
    *context_->mutable_client_context() = command.input().context();
  } else {
    context_->mutable_client_context()->Clear();
  }

  commands::Context* next_context = context_->mutable_client_context();
  if (command.output().has_result()) {
    const bool leaving_private_edit =
        !private_input_field_ && input_blocks_persistence_;
    // The old edit may have stricter limits than the newly declared field.
    // Never copy its effective commit bit into the new word.
    if (private_input_field_) {
      next_context->set_is_private_input(true);
    } else {
      next_context->clear_is_private_input();
      if (leaving_private_edit) {
        commands::BreakPrivateHistoryLink(*next_context);
      }
    }
    // Only this transition starts over with the current key. A partial
    // commit can also return a preedit, but its remaining text is older.
    command.mutable_output()->set_replay_key_after_commit(true);
    const std::string& committed = command.output().result().value();
    if (!leaving_private_edit && !committed.empty() &&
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

bool Session::TryCandidateShortcut(commands::Command* command) {
  // A virtual keyboard uses the key code for its own input table. On a
  // physical keyboard, normalize Caps Lock for ASDFGHJKL (b/5655743).
  if (context_->GetRequest().special_romanji_table() !=
      commands::Request::DEFAULT_TABLE) {
    return false;
  }
  commands::KeyEvent normalized;
  KeyEventUtil::NormalizeModifiers(command->input().key(), &normalized);
  if (!context_->mutable_converter()->CandidateMoveToShortcut(
          static_cast<char>(normalized.key_code()))) {
    return false;
  }
  ClearPendingRerankedPreeditCommitAfterConvertCancel();
  Output(command);
  return true;
}

void Session::ReturnToReading(const absl::string_view reading,
                              ImeContext* context) {
  if (context->state() != ImeContext::CONVERSION) {
    return;
  }
  SetSessionState(ImeContext::COMPOSITION, context);
  if (context->converter().IsActive()) {
    context->mutable_converter()->CancelForLiveEditing();
  }
  // A final n that was committed as ん stays ん: a vowel typed next does not
  // take it, as in ResumeConversionForTyping. One shown as n is still open.
  if (!reading.ends_with("ん") && !reading.ends_with("ン")) {
    return;
  }
  if (auto resolved = ResolveLoneTrailingN(context->composer(),
                                           /*after_conversion=*/true)) {
    *context->mutable_composer() = std::move(*resolved);
  }
}

void Session::ResumeConversionForTyping() {
  TakeConversionAsLiveText();
  // Explicit conversion has already ended the syllable. Preserve ん before
  // a new vowel without adding an extra keystroke to the raw input.
  if (auto resolved = ResolveLoneTrailingN(context_->composer(),
                                           /*after_conversion=*/true)) {
    live_conversion_preedit_ = resolved->GetStringForPreedit();
    *context_->mutable_composer() = std::move(*resolved);
  }
}

void Session::InsertKeyAndClearUndo(const commands::KeyEvent& key) {
  context_->mutable_composer()->InsertCharacterKeyEvent(key);
  ClearUndoForCompositionEdit();
}

bool Session::InsertAndCommitDirectly(commands::Command* command) {
  ClearPendingRerankedPreeditCommitAfterConvertCancel();
  InsertKeyAndClearUndo(command->input().key());
  CommitCompositionDirectly(command);
  return true;
}

bool Session::InsertCharacter(commands::Command* command) {
  if (!command->input().has_key()) {
    LOG(ERROR) << "No key event for input type: " << command->input().type();
    return false;
  }

  const commands::KeyEvent& key = command->input().key();

  if (key.input_style() == commands::KeyEvent::DIRECT_INPUT &&
      context_->state() == ImeContext::PRECOMPOSITION) {
    // Echo plain ASCII. A space can come from a remapped key such as
    // Shift+Henkan, so InsertSpaceHalfWidth handles its echo (b/5872031).
    if (key.key_string().size() == 1 && key.key_code() == key.key_string()[0] &&
        key.key_code() != ' ') {
      return EchoBackAndClearUndoContext(command);
    }
    return InsertAndCommitDirectly(command);
  }

  command->mutable_output()->set_consumed(true);

  if (!live_conversion_active_ && context_->state() == ImeContext::CONVERSION) {
    // Only an explicit list takes shortcuts. If the row is absent, the
    // same key is ordinary input, including when live editing can resume.
    if (TryCandidateShortcut(command)) {
      return true;
    }
    if (CanContinueConversion(command->input())) {
      ResumeConversionForTyping();
    }
  }

  if (live_conversion_active_ &&
      ShouldCommitLiveConversionBeforeShiftAsciiInput(
          context_->GetConfig(), context_->composer(), key)) {
    if (!Commit(command)) return false;
    RefreshClientContextAfterCommitForNextInput(*command);
    InsertKeyAndClearUndo(key);
    SetSessionState(ImeContext::COMPOSITION, context_.get());
    OutputComposition(command);
    return true;
  }

  if (MaybeCommitLivePunctuation(command)) {
    return true;
  }

  return InsertReadingCharacter(command);
}

bool Session::InsertReadingCharacter(commands::Command* command) {
  const commands::KeyEvent& key = command->input().key();
  auto held_suggestion = SuggestionsToHoldForKey(key);
  const bool was_live_conversion = live_conversion_active_;
  PrepareReadingEdit(ReadingEdit::kInsert);

  // A conversion still active here could not resume editing. An ASCII
  // composition can also request a commit at the space between words.
  const bool commit_before_insert =
      context_->state() == ImeContext::CONVERSION ||
      (context_->state() == ImeContext::COMPOSITION &&
       context_->GetRequest().space_on_alphanumeric() ==
           commands::Request::SPACE_OR_CONVERT_COMMITTING_COMPOSITION &&
       context_->composer().GetQueryForConversion().ends_with(' '));
  bool committed_here = false;
  if (commit_before_insert) {
    const uint64_t previous_undo =
        HasUndoContext() ? undo_contexts_.back().id : 0;
    if (!CommitNotTriggeringZeroQuerySuggest(command)) return false;
    if (command->output().has_result() &&
        context_->state() == ImeContext::COMPOSITION &&
        !context_->composer().Empty()) {
      // Continue this protected reading. The prefix already owns this
      // key's only result. Do not replay the key or start a second commit.
      commands::Result prefix;
      prefix.Swap(command->mutable_output()->mutable_result());
      command->clear_output();
      command->mutable_output()->set_consumed(true);
      InsertKeyAndClearUndo(key);
      Suggest(command->input());
      Output(command);
      prefix.Swap(command->mutable_output()->mutable_result());
      *context_->mutable_output() = command->output();
      return true;
    }
    RefreshClientContextAfterCommitForNextInput(*command);
    if (key.input_style() == commands::KeyEvent::DIRECT_INPUT) {
      return InsertAndCommitDirectly(command);
    }
    committed_here =
        HasUndoContext() && undo_contexts_.back().id != previous_undo;
  }

  // Only punctuation outside live conversion can learn the original reading.
  std::optional<composer::Composer> before_punctuation;
  if (!was_live_conversion && context_->GetConfig().use_direct_commit()) {
    before_punctuation.emplace(context_->composer());
  }
  InsertKeyAndClearUndo(key);

  if (!was_live_conversion && context_->composer().GetLength() == 1) {
    // A new composition cannot reuse a previous conversion's stable prefix.
    ClearLiveConversionText();
  }

  if (before_punctuation &&
      CanDirectCommitAfterPunctuation(key, context_->composer())) {
    // Insertion moved this key's commit learning out of text Undo; the
    // punctuation takes it over, and never an earlier commit's.
    CommitReadingWithPunctuation(
        *before_punctuation,
        committed_here ? std::exchange(learning_outside_undo_, 0) : 0, command);
    return true;
  }

  ClearPendingRerankedPreeditCommitAfterConvertCancel();

  if (context_->composer().ShouldCommit()) {
    CommitCompositionDirectly(command);
    return true;
  }
  size_t length_to_commit = 0;
  if (context_->composer().ShouldCommitHead(&length_to_commit)) {
    return CommitHead(length_to_commit, command);
  }

  SetSessionState(ImeContext::COMPOSITION, context_.get());
  if (CanStartAutoConversion(key)) {
    return Convert(command);
  }

  OutputEditedReading(command, ReadingEdit::kInsert,
                      held_suggestion ? &*held_suggestion : nullptr);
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
  // Candidate rows may have changed even with identical settings. A key
  // that once selected a row can now trigger a commit before insertion.
  // Reject that transition before recording undo or updating history.
  if (command->input().has_expected_replay_settings()) {
    command->mutable_output()->set_error_code(commands::Output::SESSION_FAILURE);
    return false;
  }
  if (!(context_->state() &
        (ImeContext::COMPOSITION | ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);

  const auto& composer = context_->composer();
  if (context_->state() == ImeContext::COMPOSITION &&
      composer.editing_selection() &&
      composer.GetStringForPreedit() == composer.source_text()) {
    // Accepting the untouched selection is not a new dictionary choice.
    CommitSourceTextDirectly(command);
    return true;
  }

  if (context_->state() == ImeContext::COMPOSITION) {
    auto before = std::make_unique<ImeContext>(*context_);
    const bool mark_preedit_as_reranked =
        ShouldMarkPreeditCommitAsRerankedAfterConvertCancel();
    std::vector<std::string> segment_keys;
    if (mark_preedit_as_reranked) {
      segment_keys = pending_reranked_preedit_commit_segment_keys_;
    }
    ClearPendingRerankedPreeditCommitAfterConvertCancel();
    auto* converter = context_->mutable_converter();
    converter->CommitPreedit(context_->composer(), command->input().context(),
                             mark_preedit_as_reranked, segment_keys);
    PushUndoContext(std::move(before), converter->TakeLearningUndoId());
  } else {  // ImeContext::CONVERSION
    if (const auto row = context_->converter().SelectedPartialPredictionId()) {
      if (SubmitSuggestion(command, context_.get(), row)) return true;
      Output(command);
      return false;
    }
    using Commit = EngineConverterInterface::ConversionCommit;
    auto before = std::make_unique<ImeContext>(*context_);
    KeepZenzCommitSegments();
    const auto result = context_->mutable_converter()->Commit(
        context_->composer(), command->input().context());
    if (result == Commit::kRejected) {
      zenz_commit_segments_.clear();
      Output(command);
      return false;
    }
    if (result == Commit::kCommitted) {
      PushUndoContext(std::move(before),
                      context_->mutable_converter()->TakeLearningUndoId());
    }
    ClearPendingRerankedPreeditCommitAfterConvertCancel();
  }

  FinishCommit(command, CommitScope::kAll, trigger_zero_query_suggest);
  ClearLiveConversionState();
  return true;
}

// The caller chooses the text and learning target before the composition
// changes. Converter commits save the result for Undo. A direct commit saves
// its own only if Undo restores its reading (CommitStringDirectly).
bool Session::FinishCommit(commands::Command* command, CommitScope scope,
                           bool trigger_zero_query_suggest) {
  if (scope == CommitScope::kPrefix && context_->converter().IsActive()) {
    NoteZenzFixPutAside();
  } else {
    // The text typed in the same operation can be converted at once.
    zenz_fix_put_aside_.clear();
    SetSessionState(ImeContext::PRECOMPOSITION, context_.get());
    if (trigger_zero_query_suggest) {
      Suggest(command->input());
    }
  }
  Output(command);
  if (scope != CommitScope::kDirect) {
    *context_->mutable_output() = command->output();
  }
  return true;
}

void Session::SettleZenzCheck(commands::Command* shown,
                              const absl::Time latest) {
  if (ZenzCheck() == nullptr) {
    return;
  }
  const bool space = ZenzCheck()->space;
  if (!space) {
    ZenzCheck()->rerank = PendingZenzLiveCorrection::Rerank::kClosed;
  }
  // A forcing key never waits past the existing display/request limit.
  const absl::Time deadline =
      std::min(ToZenzWorkerDeadline(CurrentZenzCheckDeadline()), latest);
  ZenzDebugOutput("[zenz] the operation waits for the check");
  commands::Command scratch;
  commands::Command* const output = shown != nullptr ? shown : &scratch;
  while (ZenzCheck() != nullptr) {
    // Advance cancels a closed comparison and finishes with the checked
    // sentence. Never wait for it, including when its reply is already queued.
    if (space || !ZenzCheck()->verify_fixer ||
        (!ZenzCheck()->Comparing() &&
         !ZenzCheck()->verify_fixer->boundary_shift())) {
      WaitForZenzCheckAnswer(deadline);
    }
    output->clear_output();
    if (!space && !ZenzCheck()->verify_fixer && absl::Now() >= deadline) {
      // This forcing operation is out of time and nothing was sent yet.
      // A normal first callback can start an unheld live request later; a
      // key about to finish the edit must not launch work just to cancel it.
      FinishZenzCheckWithoutFix(output, "zenz_hold_timeout_on_commit");
      break;
    }
    AdvancePendingZenzLiveCorrection(output);
    if (ZenzCheck() != nullptr && absl::Now() >= deadline) {
      ZenzDebugOutput("[zenz] waited too long: Mozc's text");
      output->clear_output();
      if (ZenzCheck()->verify_fixer && ZenzCheck()->verify_fixer->focusing()) {
        ZenzCheck()->verify_fixer->AbortFocus();
        AdvanceZenzVerifyCorrection(output);
        break;
      }
      FinishZenzCheckWithoutFix(output, space ? "zenz_verify_space_timeout"
                                              : "zenz_hold_timeout_on_commit");
      break;
    }
  }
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
  if ((ZenzCheck() == nullptr && VisibleZenzFix() == nullptr &&
       !held_live_conversion_display_) ||
      !live_conversion_active_ ||
      context_->state() != ImeContext::CONVERSION) {
    return;
  }
  const bool consumed = command->output().consumed();
  command->clear_output();
  OutputShownLiveConversion(command);
  OutputMode(command);
  command->mutable_output()->set_consumed(consumed);
  if (const PendingZenzLiveCorrection* const check = ZenzCheck()) {
    check->AttachCallback(command, kZenzCheckPollMsec);
  }
}

bool Session::PromoteVisibleZenzFixToConversion() {
  const ZenzLiveShown* const fix = VisibleZenzFix();
  if (fix == nullptr) {
    return false;
  }
  if (!WriteZenzFix(*fix, context_.get())) return false;
  zenz_fix_taken_ = ZenzFixTaken{.shown = SelectedConversionText(),
                                 .changes = fix->mozc.changes,
                                 .preferences = LiveConversionPreferences(),
                                 .protected_input = input_blocks_persistence_};
  return true;
}

bool Session::WriteZenzFix(const ZenzLiveShown& fix,
                           ImeContext* context) const {
  SurfacePrefixConstraint constraint;
  constraint.prefix = fix.value;
  auto preferences = LiveConversionPreferences();
  preferences.checked_plan = fix.replay;
  SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
  // With the live conversion's preferences: when Mozc cannot write the fix,
  // the converter falls back to the live text Zenz checked, not to another
  // conversion nobody checked.
  const bool converted = context->mutable_converter()->ConvertWithSurfacePrefix(
      context->composer(), context->client_context(), preferences, constraint,
      &outcome);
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
  if (!CommitDisplayedCorrection(command)) {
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
  return ExecuteRemainingCommands(sequence, command);
}

bool Session::ExecuteRemainingCommands(const keymap::CommandSequence& sequence,
                                       commands::Command* command) {
  if (sequence.size() == 1) {
    return true;
  }
  const commands::Output first_output = command->output();
  keymap::CommandSequence remaining(sequence.begin() + 1, sequence.end());
  return ExecuteCommandSequenceWithInitialOutput(remaining, &first_output,
                                                 command);
}

bool Session::Commit(commands::Command* command) {
  if (CommitDisplayedCorrection(command)) {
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
      context_->use_live_conversion();
  if (!IsZenzAllowedForInput() ||
      !(context_->state() == ImeContext::COMPOSITION ||
        context_->state() == ImeContext::PRECOMPOSITION ||
        active_live_suggestion)) {
    DoNothing(command);
    return false;
  }

  ImeContext* owner =
      active_live_suggestion ? LiveSuggestionForAction() : context_.get();
  if (SubmitSuggestion(command, owner, std::nullopt)) return true;
  // A retired list also has no target. Never advance a compound binding
  // unless the preceding commit actually succeeded.
  if (active_live_suggestion) {
    OutputShownLiveConversion(command);
  } else {
    OutputUnappliedAction(command);
    command->mutable_output()->set_consumed(true);
  }
  return false;
}

bool Session::SubmitSuggestion(commands::Command* command, ImeContext* owner,
                               std::optional<int> row_id,
                               std::unique_ptr<ImeContext> before) {
  using Result = EngineConverterInterface::SuggestionCommit;
  // Successful text/config actions are not replayed. A consumed key from
  // a rejected attempt might be; don't turn it into a new write on replay.
  if (command->input().has_expected_replay_settings() || !owner ||
      (!owner->converter().CheckState(EngineConverterInterface::SUGGESTION) &&
       (!row_id ||
        row_id != owner->converter().SelectedPartialPredictionId()))) {
    return false;
  }

  // A rejected attempt must not move the original suggestion's focus or
  // publish its provisional result. The selected owner, not the live view
  // behind it, becomes the effective edit only after a successful attempt.
  auto committed_context = std::make_unique<ImeContext>(*owner);
  auto* converter = committed_context->mutable_converter();
  const auto& composer = committed_context->composer();
  const auto& input_context = command->input().context();
  constexpr int kFirstIndex = 0;
  size_t consumed = 0;
  const auto result =
      row_id ? converter->CommitSuggestionById(*row_id, composer, input_context,
                                               &consumed)
             : converter->CommitSuggestionByIndex(kFirstIndex, composer,
                                                  input_context, &consumed);
  // The first-suggestion key is a text shortcut, not activation of an
  // explicitly chosen setting row. Preserve its text-only behavior.
  if (result == Result::kUnknownId || result == Result::kRejected ||
      (result == Result::kCommand && !row_id)) {
    return false;
  }

  const bool text_commit =
      result == Result::kCommitted || result == Result::kSubmittedPrefix;
  const bool partial = text_commit && consumed < composer.GetLength();
  // The passive list belongs to the reading, not the live converter shown
  // behind it. Only text commits are eligible for text Undo.
  if (!before) {
    before = owner == context_.get() ? std::move(context_)
                                     : std::move(live_suggestion_.context);
  }
  context_ = std::move(committed_context);
  if (text_commit) {
    PushUndoContext(std::move(before), result == Result::kCommitted
                                           ? converter->TakeLearningUndoId()
                                           : 0);
  }
  AcceptCandidateSelection(command);

  if (partial) {
    SetSessionState(ImeContext::COMPOSITION, context_.get());
    context_->mutable_composer()->DeleteRange(0, consumed);
    context_->mutable_composer()->MoveCursorToEnd();
    Suggest(command->input());
    Output(command);
    *context_->mutable_output() = command->output();
    return true;
  }
  return FinishCommit(command, CommitScope::kPrefix,
                      context_->GetRequest().zero_query_suggestion());
}

bool Session::CommitSegment(commands::Command* command) {
  if (!(context_->state() & (ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);

  return CommitSegmentPrefix(command, /*through_focus=*/false,
                             std::make_unique<ImeContext>(*context_));
}

// Selecting a row by mouse commits through the focused segment. The
// first-segment command only consumes the first logical segment.
bool Session::CommitSegmentPrefix(commands::Command* command,
                                  bool through_focus,
                                  std::unique_ptr<ImeContext> before) {
  if (command->input().has_expected_replay_settings()) {
    // An earlier failed submission can be replayed as a selection only.
    // Committing that selection now would add text/learning on reconnection.
    Output(command);
    return false;
  }
  if (const auto row = context_->converter().SelectedPartialPredictionId()) {
    if (SubmitSuggestion(command, context_.get(), row, std::move(before))) {
      return true;
    }
    Output(command);
    return false;
  }
  using Commit = EngineConverterInterface::ConversionCommit;
  const auto& context = command->input().context();
  KeepZenzCommitSegments();
  size_t consumed = 0;
  Commit result;
  if (through_focus) {
    result = context_->mutable_converter()->CommitHeadToFocusedSegments(
        context_->composer(), context, &consumed);
  } else {
    result = context_->mutable_converter()->CommitFirstSegment(
        context_->composer(), context, &consumed);
  }
  if (result == Commit::kRejected) {
    // Redraw the current selection, but leave the previous committed result
    // and its Undo ID intact. A click can select a row without committing it.
    zenz_commit_segments_.clear();
    Output(command);
    // A compound key binding must not execute its remaining operations.
    return false;
  }
  if (result == Commit::kCommitted) {
    // There is no Finish for a prefix submitted ahead of remaining reading.
    PushUndoContext(std::move(before),
                    consumed == 0
                        ? context_->mutable_converter()->TakeLearningUndoId()
                        : 0);
    KeepZenzTurnDownBeforePartialCommit();
  }
  if (consumed > 0) {
    context_->mutable_composer()->DeleteRange(0, consumed);
    DCHECK_GT(context_->composer().GetLength(), 0);
  }
  return FinishCommit(command, CommitScope::kPrefix,
                      context_->GetRequest().zero_query_suggestion());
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
                                   commands::Command* command,
                                   const DirectCommitUndo undo) {
  if (key.empty() || preedit.empty()) {
    return;
  }

  if (undo == DirectCommitUndo::kReading) {
    // The copy keeps the previous commit's result, for an Undo of that one.
    auto before = std::make_unique<ImeContext>(*context_);
    ReturnToReading(key, before.get());
    PushUndoContext(std::move(before));
  } else {
    // A new direct result has no Undo entry. The leftover record from a
    // previous edit cannot describe this newly inserted text.
    ClearUndoContext();
  }
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->Reset();

  commands::Result* result = command->mutable_output()->mutable_result();
  DCHECK(result != nullptr);
  result->set_type(commands::Result::STRING);
  result->mutable_key()->append(key);
  result->mutable_value()->append(preedit);
  FinishCommit(command, CommitScope::kDirect,
               context_->GetRequest().zero_query_suggestion());
  if (undo == DirectCommitUndo::kReading) {
    // Undo removes exactly the committed spelling, which can be shorter
    // than its reading.
    *context_->mutable_output() = command->output();
  }
}

void Session::CommitDirectlyHoldingLearning(absl::string_view key,
                                            absl::string_view preedit,
                                            uint64_t learning_id,
                                            commands::Command* command) {
  if (key.empty() || preedit.empty()) {
    ResolveLearning(learning_id, LearningDisposition::kKeep);
    return;
  }
  // The commit ends the record before (ClearUndoContext); then it is the
  // last commit, and its learning is the one outside text Undo.
  CommitStringDirectly(key, preedit, command);
  HoldLearningOutsideUndo(learning_id);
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
  ConversionPreferences preferences =
      context_->converter().conversion_preferences();
  if (SuppressSuggestion(input)) {
    preferences.request_suggestion = false;
  } else if (ShouldSuppressShiftedAsciiAutoSuggestion(context_->GetConfig(),
                                                      context_->composer())) {
    live_suggestion_ = {};
    preferences.request_suggestion = false;
  } else if (input.has_request_suggestion() &&
             input.type() == commands::Input::SEND_KEY) {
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
    preferences.request_suggestion = input.request_suggestion();
  }

  // Ask the converter even if there is to be no list: it drops the last one,
  // which Tab or Shift+Enter would otherwise use for the new reading (#521).
  return context_->mutable_converter()->Suggest(context_->composer(),
                                                input.context(), preferences);
}

// Decide before the edit discards the list. A physical romaji key can
// extend a pending syllable without changing which words to suggest.
// Special tables use key codes for their own keyboard commands.
std::optional<Session::PassiveSuggestionSnapshot>
Session::SuggestionsToHoldForKey(const commands::KeyEvent& key) const {
  if ((context_->state() != ImeContext::COMPOSITION &&
       !live_conversion_active_) ||
      context_->GetRequest().special_romanji_table() !=
          commands::Request::DEFAULT_TABLE ||
      !IsPendingRomanSuggestionHoldKey(key)) {
    return std::nullopt;
  }

  const composer::Composer& before = context_->composer();
  composer::Composer after = before;
  after.InsertCharacterKeyEvent(key);
  // Temporary ASCII input also stores pending characters.
  if (after.GetInputMode() == transliteration::HALF_ASCII ||
      after.GetInputMode() == transliteration::FULL_ASCII ||
      !ShouldHoldSuggestionForPendingRoman(after)) {
    return std::nullopt;
  }

  // Refresh when the reading changes (e.g. am -> ams or a live trailing
  // n -> ん), or when an exact English spelling becomes available.
  if ((after.HasTrailingDisplayedAmbiguousRomanResult() &&
       before.GetQueryForPrediction() != after.GetQueryForPrediction()) ||
      (context_->use_live_conversion() &&
       ResolveLoneTrailingN(after).has_value()) ||
      CandidateOnlyEnglishRule(*context_, after) != nullptr) {
    return std::nullopt;
  }

  // Check the raw spelling against the list currently shown. A stale raw
  // spelling needs a new prediction, even while romaji is unfinished.
  const auto& live_window = live_suggestion_.candidate_window;
  const bool has_live_window =
      live_conversion_active_ && IsPassiveLiveSuggestionCandidateWindow(live_window);
  commands::Output output;
  if (!has_live_window) {
    context_->converter().FillOutput(before, &output);
  }
  const auto& window = has_live_window ? live_window : output.candidate_window();
  if (HasStaleRawInputRescue(before, after, window)) {
    return std::nullopt;
  }

  // A live list is usable only with its own matching conversion context.
  if (!IsPassiveLiveSuggestionCandidateWindow(window) ||
      (live_conversion_active_ && !HasUsableLiveSuggestion())) {
    return PassiveSuggestionSnapshot{};
  }
  const auto& owner =
      live_conversion_active_ ? live_suggestion_.context : context_;
  if (owner->converter().OnlyRepeatedPreedit())
    return PassiveSuggestionSnapshot{};
  return PassiveSuggestionSnapshot{window, std::make_unique<ImeContext>(*owner)};
}

bool Session::AttachPassiveSuggestionSnapshot(
    const commands::Input& input,
    PassiveSuggestionSnapshot* snapshot,
    commands::Output* output) {
  DCHECK(snapshot);
  DCHECK(output);

  output->clear_candidate_window();

  if (!snapshot->context || SuppressSuggestion(input) ||
      ShouldSuppressShiftedAsciiAutoSuggestion(context_->GetConfig(),
                                               context_->composer())) {
    *snapshot = {};
    return false;
  }

  // An unresolved Roman suffix deliberately extends the previous reading
  // while retaining the exact list. Cancel must return to the new input.
  snapshot->context->RefreshSuggestionInput(*context_);
  if (!snapshot->Matches(*context_)) {
    *snapshot = {};
    return false;
  }

  *output->mutable_candidate_window() = snapshot->candidate_window;
  return true;
}

bool Session::FocusDisplayedPassiveSuggestion(commands::Command* command) {
  DCHECK(command);

  // Every visible passive row owns its consumption and learning metadata.
  // Promote the exact list, including when a pending Roman suffix held it.
  if (context_->state() == ImeContext::COMPOSITION &&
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
        AcceptCandidateSelection(command);
        SetSessionState(ImeContext::CONVERSION, context_.get());
        Output(command);
        return true;
      }
    }
  }

  const ImeContext* suggestion_context = LiveSuggestionForAction();
  if (!suggestion_context ||
      !live_suggestion_.candidate_window.candidate(0).has_id()) {
    return false;
  }
  const int first_id = live_suggestion_.candidate_window.candidate(0).id();
  auto focused_context = std::make_unique<ImeContext>(*suggestion_context);
  if (!focused_context->mutable_converter()
           ->FocusSuggestionCandidateWithoutPrediction(first_id)) {
    return false;
  }

  AcceptCandidateSelection(command);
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
  live_suggestion_ = {};
  output->clear_candidate_window();

  if (SuppressSuggestion(input) ||
      ShouldSuppressShiftedAsciiAutoSuggestion(context_->GetConfig(),
                                               context_->composer())) {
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
  auto suggestion_context = context_->CloneForSuggestion();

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
    has_suggestion = suggestion_context->mutable_converter()->Suggest(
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

  live_suggestion_.candidate_window = suggestion_output.candidate_window();
  live_suggestion_.context = std::move(suggestion_context);
  *output->mutable_candidate_window() = live_suggestion_.candidate_window;
  return true;
}

bool Session::HasUsableLiveSuggestion() const {
  return live_conversion_active_ &&
         !ShouldSuppressShiftedAsciiAutoSuggestion(context_->GetConfig(),
                                                   context_->composer()) &&
         live_suggestion_.Matches(*context_);
}

bool Session::CopyCachedLiveSuggestion(commands::Output* output) const {
  DCHECK(output);

  output->clear_candidate_window();

  if (!HasUsableLiveSuggestion()) {
    return false;
  }
  *output->mutable_candidate_window() = live_suggestion_.candidate_window;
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
          context_->composer(), context_->client_context(), type)) {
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

  if (!context_->mutable_converter()->SwitchKanaType(
          context_->composer(), context_->client_context())) {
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
    live_suggestion_ = {};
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
          context_->composer(), context_->client_context())) {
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
    // undo operation to the app, which changes text Session cannot see.
    ResolveLearning(learning_outside_undo_, LearningDisposition::kKeep);
    return EchoBack(command);
  }

  command->mutable_output()->set_consumed(true);
  context_->mutable_composer()->InsertCommandCharacter(
      composer::Composer::REWIND);
  ClearUndoForCompositionEdit();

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
  ClearUndoForCompositionEdit();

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
  if (command->input().has_expected_replay_settings() ||
      !CanPersistPersonalization()) {
    return false;
  }
  const auto& action = command->input().command();
  ImeContext* owner = context_.get();
  std::optional<int> id;
  if (action.has_id()) {
    owner = ResolveCandidateOwner(action);
    id = action.id();
  } else if (action.has_candidate_category() || action.has_text() ||
             live_conversion_active_ || ZenzSpaceChecking()) {
    // A command without an ID can address the current, explicitly focused
    // candidate, not a hidden list behind Space or passive live suggestions.
    return false;
  }
  if (!owner || !owner->mutable_converter()->DeleteCandidateFromHistory(id)) {
    return false;
  }
  // Successful deletion already ends conversion via the ordinary path.
  return ConvertCancel(command);
}

bool Session::DeleteSelectedCandidate(commands::Command* command) {
  // A key map can bind this operation to any key. During replay do not
  // delete the candidate that took the place of the one already removed.
  if (command->input().has_expected_replay_settings()) {
    return ConvertCancel(command);
  }
  if (!CanPersistPersonalization()) {
    return DoNothing(command);
  }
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
  CancelPendingZenzLiveCorrection();
  command->mutable_output()->set_consumed(true);
  const bool composing = context_->state() == ImeContext::COMPOSITION;
  const auto& composer = context_->composer();
  if (composing && composer.editing_selection()) {
    return ConvertSelection(command, /*use_history=*/true);
  }
  const auto& key = command->input().key();

  // Only a physical Space in ASCII mode can insert a space here. At the
  // end of a composition already ending in a space, it requests conversion.
  const bool ascii_space =
      composing && key.has_special_key() &&
      key.special_key() == commands::KeyEvent::SPACE &&
      (composer.GetInputMode() == transliteration::HALF_ASCII ||
       composer.GetInputMode() == transliteration::FULL_ASCII);
  const std::string query =
      ascii_space && composer.GetLength() == composer.GetCursor()
          ? composer.GetQueryForConversion()
          : std::string();
  const bool convert_after_space = query.ends_with(' ');
  const bool convert_mixed =
      ascii_space && !key.has_key_code() &&
      KeyEventUtil::GetModifiers(key) == 0 &&
      HasMixedAsciiEnding(*context_, command->input(), query);
  if (ascii_space && !convert_after_space && !convert_mixed) {
    if (context_->GetRequest().space_on_alphanumeric() ==
        commands::Request::COMMIT) {
      context_->mutable_composer()->InsertCharacterPreedit(" ");
      return Commit(command);
    }
    command->mutable_input()->mutable_key()->set_key_code(' ');
    return InsertCharacter(command);
  }
  if (convert_after_space) {
    context_->mutable_composer()->Backspace();
    ClearUndoForCompositionEdit();
  }

  // As on live text, the first conversion opens the list on its first
  // candidate even when the reading is shown (e.g. after Esc).
  const bool should_show_candidate_window_on_initial_conversion =
      composing &&
      (context_->use_live_conversion() ||
       context_->GetConfig().show_candidate_window_on_initial_conversion());
  if (composing && composer.GetOutputMode() != transliteration::HIRAGANA) {
    // Convert the reading regardless of the character kind displayed.
    context_->mutable_composer()->SetOutputMode(transliteration::HIRAGANA);
  }

  ConversionPreferences explicit_preferences =
      context_->converter().conversion_preferences();
  explicit_preferences.prefer_zipcode_literal_top =
      context_->use_live_conversion();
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

// The retry key (docs/titiq_input.md): another text of the same reading.

bool Session::RetryConversion(commands::Command* command) {
  // One press waits this long at most, the check it waits for included.
  const absl::Time latest = retry_clock_() + kRetryWait;
  command->mutable_output()->set_consumed(true);
  // A reconversion starts in the input mode before it, whatever the text is.
  const auto input_mode = context_->composer().GetInputMode();
  const bool typing_ascii = !context_->reconverting_selection() &&
                            (input_mode == transliteration::HALF_ASCII ||
                             input_mode == transliteration::FULL_ASCII);
  if (typing_ascii ||
      context_->converter().CheckState(EngineConverterInterface::PREDICTION)) {
    return DoNothing(command);
  }
  if (context_->state() == ImeContext::COMPOSITION) {
    if (context_->composer().editing_selection()) return RetrySelection(command);
    if (!Convert(command)) return false;
    if (ZenzSpaceChecking()) {
      ZenzCheck()->space_show_candidate_window = false;
      ZenzCheck()->retry_protection = input_blocks_persistence_;
    } else if (context_->state() == ImeContext::CONVERSION) {
      BeginRetryDisplay();
    }
    return true;
  }
  // A text that comes while the key waits, or that a change of the settings
  // or the field left undrawn, is only shown: it is not passed over before it
  // was seen.
  const bool undrawn = HasLiveTextUntilRedraw();
  if (live_conversion_active_) {
    const LiveText before = ShownLiveConversionText();
    const bool held = before.held && ZenzCheck() == nullptr;
    // The check waits on real time.
    PrepareLiveText(LiveTextUse::kUseConversion, absl::Now() + kRetryWait);
    if (undrawn || held || ShownLiveConversionText().value != before.value) {
      BeginRetryDisplay();
      return OutputShownLiveConversion(command);
    }
  } else if (undrawn || zenz_key_fix_unseen_) {
    if (!retry_round_) BeginRetryDisplay();
    return DoNothing(command);
  }
  if (!retry_round_) BeginRetryDisplay();
  if (!retry_round_->alternatives_ready) {
    FillRetryRound(live_conversion_active_ ? ShownLiveConversionText().value
                                           : SelectedConversionText(),
                   latest, retry_round_.get());
  }
  if (retry_round_->texts.empty()) return DoNothing(command);
  return ShowNextRetry(command);
}

void Session::HideRetryCandidates() {
  context_->mutable_converter()->SetCandidateListVisible(false);
  live_suggestion_ = {};
}

void Session::BeginRetryDisplay() {
  HideRetryCandidates();
  retry_round_ = NewRetryRound();
  retry_round_->screen = RetryScreen();
}

void Session::StyleRetryOutput(commands::Output* output) const {
  if (!retry_round_ || context_->state() != ImeContext::CONVERSION) return;
  output->clear_candidate_window();
  if (!output->has_preedit()) return;
  // Keep the cursor, reading, live state and segment boundaries. Only the
  // presentation is shared by manual conversion and live conversion.
  output->set_retry_whole_text(true);
  auto* preedit = output->mutable_preedit();
  preedit->clear_highlighted_position();
  for (auto& segment : *preedit->mutable_segment()) {
    if (segment.annotation() == commands::Preedit::Segment::HIGHLIGHT) {
      segment.set_annotation(commands::Preedit::Segment::UNDERLINE);
    }
  }
}

bool Session::RetrySelection(commands::Command* command) {
  if (retry_round_) return ShowNextRetry(command);
  auto round = NewRetryRound();
  const std::string selection = context_->composer().GetStringForPreedit();
  commands::Command scratch;
  *scratch.mutable_input() = command->input();
  ConvertSelection(&scratch, /*use_history=*/true, /*show_list=*/false);
  if (context_->state() == ImeContext::CONVERSION) {
    if (SelectedConversionText() != selection) {
      round->texts.push_back(CopyRetryState());
    }
    // Its check has a limit of its own, as on Space.
    FillRetryRound(selection, retry_clock_() + kRetryWait, round.get());
  }
  retry_round_ = std::move(round);
  return ShowNextRetry(command);
}

std::unique_ptr<Session::RetryRound> Session::NewRetryRound() const {
  auto round = std::make_unique<RetryRound>();
  round->protected_input = input_blocks_persistence_;
  round->original = CopyRetryState();
  if (context_->state() == ImeContext::CONVERSION) {
    for (const auto& segment : context_->converter().GetRetrySegments()) {
      if (segment.focused) break;
      round->focus_offset += segment.key.size();
    }
  }
  return round;
}

Session::RetryState Session::CopyRetryState() const {
  return RetryStateWith(std::make_unique<ImeContext>(*context_));
}

Session::RetryState Session::RetryStateWith(
    std::unique_ptr<ImeContext> context) const {
  RetryState state;
  state.context = std::move(context);
  if (const auto* const fix = std::get_if<ZenzLiveShown>(&zenz_live_)) {
    state.live_fix = *fix;
  }
  std::apply(
      [&](const auto... member) { state.values = std::tie(this->*member...); },
      kRetryRestored);
  return state;
}

void Session::SetRetryState(const RetryState& state) {
  ClearZenzLiveCorrectionState();
  ReplaceContextForRetry(*state.context);
  std::apply(
      [&](const auto... member) { std::tie(this->*member...) = state.values; },
      kRetryRestored);
  if (state.live_fix) zenz_live_ = *state.live_fix;
}

bool Session::IsTextOfZenzSpaceFix() const {
  return zenz_space_fix_.has_value() && !live_conversion_active_ &&
         context_->state() == ImeContext::CONVERSION &&
         SelectedConversionText() == zenz_space_fix_->shown;
}

std::optional<Session::ZenzFixTaken> Session::FixOfConversion() const {
  if (IsTextOfZenzSpaceFix()) {
    return ZenzFixTaken{zenz_space_fix_->shown, zenz_space_fix_->mozc.changes,
                        zenz_space_fix_->preferences};
  }
  if (zenz_fix_taken_ && !live_conversion_active_ &&
      context_->state() == ImeContext::CONVERSION &&
      SelectedConversionText() == zenz_fix_taken_->shown) {
    return zenz_fix_taken_;
  }
  return std::nullopt;
}

void Session::FillRetryRound(const absl::string_view original,
                             const absl::Time latest, RetryRound* const round) {
  round->alternatives_ready = true;
  absl::flat_hash_set<std::string> seen{std::string(original)};
  for (const RetryState& state : round->texts) {
    seen.insert(RetryText(state.context->converter().GetRetrySegments()));
  }
  // Zenz's fix as shown now, for the texts without it.
  std::vector<engine::ZenzPlacedChange> fix_changes;
  const auto add = [&](std::unique_ptr<ImeContext> context,
                       const bool without_fix) {
    std::string text = RetryText(context->converter().GetRetrySegments());
    if (text.empty() || !seen.insert(std::move(text)).second) return;
    RetryState state = RetryStateWith(std::move(context));
    state.live_fix.reset();
    if (without_fix) {
      std::get<std::optional<ZenzSpaceFix>>(state.values).reset();
      std::get<std::optional<ZenzFixTaken>>(state.values).reset();
      std::get<std::vector<engine::ZenzPlacedChange>>(state.values) =
          fix_changes;
    }
    round->texts.push_back(std::move(state));
  };

  // Where Zenz's fix is shown, the text before it comes first. The others
  // are made from the fix, or from that text when Mozc cannot write the fix.
  auto base = std::make_unique<ImeContext>(*context_);
  bool without_fix = false;
  if (const ZenzLiveShown* const fix = VisibleZenzFix()) {
    fix_changes = fix->mozc.changes;
    add(std::make_unique<ImeContext>(*context_), /*without_fix=*/true);
    if (!WriteZenzFix(*fix, base.get()) ||
        RetryText(base->converter().GetRetrySegments()) != fix->value) {
      base = std::make_unique<ImeContext>(*context_);
      without_fix = true;
    }
  } else if (const auto fix = FixOfConversion()) {
    fix_changes = fix->changes;
    auto before = std::make_unique<ImeContext>(*context_);
    // Words the key put there after Space's fix are not the user's. Those in
    // a live text were there before its fix.
    if (before->mutable_converter()->ConvertKeepingEdits(
            before->composer(), before->client_context(), fix->preferences,
            /*keep_retried=*/!IsTextOfZenzSpaceFix())) {
      add(std::move(before), /*without_fix=*/true);
    }
  }

  // Where a reading corrected by itself is shown, the text of the reading typed
  // comes before the others, too.
  auto typed = std::make_unique<ImeContext>(*base);
  if (typed->mutable_converter()->RestoreTypedReadings()) {
    typed->mutable_composer()->ReopenPendingInput();
    add(std::move(typed), without_fix);
  }

  const std::vector<engine::RetrySegment> segments =
      base->converter().GetRetrySegments();
  std::vector<RetryProposal> proposals = ProposeRetries(segments, nullptr);
  // A selection keeps its reading, and a protected text is not looked into.
  // After rounds that waited for nothing, there is a pause.
  const bool looks_for_readings =
      !context_->reconverting_selection() && !input_blocks_persistence_ &&
      context_->composer().GetHandwritingCompositions().empty() &&
      std::chrono::steady_clock::now() >= retry_reading_pause_.until;
  if (proposals.empty() && !looks_for_readings) return;
  const size_t room =
      kMaxRetryTexts - std::min(kMaxRetryTexts, round->texts.size());
  // What the keys may have been meant for is looked for while Zenz thinks of
  // the texts of this reading, which come first.
  const std::unique_ptr<converter::ReadingSearch> search =
      looks_for_readings ? base->converter().SearchReadings(
                               base->composer(), base->client_context())
                         : nullptr;
  const absl::Time search_until =
      latest - kRetryWait + kReadingSearchBesideScores;
  bool scored = MayScoreRetries();
  std::vector<MadeRetry> retries;
  if (!proposals.empty()) {
    auto by_score = ScoreRetries(*base, segments, seen, latest, [&] {
      return search && retry_clock_() < search_until && search->Step();
    });
    scored = by_score.has_value();
    retries = by_score ? *std::move(by_score)
                       : MakeRetries(*base, std::move(proposals), seen, room);
  }
  MadeReadings readings;
  const size_t texts_without_fix = round->texts.size();
  const absl::Time readings_until = latest + retry_reading_wait_;
  if (looks_for_readings &&
      readings_until - retry_clock_() >= kMinRetryReadingWait) {
    readings = MakeReadings(*base, original, retries, search.get(), seen,
                            scored, readings_until);
    // Whatever took the time. With something to show it was not for nothing.
    if (!readings.late) {
      retry_reading_pause_ = {};
    } else if (readings.placed.empty() &&
               ++retry_reading_pause_.late_rounds >= kLateRetryRounds) {
      retry_reading_pause_ = {.until = std::chrono::steady_clock::now() +
                                       kRetryScorePause};
    }
  }
  std::vector<bool> own;
  for (const MadeRetry& retry : retries) own.push_back(retry.proposal.own);
  for (const RetryChoice& choice : ArrangeRetries(own, readings.placed, room)) {
    add(std::move(choice.reading ? readings.contexts[choice.index]
                                 : retries[choice.index].context),
        without_fix);
  }
  const auto first = std::find_if(
      readings.placed.begin(), readings.placed.end(),
      [](const PlacedReading& reading) { return reading.before_fix; });
  if (first != readings.placed.end() &&
      round->texts.size() > texts_without_fix) {
    // It was the first one added.
    const auto added = round->texts.begin() + texts_without_fix;
    std::rotate(round->texts.begin(), added, added + 1);
  }
}

Session::MadeReadings Session::MakeReadings(
    const ImeContext& base, const absl::string_view original,
    const std::vector<MadeRetry>& retries,
    converter::ReadingSearch* const search,
    const absl::flat_hash_set<std::string>& seen, const bool scored,
    const absl::Time deadline) {
  const absl::Time began = retry_clock_();
  size_t asked = 0;
  const auto end = [&](absl::string_view result) {
    ZenzDebugOutput(absl::StrCat(
        "[zenz] retry readings result=", result, " asked=", asked,
        " us=", absl::ToInt64Microseconds(retry_clock_() - began)));
  };
  const auto late = [&]() -> MadeReadings {
    end("timeout");
    return {.late = true};
  };
  while (search != nullptr && retry_clock_() < deadline && search->Step()) {
  }
  if (retry_clock_() >= deadline) return late();

  std::vector<ReadingProposal> proposals;
  // By the text. Nullopt where there is none to be had.
  std::map<std::string, std::optional<float>> scores;
  MadeReadings made;
  absl::flat_hash_set<std::string> texts = seen;
  for (const MadeRetry& retry : retries) texts.insert(retry.proposal.text);
  const auto make = [&](const ImeContext& from, ReadingProposal proposal) {
    const std::vector<engine::RetrySegment> segments =
        from.converter().GetRetrySegments();
    const engine::RetryReadingChange& change = proposal.change;
    proposal.text =
        RetryTextWith(segments, {change.segment, change.value, change.span});
    if (texts.contains(proposal.text)) return false;
    auto context = std::make_unique<ImeContext>(from);
    // As with the other texts, only the one proposed is shown.
    if (!context->mutable_converter()->ReplaceReadingForRetry(change) ||
        RetryText(context->converter().GetRetrySegments()) != proposal.text) {
      return false;
    }
    if (proposal.has_letters) {
      if (!proposal.typed_text.empty()) {
        proposal.typed_text = RetryTextWith(
            segments, {change.segment, proposal.typed_text, change.span});
      }
      if (change.segment + change.span == segments.size()) {
        // The letters at the end were read: what is typed next is not theirs.
        EndTrailingSyllable(context->mutable_composer());
      }
    }
    texts.insert(proposal.text);
    proposals.push_back(std::move(proposal));
    made.contexts.push_back(std::move(context));
    return true;
  };

  const auto words = [](const ImeContext& context) {
    const auto segments = context.converter().GetRetrySegments();
    size_t count = 0;
    for (size_t i = 0; i < segments.size();
         i += std::max<size_t>(1, segments[i].span)) {
      ++count;
    }
    return count;
  };
  const size_t shown_words = words(base);
  if (search != nullptr) {
    for (converter::ReadingCorrection& found : search->Take()) {
      if (proposals.size() == kMaxReadingCorrections) break;
      const bool refused = scored && RefuseZenz(found.reading).refused;
      const bool added = make(
          base,
          {.change = {.segment = found.segment,
                      .span = found.segment_count,
                      .source = std::move(found.source),
                      .reading = std::move(found.corrected_reading),
                      .value = std::move(found.corrected_value)},
           .has_letters = found.replaces_letters,
           .typed_text = std::move(found.typed_value),
           .changes_length = found.changes_length,
           .one_word = IsOneWordCorrection(found.replaces_letters, shown_words,
                                           found.conversion_segments),
           .cost = found.cost});
      if (added && refused) scores.emplace(proposals.back().text, std::nullopt);
    }
    if (retry_clock_() >= deadline) return late();
  }
  if (!scored) {
    made.placed = PlaceReadingsByDictionary(proposals);
    end("dictionary");
    return made;
  }

  const std::string key = RetryReading();
  ZenzAssembledContext before;
  ZenzPrompt(key, &before);
  const std::string prompt =
      ZenzPromptBuilder().BuildForText(before.prompt_context);
  bool timeout = false;
  const auto score = [&](const std::string& text) -> std::optional<float> {
    const auto [it, added] = scores.try_emplace(text);
    if (!added || timeout) return it->second;
    ++asked;
    if (const auto answer = AskZenzForRetry(key, prompt, text, deadline,
                                            [] { return false; })) {
      it->second = RetryTextScore(*answer, text);
    }
    // The scorer gives up in whole milliseconds, just before.
    timeout = retry_clock_() >= deadline - absl::Milliseconds(2);
    return it->second;
  };

  const std::optional<float> shown = score(std::string(original));
  const std::optional<float> best =
      retries.empty() ? shown : score(retries.front().proposal.text);
  if (timeout) return late();
  if (!shown || !best) {
    made.placed = PlaceReadingsByDictionary(proposals);
    end("dictionary");
    return made;
  }
  for (const ReadingProposal& proposal : proposals) score(proposal.text);
  for (const ReadingProposal& proposal : proposals) {
    if (!proposal.typed_text.empty()) score(proposal.typed_text);
  }
  if (timeout) return late();
  const ImeContext& likelier =
      *best > *shown && !retries.empty() ? *retries.front().context : base;
  const size_t corrections = proposals.size();
  if (words(likelier) > 1) {
    size_t particles = 0;
    for (converter::ParticleChange& change :
         likelier.converter().FindParticleChanges(
             likelier.composer(), likelier.client_context(),
             [&] { return retry_clock_() < deadline; })) {
      if (particles == kMaxParticleChanges) break;
      particles +=
          make(likelier, {.change = {.segment = change.segment,
                                     .span = change.segment_count,
                                     .source = std::move(change.source),
                                     .reading = std::move(change.reading),
                                     .value = std::move(change.value),
                                     .particle = true},
                          .cost = change.cost});
    }
    for (const ReadingProposal& proposal : proposals) score(proposal.text);
  }
  made.late = timeout || retry_clock_() >= deadline;
  if (made.late) {
    // Too late for a particle. The corrections had their scores in time.
    proposals.erase(proposals.begin() + corrections, proposals.end());
    made.contexts.resize(corrections);
  }

  std::vector<ScoredReading> readings;
  for (const ReadingProposal& proposal : proposals) {
    readings.push_back({&proposal, score(proposal.text),
                        proposal.typed_text.empty()
                            ? std::nullopt
                            : score(proposal.typed_text)});
  }
  made.placed = PlaceReadings(readings, std::max(*shown, *best));
  end("used");
  return made;
}

std::vector<Session::MadeRetry> Session::MakeRetries(
    const ImeContext& base, std::vector<RetryProposal> proposals,
    const absl::flat_hash_set<std::string>& seen, const size_t limit) const {
  // The best of the user's own words are among them, however far down.
  std::map<size_t, MadeRetry> made;
  for (const bool own : {true, false}) {
    const size_t places = own ? std::min(limit, kMaxFavoredOwnRetries) : limit;
    for (size_t i = 0; i < proposals.size() && made.size() < places; ++i) {
      RetryProposal& proposal = proposals[i];
      if ((own && !proposal.own) || made.contains(i) ||
          seen.contains(proposal.text)) {
        continue;
      }
      auto context = std::make_unique<ImeContext>(base);
      // What the converter shows then can differ (the width of a number that
      // follows another): only the text proposed is shown.
      if (context->mutable_converter()->ReplaceForRetry(proposal.changes) &&
          RetryText(context->converter().GetRetrySegments()) == proposal.text) {
        made.emplace(i, MadeRetry{std::move(proposal), std::move(context)});
      }
    }
  }
  std::vector<MadeRetry> retries;
  for (auto& [place, retry] : made) retries.push_back(std::move(retry));
  return retries;
}

bool Session::MayScoreRetries() {
  // The operation has waited for the check there was.
  return ZenzCheck() == nullptr && !RefuseZenz(RetryReading()).refused &&
         std::chrono::steady_clock::now() >= retry_score_pause_.until;
}

std::optional<std::vector<Session::MadeRetry>> Session::ScoreRetries(
    const ImeContext& base, const std::vector<engine::RetrySegment>& segments,
    const absl::flat_hash_set<std::string>& seen, const absl::Time deadline,
    const absl::FunctionRef<bool()> meanwhile) {
  const std::string key = RetryReading();
  if (!MayScoreRetries()) return std::nullopt;
  std::string reading;
  for (const engine::RetrySegment& segment : segments) {
    reading += segment.reading;
  }
  ZenzAssembledContext before;
  const std::string prompt = ZenzPrompt(reading, &before);
  const absl::Time began = retry_clock_();
  size_t asked = 0;
  const auto end = [&](absl::string_view result) {
    // No text: how long the key waited, and for how many answers.
    ZenzDebugOutput(absl::StrCat(
        "[zenz] retry scores result=", result, " asked=", asked,
        " us=", absl::ToInt64Microseconds(retry_clock_() - began)));
  };
  const auto late = [&](absl::string_view result) {
    // Late again and again: the next presses do not wait for nothing.
    if (deadline - began >= kMinRetryScoreWait &&
        ++retry_score_pause_.late_rounds >= kLateRetryRounds) {
      retry_score_pause_ = {.until = std::chrono::steady_clock::now() +
                                     kRetryScorePause};
    }
    end(result);
    return std::nullopt;
  };
  const auto fail = [&]() -> std::optional<std::vector<MadeRetry>> {
    if (retry_clock_() >= deadline) return late("timeout");
    end("failed");
    return std::nullopt;
  };
  const auto ask = [&](const std::string& text) {
    ++asked;
    return AskZenzForRetry(key, prompt, text, deadline, meanwhile);
  };

  const std::string shown = RetryText(segments);
  const auto tokens = ask(shown);
  if (!tokens) return fail();
  const std::optional<float> shown_score = RetryScore(*tokens, shown);
  if (!shown_score) return fail();

  std::vector<MadeRetry> retries = MakeRetries(
      base, ProposeRetries(segments, &*tokens), seen, kMaxScoredRetries);
  std::vector<float> scores;
  const absl::Time first_answered = retry_clock_();
  for (const MadeRetry& retry : retries) {
    // The first answer above reads the text before the cursor, too, and says
    // nothing of how long the others take. Nor does one of those.
    if (scores.size() >= 2 && (retry_clock_() - first_answered) /
                                      scores.size() *
                                      (retries.size() - scores.size()) >
                                  deadline - retry_clock_()) {
      return late("gave_up");
    }
    const auto answer = ask(retry.proposal.text);
    if (!answer) return fail();
    const std::optional<float> score = RetryScore(*answer, retry.proposal.text);
    if (!score) return fail();
    scores.push_back(*score);
  }
  const auto scored = [&] {
    std::vector<ScoredRetry> result;
    for (size_t i = 0; i < retries.size(); ++i) {
      result.push_back({&retries[i].proposal, scores[i]});
    }
    return result;
  };
  if (auto joined = JoinRetries(segments, scored(), *shown_score)) {
    std::vector<RetryProposal> one;
    one.push_back(*std::move(joined));
    for (MadeRetry& retry : MakeRetries(base, std::move(one), seen, 1)) {
      const auto answer = ask(retry.proposal.text);
      if (!answer) return fail();
      const std::optional<float> score =
          RetryScore(*answer, retry.proposal.text);
      if (!score) return fail();
      scores.push_back(*score);
      retries.push_back(std::move(retry));
    }
  }
  std::vector<MadeRetry> result;
  for (const size_t i : OrderRetries(segments, scored(), *shown_score)) {
    result.push_back({retries[i].proposal, std::move(retries[i].context)});
  }
  retry_score_pause_.late_rounds = 0;
  end("used");
  return result;
}

std::optional<std::vector<zenz::ZenzTokenInfo>> Session::AskZenzForRetry(
    const std::string& key, const std::string& prompt, const std::string& text,
    const absl::Time deadline, const absl::FunctionRef<bool()> meanwhile) {
  const absl::Duration left = deadline - retry_clock_();
  if (left <= absl::ZeroDuration() ||
      !EvaluateZenzLiveValuePrivacy(text, kMaxZenzVerifyValueChars).allow) {
    return std::nullopt;
  }
  ZenzLiveRequest request;
  request.generation = ++zenz_live_generation_;
  request.key = key;
  request.prompt = prompt;
  request.pipe_name = context_->GetConfig().zenz_live_correction_pipe_name();
  request.timeout_msec = std::max<int64_t>(1, absl::ToInt64Milliseconds(left));
  request.verify = true;
  request.verify_target = text;
  ZenzLiveCorrector* const corrector = EnsureZenzLiveCorrector();
  corrector->Submit(std::move(request));
  // An answer that is there is taken before the next step.
  while (
      !corrector->WaitForResult(zenz_live_generation_, absl::InfinitePast()) &&
      retry_clock_() < deadline && meanwhile()) {
  }
  corrector->WaitForResult(zenz_live_generation_,
                           absl::Now() + (deadline - retry_clock_()));
  std::optional<ZenzLiveResponse> response =
      corrector->TakeResult(zenz_live_generation_);
  // An answer still on its way is dropped.
  if (!response) corrector->CancelPending();
  if (!response || !response->ok || response->timeout) {
    if (response && response->debug == "socket_verify_unsupported") {
      zenz_verify_unsupported_ = true;
    }
    return std::nullopt;
  }
  return std::move(response->tokens);
}

std::string Session::RetryReading() const {
  return live_conversion_active_ ? live_conversion_key_
                                 : context_->composer().GetQueryForConversion();
}

bool Session::ShowNextRetry(commands::Command* command) {
  RetryRound& round = *retry_round_;
  const bool back = round.next == round.texts.size();
  SetRetryState(back ? round.original : round.texts[round.next]);
  if (!back) {
    context_->mutable_converter()->RestoreRetryFocus(round.focus_offset);
  }
  HideRetryCandidates();
  if (back) {
    round.next = 0;
    OutputRetryOriginal(command);
  } else {
    ++round.next;
    pending_live_conversion_presentation_.reset();
    if (live_conversion_active_) {
      // As after Space, the syllable has ended: a vowel typed next does not
      // turn the ん shown into another kana.
      if (auto resolved = ResolveLoneTrailingN(context_->composer(),
                                               /*after_conversion=*/true)) {
        *context_->mutable_composer() = *std::move(resolved);
      }
      commands::Command scratch;
      ShowConversionAsLiveText(&scratch, std::string(live_conversion_key_),
                               context_->composer().GetStringForPreedit());
      HideRetryCandidates();
      OutputShownLiveConversion(command);
    } else {
      Output(command);
    }
  }
  round.screen = RetryScreen();
  return true;
}

bool Session::OutputRetryOriginal(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  if (live_conversion_active_) return OutputShownLiveConversion(command);
  if (context_->state() == ImeContext::COMPOSITION) {
    OutputComposition(command);
  } else {
    Output(command);
  }
  return true;
}

void Session::ReplaceContextForRetry(const ImeContext& context) {
  auto next = std::make_unique<ImeContext>(context);
  // Of the client and the clock, not of the text.
  next->set_last_command_time(context_->last_command_time());
  *next->mutable_client_capability() = context_->client_capability();
  context_ = std::move(next);
}

std::string Session::RetryScreen() const {
  const composer::Composer& composer = context_->composer();
  std::string screen = absl::StrCat(
      context_->state(), "\n", live_conversion_active_, "\n",
      composer.GetQueryForConversion(), "\n", composer.GetStringForPreedit(),
      "\n", composer.GetCursor(), "\n", composer.GetInputMode(), "\n",
      composer.source_text(), "\n",
      context_->client_context().input_field_type(), "\n",
      context_->converter().CheckState(EngineConverterInterface::PREDICTION),
      context_->converter().IsCandidateListVisible(), "\n",
      ShownLiveConversionText().value, "\n");
  if (const ZenzLiveShown* const fix = VisibleZenzFix()) {
    absl::StrAppend(&screen, fix->kept_by_convert_next);
  }
  for (const auto& segment : context_->converter().GetRetrySegments()) {
    absl::StrAppend(&screen, "\n", segment.key, "\t", segment.value, "\t",
                    segment.span, segment.fixed, segment.focused);
  }
  return screen;
}

void Session::DiscardRetry() {
  retry_round_.reset();
  // Before the first conversion is drawn the reading is still in place.
  // Retire the request itself, so neither a callback nor a forcing key can
  // apply its old answer. Ordinary Space and reconversion keep their policy.
  if (const auto* check = ZenzCheck();
      check && check->retry_protection.has_value()) {
    CancelPendingZenzLiveCorrection();
  }
}

void Session::EndRetryRoundIfChanged() {
  if (retry_round_ && retry_round_->screen != RetryScreen()) {
    DiscardRetry();
  }
  ReopenInputWithoutCorrection();
}

void Session::ReopenInputWithoutCorrection() {
  if (!context_->composer().IsPendingInputClosed()) return;
  if (!context_->converter().ShowsRetriedReadingAtEnd()) {
    context_->mutable_composer()->ReopenPendingInput();
  }
}

bool Session::ConvertSelection(commands::Command* command,
                               const bool use_history, const bool show_list) {
  // The app already marked the selection. Commit a change of representation
  // only once conversion has succeeded, preserving the cursor on failure.
  composer::Composer selection = context_->composer();
  if (PrepareSelectionReading()) {
    if (use_history) {
      StartReconversion(command, show_list);
    } else {
      StartConversionWithoutHistory(command);
    }
    if (context_->state() == ImeContext::CONVERSION) return true;
    *context_->mutable_composer() = std::move(selection);
    SetSessionState(ImeContext::COMPOSITION, context_.get());
    command->clear_output();
  }
  command->mutable_output()->set_consumed(true);
  OutputComposition(command);
  return true;
}

bool Session::ConvertWithoutHistory(commands::Command* command) {
  if (context_->composer().editing_selection()) {
    return ConvertSelection(command, /*use_history=*/false);
  }
  return StartConversionWithoutHistory(command);
}

bool Session::StartConversionWithoutHistory(commands::Command* command) {
  CancelPendingZenzLiveCorrection();
  command->mutable_output()->set_consumed(true);

  ConversionPreferences preferences =
      context_->converter().conversion_preferences();
  preferences.use_history = false;
  preferences.prefer_zipcode_literal_top =
      context_->use_live_conversion();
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
    if (!Commit(command)) return false;

    // Do not consume.
    command->mutable_output()->set_consumed(false);
    return true;
  }

  command->mutable_output()->set_consumed(true);
  if (CommitIfPassword(command)) {
    return true;
  }
  context_->mutable_composer()->MoveCursorRight();
  ClearUndoForCompositionEdit();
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
    if (!CommitNotTriggeringZeroQuerySuggest(command)) return false;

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
  ClearUndoForCompositionEdit();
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
    ClearUndoForCompositionEdit();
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
  ClearUndoForCompositionEdit();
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
  ClearUndoForCompositionEdit();
  if (Suggest(command->input())) {
    Output(command);
    return true;
  }
  OutputComposition(command);
  return true;
}

bool Session::Delete(commands::Command* command) {
  return DeleteReadingCharacter(command, DeleteDirection::kForward);
}

bool Session::Backspace(commands::Command* command) {
  return DeleteReadingCharacter(command, DeleteDirection::kBackward);
}

bool Session::DeleteReadingCharacter(commands::Command* command,
                                     DeleteDirection direction) {
  const bool backward = direction == DeleteDirection::kBackward;
  ClearPendingRerankedPreeditCommitAfterConvertCancel();
  command->mutable_output()->set_consumed(true);

  PrepareReadingEdit(ReadingEdit::kDelete);
  if (backward) {
    context_->mutable_composer()->Backspace();
  } else {
    context_->mutable_composer()->Delete();
  }
  ClearUndoForCompositionEdit();
  if (context_->composer().Empty()) {
    ClearLiveConversionText();
    SetStateToPredompositionAndCancel(context_.get());
    Output(command);
  } else {
    OutputEditedReading(command, ReadingEdit::kDelete);
  }
  return true;
}

bool Session::LeavePredictionForSegments(commands::Command* command,
                                         bool focus_last) {
  if (!(context_->state() & ImeContext::CONVERSION) ||
      !context_->use_live_conversion() ||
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
  context_->mutable_converter()->SegmentWidthExpand(context_->composer(),
                                                    context_->client_context());
  Output(command);
  return true;
}

bool Session::SegmentWidthShrink(commands::Command* command) {
  if (!(context_->state() & (ImeContext::CONVERSION))) {
    return DoNothing(command);
  }
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->SegmentWidthShrink(context_->composer(),
                                                    context_->client_context());
  Output(command);
  return true;
}

bool Session::ReportBug(commands::Command* command) {
  return DoNothing(command);
}

bool Session::ConvertNext(commands::Command* command) {
  command->mutable_output()->set_consumed(true);
  context_->mutable_converter()->CandidateNext(context_->composer(),
                                               context_->client_context());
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

bool Session::ConvertCancel(commands::Command* command) {
  command->mutable_output()->set_consumed(true);

  MaybeSetPendingRerankedPreeditCommitAfterConvertCancel();
  ClearLiveConversionState();
  // Back to the reading: no text is shown that could turn Zenz's fix down.
  zenz_rejection_reverted_.reset();

  SetSessionState(ImeContext::COMPOSITION, context_.get());
  context_->mutable_converter()->Cancel();
  if (Suggest(command->input())) {
    Output(command);
  } else {
    OutputComposition(command);
  }
  return true;
}

bool Session::PredictAndConvert(commands::Command* command,
                                bool keep_live_on_failure) {
  if (!IsZenzAllowedForInput()) {
    // Tab also navigates an explicit conversion under the default bindings.
    // Keep that function in a password field without starting prediction.
    if (!live_conversion_active_ &&
        context_->state() == ImeContext::CONVERSION &&
        context_->converter().CheckState(
            EngineConverterInterface::CONVERSION)) {
      return ConvertNext(command);
    }
    return DoNothing(command);
  }
  if (FocusDisplayedPassiveSuggestion(command)) {
    return true;
  }

  if (keep_live_on_failure && context_->state() == ImeContext::CONVERSION &&
      live_conversion_active_) {
    // Do not replace the displayed live choice or its running check unless
    // prediction succeeds. Start fresh so an older prefix's suggestions
    // cannot be expanded as the current reading's predictions.
    auto prediction_context = std::make_unique<ImeContext>(*context_);
    prediction_context->mutable_converter()->Cancel();
    SetSessionState(ImeContext::COMPOSITION, prediction_context.get());
    if (!prediction_context->mutable_converter()->Predict(
            prediction_context->composer(),
            prediction_context->client_context())) {
      return OutputShownLiveConversion(command);
    }
    // Tab drops the visible correction without recording a rejection.
    AcceptCandidateSelection(command);
    context_ = std::move(prediction_context);
    SetSessionState(ImeContext::CONVERSION, context_.get());
    Output(command);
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

  AnnotateConversionPreedit(*context_, live_conversion_active_,
                            command->mutable_output());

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

bool Session::TabEntersPredictions() const {
  if (!IsZenzAllowedForInput()) {
    return false;  // PredictAndConvert() does nothing in such a field.
  }
  commands::KeyEvent tab;
  tab.set_special_key(commands::KeyEvent::TAB);
  if (context_->state() == ImeContext::COMPOSITION) {
    keymap::CommandSequence sequence;
    keymap::CompositionState::Commands command;
    return ResolveCompositionBinding(tab, &sequence) && sequence.size() == 1 &&
           context_->GetKeyMapManager().ResolveCompositionCommandName(
               sequence.front(), &command) &&
           command == keymap::CompositionState::PREDICT_AND_CONVERT;
  }
  if (context_->state() != ImeContext::CONVERSION) {
    return false;
  }
  const ConversionBinding binding =
      ResolveConversionBinding(tab, tab, /*toggle_hiragana_katakana=*/false);
  return binding.sequence.size() == 1 &&
         binding.first == keymap::ConversionState::PREDICT_AND_CONVERT;
}

// The text to compare is known only after FillLiveDisplay, pending checks
// and spelling adjustments. Change the owning list, not just the pixels:
// Tab, clicks and the direct-commit key must see the same first row.
void Session::ProjectPassiveSuggestions(commands::Output* output) {
  if (!port::IsMacos() || !output->has_preedit() ||
      !IsPassiveLiveSuggestionCandidateWindow(output->candidate_window())) {
    return;
  }
  ImeContext* owner =
      live_conversion_active_ ? live_suggestion_.context.get() : context_.get();
  if (!owner ||
      !owner->converter().CheckState(EngineConverterInterface::SUGGESTION)) {
    return;
  }
  if (owner->mutable_converter()->ProjectSuggestions(
          output->preedit(),
          context_->composer().GetPendingRomanInputLength() != 0)) {
    if (!owner->converter().CheckState(EngineConverterInterface::SUGGESTION)) {
      if (live_conversion_active_) live_suggestion_ = {};
      output->clear_candidate_window();
      output->clear_all_candidate_words();
      return;
    }
    commands::Output projected;
    owner->converter().FillOutput(owner->composer(), &projected);
    if (live_conversion_active_) {
      live_suggestion_.candidate_window = projected.candidate_window();
    } else {
      output->mutable_all_candidate_words()->Swap(
          projected.mutable_all_candidate_words());
    }
    output->mutable_candidate_window()->Swap(
        projected.mutable_candidate_window());
  }
  if (owner->converter().OnlyRepeatedPreedit()) {
    output->clear_candidate_window();
    output->clear_all_candidate_words();
  }
}

void Session::MarkPredictionKey(commands::Output* output) const {
  if (!output->has_candidate_window() ||
      output->candidate_window().candidate_size() == 0 ||
      !IsPassiveLiveSuggestionCandidateWindow(output->candidate_window()) ||
      !TabEntersPredictions()) {
    return;
  }
  output->mutable_candidate_window()
      ->mutable_candidate(0)
      ->mutable_annotation()
      ->set_shortcut("tab");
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

void Session::CommitReadingWithPunctuation(const composer::Composer& before,
                                           uint64_t preceding_learning_id,
                                           commands::Command* command) {
  std::string key = context_->composer().GetQueryForConversion();
  std::string value = context_->composer().GetStringForSubmission();

  // Some clients send the punctuation without changing the restored reading.
  // Include it in the result, but learn only the text before the keypress.
  if (value == before.GetStringForSubmission()) {
    const std::string suffix = DirectCommitFallbackSuffixFromKeyEvent(
        context_->GetConfig(), command->input().key());
    if (!suffix.empty()) {
      key = absl::StrCat(before.GetQueryForConversion(), suffix);
      value.append(suffix);
    }
  }

  uint64_t learning = preceding_learning_id;
  if (const auto reranked =
          CommitPendingRerankedPreeditAfterConvertCancelForDirectCommit(
              before, command->input().context())) {
    ClearLiveConversionState();
    // The reranked reading is what this key commits: it replaces the
    // learning of the commit before.
    ResolveLearning(learning, LearningDisposition::kKeep);
    learning = *reranked;
  }
  CommitDirectlyHoldingLearning(key, value, learning, command);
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
    const commands::KeyEvent& key_event,
    const composer::Composer& composer) const {
  const config::Config& config = context_->GetConfig();

  if (!config.use_direct_commit()) {
    return false;
  }

  // Mutual exclusion guard. Even if both are accidentally enabled in config,
  // direct commit is disabled here.
  if (config.use_auto_conversion()) {
    return false;
  }

  if (!live_conversion_active_ &&
      !(context_->state() & (ImeContext::PRECOMPOSITION |
                             ImeContext::COMPOSITION))) {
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

  const size_t length = composer.GetLength();
  if (length == 0 || length != composer.GetCursor()) {
    return false;
  }

  const std::string preedit = composer.GetStringForPreedit();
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
    if (ZenzCheck() != nullptr &&
        (live_conversion_active_ || ZenzSpaceChecking())) {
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
      context_->composer().GetInputFieldType() != commands::Context::NORMAL ||
      !CanPersistPersonalization()) {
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
