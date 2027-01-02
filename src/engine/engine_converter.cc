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

// A class handling the converter on the session layer.

#include "engine/engine_converter.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <iterator>
#include <limits>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/strings/match.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/strings/strip.h"
#include "base/clock.h"
#include "base/port.h"
#include "base/strings/japanese.h"
#include "base/text_normalizer.h"
#include "base/util.h"
#include "base/vlog.h"
#include "composer/composer.h"
#include "composer/english_input_exceptions.h"
#include "config/config_handler.h"
#include "converter/attribute.h"
#include "converter/candidate.h"
#include "converter/converter_interface.h"
#include "converter/segments.h"
#include "engine/candidate_deletion.h"
#include "engine/candidate_list.h"
#include "engine/contextual_candidate_reranker.h"
#include "engine/engine_converter_interface.h"
#include "engine/engine_output.h"
#include "engine/pinned_candidate_store.h"
#include "engine/retry_segment.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "protocol/passive_suggestion.h"
#include "request/conversion_request.h"
#include "rewriter/kana_slot_rewriter.h"
#include "transliteration/transliteration.h"
#include "zenz/kana_stem.h"

namespace mozc {
namespace engine {
namespace {

using ::mozc::commands::Request;
using ::mozc::config::Config;

bool HasSegmentHistoryMatch(const Segment& part);
void RankImmediateLive(Segments* segments, const composer::ComposerData& input);

constexpr uint32_t kFromUser =
    converter::Attribute::USER_DICTIONARY |
    converter::Attribute::USER_SEGMENT_HISTORY_REWRITER |
    converter::Attribute::USER_HISTORY_PREDICTION;

bool IsAsciiDigit(char c) { return c >= '0' && c <= '9'; }

bool MatchesPin(const converter::Candidate& candidate,
                absl::string_view reading, absl::string_view value) {
  return candidate.key == reading && candidate.value == value &&
         !(candidate.attributes & converter::Attribute::COMMAND_CANDIDATE) &&
         candidate.effective_converted_segment_count() == 1;
}

bool SameCandidateScope(const converter::Candidate& a,
                        const converter::Candidate& b) {
  return a.key == b.key && a.value == b.value &&
         a.effective_converted_segment_count() ==
             b.effective_converted_segment_count();
}

}  // namespace

// A single choice from the unchanged suffix, not a candidate list or a
// conversion snapshot. IDs can move or be aliases when the list is rebuilt.
struct EngineConverter::RemainingFocus {
  ReadingRange reading;
  int id;
  std::vector<size_t> key_sizes;
  converter::Candidate candidate;

  bool MatchesCandidate(const Segment& segment, int index) const {
    if (!segment.is_valid_index(index) || (id < 0) != (index < 0)) return false;
    const auto& other = segment.candidate(index);
    // Do not substitute a candidate with the same display but a different
    // reading, origin or learning policy. Scores and labels are not choices.
    const auto origin = [](const converter::Candidate& item) {
      const auto& value = item.typing_correction_origin;
      return value ? std::make_optional(std::tuple(
                         value->source, value->revision, value->compound))
                   : std::nullopt;
    };
    const auto correction_scope = [](const converter::Candidate& item) {
      const auto& scope = item.typing_correction_scope;
      return scope ? std::make_optional(std::tuple(scope->key_bytes,
                                                   scope->reading_bytes,
                                                   scope->value_bytes))
                   : std::nullopt;
    };
    return SameCandidateScope(candidate, other) &&
           candidate.content_key == other.content_key &&
           candidate.content_value == other.content_value &&
           candidate.lid == other.lid && candidate.rid == other.rid &&
           candidate.attributes == other.attributes &&
           candidate.ranking_constraints == other.ranking_constraints &&
           candidate.style == other.style &&
           candidate.category == other.category &&
           candidate.reading_correction == other.reading_correction &&
           candidate.corrected_reading == other.corrected_reading &&
           candidate.inner_segment_boundary == other.inner_segment_boundary &&
           origin(candidate) == origin(other) &&
           correction_scope(candidate) == correction_scope(other);
  }

  std::optional<int> Find(const EngineConverter& owner, size_t index) const {
    const Segments& segments = owner.segments_;
    if (index >= segments.conversion_segments_size() ||
        key_sizes.size() > segments.conversion_segments_size() - index ||
        owner.ReadingFor(index, key_sizes.size()) != reading) {
      return std::nullopt;
    }
    // Partial commit must also preserve each original split.
    for (size_t i = 0; i < key_sizes.size(); ++i) {
      if (segments.conversion_segment(index + i).key_len() != key_sizes[i]) {
        return std::nullopt;
      }
    }
    const Segment& segment = segments.conversion_segment(index);
    if (MatchesCandidate(segment, id)) return id;
    std::optional<int> match;
    const int from =
        id < 0 ? -static_cast<int>(segment.meta_candidates_size()) : 0;
    const int to = id < 0 ? 0 : segment.candidates_size();
    for (int i = from; i < to; ++i) {
      if (!MatchesCandidate(segment, i)) continue;
      if (match) return std::nullopt;
      match = i;
    }
    return match;
  }
};

namespace {

std::optional<std::string> DecimalDigits(absl::string_view text) {
  char32_t first;
  if (!Util::SplitFirstChar32(text, &first, nullptr) ||
      !((first >= U'0' && first <= U'9') ||
        (first >= U'０' && first <= U'９'))) {
    return std::nullopt;
  }
  std::string digits = japanese::FullWidthAsciiToHalfWidthAscii(text);
  if (digits.empty() ||
      !std::all_of(digits.begin(), digits.end(), IsAsciiDigit)) {
    return std::nullopt;
  }
  return digits;
}

// Choose a whole candidate before exposing the new boundary. Never shorten
// just its count: the surface, key and the converter's merge must agree.
void SelectCandidateWithinSpan(Segment& segment, size_t max_span) {
  segment.ReleaseInvalidFixedValue(max_span);
  if (segment.segment_type() == Segment::FIXED_VALUE) return;
  // An automatic replacement must not select a command or a choice
  // reserved for explicit selection, even if it is now first.
  for (size_t i = 0; i < segment.candidates_size(); ++i) {
    const auto& candidate = segment.candidate(i);
    if (candidate.effective_converted_segment_count() > max_span) continue;
    if ((candidate.attributes & converter::Attribute::COMMAND_CANDIDATE) ||
        (candidate.ranking_constraints & converter::RankingConstraint::NO_TOP)) {
      continue;
    }
    if (i != 0) segment.move_candidate(i, 0);
    return;
  }
  // Without an eligible replacement, keep the reading editable without
  // learning an artificial choice or losing the alternatives.
  auto* reading = segment.push_front_candidate();
  reading->key = reading->content_key = std::string(segment.key());
  reading->value = reading->content_value = reading->key;
  reading->attributes = converter::Attribute::NO_LEARNING;
}

void RespectFocusBoundary(Segments& segments, size_t focus) {
  for (size_t i = 0; i < focus;) {
    Segment& segment = *segments.mutable_conversion_segment(i);
    SelectCandidateWithinSpan(segment, focus - i);
    i += segment.candidate(0).effective_converted_segment_count();
  }
}

bool IsStandalonePostalCode(absl::string_view key) {
  if (key.size() == 7) {
    return std::all_of(key.begin(), key.end(), IsAsciiDigit);
  }
  if (key.size() != 8 || key[3] != '-') {
    return false;
  }
  for (size_t i = 0; i < key.size(); ++i) {
    if (i != 3 && !IsAsciiDigit(key[i])) {
      return false;
    }
  }
  return true;
}

// This runs after all converter and contextual reranking. Keep a literal
// numeral top-ranked within each postal-code segment, including in sentences.
// Never manufacture a candidate using an address candidate's POS IDs.
void PreferStandalonePostalLiteral(const composer::Composer& composer,
                                   Segments* segments) {
  const std::string full_query = composer.GetQueryForConversion();
  for (Segment& segment : segments->conversion_segments()) {
    const std::string key(segment.key());
    if (!IsStandalonePostalCode(key) || segment.candidates_size() == 0) {
      continue;
    }
    const bool whole_input =
        segments->conversion_segments_size() == 1 && key == full_query;
    const std::string preedit = whole_input ? composer.GetStringForPreedit()
                                           : std::string();
    const std::string fullwidth =
        japanese::HalfWidthAsciiToFullWidthAscii(key);
    bool promoted = false;
    for (const std::string& value : {preedit, key, fullwidth}) {
      if (value.empty()) {
        continue;
      }
      for (int i = 0; i < segment.candidates_size(); ++i) {
        if (segment.candidate(i).value == value) {
          segment.move_candidate(i, 0);
          promoted = true;
          break;
        }
      }
      if (promoted) {
        break;
      }
      for (size_t i = 0; i < segment.meta_candidates_size(); ++i) {
        if (segment.meta_candidate(i).value == value) {
          segment.move_candidate(-static_cast<int>(i) - 1, 0);
          promoted = true;
          break;
        }
      }
      if (promoted) {
        break;
      }
    }
  }
}

absl::string_view GetCandidateShortcuts(
    config::Config::SelectionShortcut selection_shortcut) {
  // Keyboard shortcut for candidates.
  constexpr absl::string_view kShortcut123456789 = "123456789";
  constexpr absl::string_view kShortcutASDFGHJKL = "asdfghjkl";
  constexpr absl::string_view kNoShortcut = "";

  absl::string_view shortcut = kNoShortcut;
  switch (selection_shortcut) {
    case config::Config::SHORTCUT_123456789:
      shortcut = kShortcut123456789;
      break;
    case config::Config::SHORTCUT_ASDFGHJKL:
      shortcut = kShortcutASDFGHJKL;
      break;
    case config::Config::NO_SHORTCUT:
      break;
    default:
      LOG(WARNING) << "Unknown shortcuts type: " << selection_shortcut;
      break;
  }
  return shortcut;
}

// Candidate-only exceptions describe the *whole typed token*. The normal
// suggestion key may trim its final unresolved Roman consonant; that turns
// "chatgpt" into a partial Japanese query and loses the spelling candidate.
const composer::EnglishInputExceptions::Entry* ExactCandidateOnlyRule(
    const composer::Composer& composer, const config::Config& config,
    const commands::Request& request) {
  if (!config.enable_english_input_exceptions() ||
      config.preedit_method() != config::Config::ROMAN ||
      request.special_romanji_table() != commands::Request::DEFAULT_TABLE ||
      composer.suppress_language_aware_raw_input() ||
      composer.GetInputMode() != transliteration::HIRAGANA ||
      composer.GetInputFieldType() == commands::Context::PASSWORD ||
      composer.GetCursor() != composer.GetLength()) {
    return nullptr;
  }
  const auto* rule = composer::EnglishInputExceptions::Find(
      config, composer.GetRawString());
  return rule != nullptr &&
                 rule->behavior() ==
                     composer::EnglishInputExceptions::Entry::CANDIDATE_ONLY
             ? rule
             : nullptr;
}

// Only the *automatic live presentation* is forbidden from choosing the
// English preferred spelling. Keep the converter running and preserve its
// best available Japanese candidate. Explicit Space conversion is unchanged.
bool PreferJapaneseOverCandidateOnlyEnglish(
    const composer::Composer& composer, const config::Config& config,
    const commands::Request& request, Segments* segments) {
  const auto* rule = ExactCandidateOnlyRule(composer, config, request);
  if (rule == nullptr || segments->conversion_segments_size() == 0) {
    return true;
  }
  Segment* first = segments->mutable_conversion_segment(0);
  if (first->candidates_size() == 0 ||
      first->candidate(0).value != rule->preferred()) {
    return true;
  }
  for (int i = 1; i < first->candidates_size(); ++i) {
    const auto& candidate = first->candidate(i);
    const Util::ScriptType script = Util::GetFirstScriptType(candidate.value);
    if (candidate.value != rule->preferred() &&
        (script == Util::HIRAGANA || script == Util::KATAKANA ||
         script == Util::KANJI) &&
        candidate.effective_converted_segment_count() == 1) {
      first->move_candidate(i, 0);
      return true;
    }
  }
  // No Japanese candidate: let Session retain the unconverted composition,
  // rather than displaying an English spelling the user did not select.
  return false;
}

// Calculate cursor offset for committed text.
int32_t CalculateCursorOffset(absl::string_view committed_text) {
  // If committed_text is a bracket pair, set the cursor in the middle.
  return Util::IsBracketPairText(committed_text) ? -1 : 0;
}
}  // namespace

struct EngineConverter::LearningContext {
  explicit LearningContext(std::shared_ptr<const ConverterInterface> owner)
      : converter(std::move(owner)), id(NextId()) {}
  ~LearningContext() { converter->EndLearningContext(id, LearningEnd::kNow); }

  static uint64_t NextId() {
    static std::atomic<uint64_t> next{1};
    return next.fetch_add(1, std::memory_order_relaxed);
  }

  const std::shared_ptr<const ConverterInterface> converter;
  uint64_t id;
};

EngineConverter::EngineConverter(
    std::shared_ptr<const ConverterInterface> converter)
    : EngineConverter(std::move(converter), composer::GetSharedDefaultRequest(),
                      config::ConfigHandler::GetSharedDefaultConfig()) {}

EngineConverter::EngineConverter(
    std::shared_ptr<const ConverterInterface> converter,
    std::shared_ptr<const commands::Request> request,
    std::shared_ptr<const Config> config)
    : EngineConverter(std::make_shared<LearningContext>(std::move(converter)),
                      std::move(request), std::move(config)) {}

EngineConverter::EngineConverter(
    std::shared_ptr<LearningContext> context,
    std::shared_ptr<const commands::Request> request,
    std::shared_ptr<const Config> config)
    : EngineConverterInterface(),
      converter_(context->converter),
      segments_(),
      incognito_segments_(),
      segment_index_(0),
      result_(),
      candidate_list_(true),
      request_(std::move(request)),
      state_(COMPOSITION),
      request_type_(ConversionRequest::CONVERSION),
      client_revision_(0),
      learning_context_(std::move(context)),
      candidate_list_visible_(false) {
  DCHECK(request_);
  DCHECK(converter_);
  DCHECK(config);
  conversion_preferences_.use_history = true;
  conversion_preferences_.request_suggestion = true;
  candidate_list_.set_page_size(request_->candidate_page_size());
  const bool live_conversion = config->use_live_conversion();
  SetConfig(std::move(config), live_conversion);
}

bool EngineConverter::CheckState(
    EngineConverterInterface::States states) const {
  return ((state_ & states) != NO_STATE);
}

bool EngineConverter::IsActive() const {
  return CheckState(SUGGESTION | PREDICTION | CONVERSION);
}

const ConversionPreferences& EngineConverter::conversion_preferences() const {
  return conversion_preferences_;
}

ConversionRequestBuilder EngineConverter::RequestBuilder(
    const commands::Context& context) const {
  ConversionRequestBuilder builder(learning_context_->id, context);
  builder.SetRequestView(*request_).SetConfigView(*config_);
  return builder;
}

ConversionRequest EngineConverter::MakeConversionRequest(
    const composer::Composer& composer, const commands::Context& context,
    const ConversionPreferences& preferences,
    bool without_side_effects) const {
  ConversionRequest::Options options;
  options.enable_user_history_for_conversion = preferences.use_history;
  options.without_side_effects = without_side_effects;
  options.request_type = ConversionRequest::CONVERSION;
  return RequestBuilder(context)
      .SetComposer(composer)
      .SetOptions(std::move(options))
      .Build();
}

bool EngineConverter::HasLiveChoices() const {
  return live_conversion_ && std::any_of(live_edits_.begin(), live_edits_.end(),
                                         [](const LiveEdit& edit) {
                                           return edit.IsExplicitChoice();
                                         });
}

EngineConverter::ReadingRange EngineConverter::ReadingFor(size_t index,
                                                          size_t span) const {
  const size_t begin = SegmentStart(index);
  ReadingRange reading{begin, begin, {}};
  const size_t limit =
      std::min(index + span, segments_.conversion_segments_size());
  for (size_t i = index; i < limit; ++i) {
    const Segment& segment = segments_.conversion_segment(i);
    reading.key.append(segment.key());
    reading.end += segment.key_len();
  }
  return reading;
}

bool EngineConverter::ReadingRange::Matches(const Segment& segment,
                                            size_t start) const {
  return begin == start && end == start + segment.key_len() &&
         key == segment.key();
}

bool EngineConverter::ReadingRange::Matches(absl::string_view reading) const {
  return Util::Utf8SubString(reading, begin, end - begin) == key;
}

void EngineConverter::RememberLiveChoice(int id) {
  if (!CheckState(CONVERSION)) {
    return;
  }
  // Restore as one editable segment. Preserve the learning signal normally
  // supplied by CommitSegmentValue when promoting a non-first candidate.
  converter::Candidate candidate =
      segments_.conversion_segment(segment_index_).candidate(id);
  const size_t span = candidate.effective_converted_segment_count();
  candidate.converted_segment_count = 1;
  if (id != 0) {
    candidate.attributes |= converter::Attribute::RERANKED;
  }
  RememberLiveEdit(
      segment_index_, span,
      LiveChoice{std::move(candidate), LiveChoice::Origin::kExplicit});
}

void EngineConverter::RememberLiveEdit(size_t index, size_t span,
                                       std::optional<LiveChoice> choice) {
  LiveEdit edit{ReadingFor(index, span), std::move(choice)};
  // A new spelling is not a new boundary operation. Carry the manual
  // boundary only if the old and new ranges are identical.
  edit.manual_boundary =
      !edit.choice ||
      std::any_of(live_edits_.begin(), live_edits_.end(),
                  [&](const LiveEdit& old) {
                    return old.manual_boundary && old.reading == edit.reading;
                  });
  std::erase_if(live_edits_, [&](const LiveEdit& old) {
    return old.reading.begin < edit.reading.end &&
           edit.reading.begin < old.reading.end;
  });
  if (edit.reading.key.empty() ||
      (edit.choice && (edit.choice->candidate.attributes &
                       converter::Attribute::COMMAND_CANDIDATE))) {
    return;
  }
  live_edits_.push_back(std::move(edit));
}

const EngineConverter::LiveEdit* EngineConverter::FindLiveEdit(
    const Segment& segment, size_t begin) const {
  for (const LiveEdit& edit : live_edits_) {
    if (edit.reading.Matches(segment, begin)) {
      return &edit;
    }
  }
  return nullptr;
}

bool EngineConverter::IsExplicitLiveChoice(const Segment& segment,
                                           size_t begin) const {
  if (!live_conversion_ || segment.segment_type() != Segment::FIXED_VALUE ||
      segment.candidates_size() == 0) {
    return false;
  }
  const LiveEdit* edit = FindLiveEdit(segment, begin);
  if (!edit || !edit->IsExplicitChoice()) return false;
  const auto& shown = segment.candidate(0);
  const auto& chosen = edit->choice->candidate;
  return SameCandidateScope(shown, chosen);
}

void EngineConverter::RestoreLiveEdits(const ConversionRequest& request,
                                      Segments* segments) const {
  // New text can join an edited word to a neighbor or split it. Keep every
  // automatic boundary outside the edits. Only ask for another conversion
  // when a boundary actually changed.
  std::vector<size_t> original = {0};
  for (const Segment& segment : segments->conversion_segments()) {
    original.push_back(original.back() + segment.key_len());
  }
  std::vector<size_t> boundaries = original;
  for (const LiveEdit& edit : live_edits_) {
    if (!edit.reading.Matches(request.key())) {
      continue;
    }
    std::erase_if(boundaries, [&](size_t pos) {
      return edit.reading.begin < pos && pos < edit.reading.end;
    });
    boundaries.push_back(edit.reading.begin);
    boundaries.push_back(edit.reading.end);
  }
  std::sort(boundaries.begin(), boundaries.end());
  boundaries.erase(std::unique(boundaries.begin(), boundaries.end()),
                   boundaries.end());
  if (boundaries != original) {
    std::vector<uint8_t> sizes;
    for (size_t i = 1; i < boundaries.size(); ++i) {
      const size_t length = boundaries[i] - boundaries[i - 1];
      if (length > std::numeric_limits<uint8_t>::max()) {
        return;
      }
      sizes.push_back(static_cast<uint8_t>(length));
    }
    const bool resized = segments->resized();
    if (!converter_->ResizeSegments(segments, request, 0, sizes)) {
      return;
    }
    // Restoration itself is not a new boundary edit.
    segments->set_resized(resized);
  }

  // Work backwards so that a multi-segment automatic candidate cannot
  // hide a manual boundary. It remains selectable in the list.
  size_t offset = original.back();
  size_t next_edit = segments->conversion_segments_size();
  for (size_t i = next_edit; i-- > 0;) {
    Segment* segment = segments->mutable_conversion_segment(i);
    offset -= segment->key_len();
    const LiveEdit* edit = FindLiveEdit(*segment, offset);
    const bool edited = edit != nullptr;
    const size_t max_span = edited ? 1 : next_edit - i;
    if (edited) next_edit = i;
    if (!edited || !edit->choice) {
      SelectCandidateWithinSpan(*segment, max_span);
      continue;
    }
    const auto& candidate = edit->choice->candidate;
    for (size_t j = 0; j < segment->candidates_size(); ++j) {
      if (segment->candidate(j).effective_converted_segment_count() == 1 &&
          segment->candidate(j).value == candidate.value) {
        segment->erase_candidate(j);
        break;
      }
    }
    *segment->push_front_candidate() = candidate;
    segment->set_segment_type(edit->IsExplicitChoice()
                                  ? Segment::FIXED_VALUE
                                  : Segment::FIXED_BOUNDARY);
  }
}

EngineConverter::RankingResult EngineConverter::FinishConversionRanking(
    const composer::Composer& composer, const commands::Context& context,
    const ConversionPreferences& preferences,
    const ConversionRequest& conversion_request, Segments* segments,
    const SurfacePrefixConstraint* applied) const {
  if (applied && preferences.checked_plan &&
      preferences.checked_plan->replay != SegmentReplay::kStandard &&
      !preferences.checked_plan->require_exact_replay)
    return RankingResult::kFailed;
  ContextualCandidateReranker contextual_candidate_reranker;
  contextual_candidate_reranker.Rerank(segments, context.preceding_text());
  if (preferences.prevent_candidate_only_english_auto_selection &&
      !PreferJapaneseOverCandidateOnlyEnglish(
          composer, conversion_request.config(), conversion_request.request(),
          segments)) {
    return RankingResult::kFailed;
  }
  // The numeric TOP1 override belongs to the ZIP feature. When that feature
  // is disabled, retain the converter's original ranking even in live mode.
  if (preferences.prefer_zipcode_literal_top &&
      conversion_request.options().use_zip_code_conversion) {
    PreferStandalonePostalLiteral(composer, segments);
  }

  if (preferences.rank_immediate_live && !applied &&
      !preferences.checked_plan && !HasLiveEdits() && !segments->resized() &&
      !segments->MatchesContextualChoice() &&
      !conversion_request.incognito_mode() && !context.is_private_input() &&
      context.input_field_type() == commands::Context::NORMAL &&
      conversion_request.composer().GetInputFieldType() ==
          commands::Context::NORMAL &&
      conversion_request.composer().source_text().empty() &&
      conversion_request.composer().GetHandwritingCompositions().empty() &&
      !conversion_request.config().presentation_mode()) {
    RankImmediateLive(segments, conversion_request.composer());
  }

  // Explicit user pin has higher priority than history, contextual reranking,
  // and the normal one-segment ranking.
  const auto lookup_pin = [&]() -> std::optional<std::string> {
    if (conversion_request.incognito_mode() ||
        segments->conversion_segments_size() != 1) {
      return std::nullopt;
    }
    return PinnedCandidateStore::Instance().Lookup(
        segments->conversion_segment(0).key());
  };
  auto pinned = lookup_pin();
  if (pinned) {
    Segment* segment = segments->mutable_conversion_segment(0);
    for (size_t i = 0; i < segment->candidates_size(); ++i) {
      if (MatchesPin(segment->candidate(i), segment->key(), *pinned)) {
        segment->move_candidate(i, 0);
        break;
      }
    }
  }
  if (HasLiveEdits()) {
    RestoreLiveEdits(conversion_request, segments);
    pinned = lookup_pin();
  }
  if (pinned && applied && preferences.checked_plan &&
      preferences.checked_plan->replay == SegmentReplay::kSingleKana)
    return RankingResult::kFailed;
  if (pinned) {
    const Segment& segment = segments->conversion_segment(0);
    if (segment.candidates_size() > 0 &&
        MatchesPin(segment.candidate(0), segment.key(), *pinned)) {
      if (applied && preferences.checked_plan &&
          preferences.checked_plan->require_exact_replay) {
        return RankingResult::kFailed;
      }
      return RankingResult::kPinned;
    }
  }
  if (applied && preferences.checked_plan) {
    // An unchanged segment can be restored even when absent from this
    // constrained result. A dictionary change (including suppression) must
    // invalidate that permission for both validation and replay on Space.
    const auto& plan = *preferences.checked_plan;
    if (!plan.dictionary.Current()) return RankingResult::kFailed;
    if (plan.homophone) {
      const auto& word = *plan.homophone;
      if (!plan.require_exact_replay || !plan.original.empty() ||
          !plan.changed.empty() || plan.restore_focus_source ||
          plan.replay != SegmentReplay::kStandard ||
          word.key != conversion_request.key() ||
          word.value != applied->prefix ||
          segments->conversion_segments_size() != 1 || HasLiveChoices())
        return RankingResult::kFailed;
      // Apply exactly the same single-word, reading, context and protection
      // checks as the original validation. Do not collect another batch.
      auto plain = preferences;
      plain.checked_plan.reset();
      const auto path = ExtractForCheck(plain, conversion_request, *segments,
                                        RankingResult::kRanked, false);
      return path && path->plain_homophone && path->value == word.value
                 ? RankingResult::kRanked
                 : RankingResult::kFailed;
    }
    if (plan.replay == SegmentReplay::kBoundaryShift) {
      absl::string_view reading = conversion_request.key();
      for (const auto& head : plan.original) {
        if (!absl::ConsumePrefix(&reading, head.key))
          return RankingResult::kFailed;
      }
      if (!reading.empty()) return RankingResult::kFailed;
    }
    const bool kept = PreserveCheckedSegments(plan, applied->prefix, segments);
    if ((!kept && plan.require_exact_replay) || !plan.dictionary.Current()) {
      return RankingResult::kFailed;
    }
  }
  return RankingResult::kRanked;
}

bool EngineConverter::Convert(const composer::Composer& composer,
                              const commands::Context& context,
                              const ConversionPreferences& preferences) {
  return ConvertInternal(composer, context, preferences, nullptr, nullptr);
}

bool EngineConverter::ConvertWithSurfacePrefix(
    const composer::Composer& composer, const commands::Context& context,
    const ConversionPreferences& preferences,
    const SurfacePrefixConstraint& constraint, SurfacePrefixOutcome* outcome) {
  return ConvertInternal(composer, context, preferences, &constraint, outcome);
}

bool EngineConverter::ConvertAndCaptureForCheck(
    const composer::Composer& composer, const commands::Context& context,
    const ConversionPreferences& preferences,
    std::optional<ConversionForCheck>* shown) {
  shown->reset();
  return ConvertInternal(composer, context, preferences, nullptr, nullptr,
                         HasLiveEdits() ? nullptr : shown);
}

bool EngineConverter::ConvertInternal(
    const composer::Composer& composer, const commands::Context& context,
    const ConversionPreferences& preferences,
    const SurfacePrefixConstraint* constraint, SurfacePrefixOutcome* outcome,
    std::optional<ConversionForCheck>* shown) {
  DCHECK(CheckState(COMPOSITION | SUGGESTION | CONVERSION));
  suggestion_prefix_size_ = 0;
  echo_ids_.clear();
  retired_prediction_ = false;
  if (outcome != nullptr) {
    *outcome = SurfacePrefixOutcome::kNotAsked;
  }

  DCHECK(request_);
  DCHECK(config_);
  request_type_ = ConversionRequest::CONVERSION;
  const ConversionRequest conversion_request = MakeConversionRequest(
      composer, context, preferences, /*without_side_effects=*/false);

  if (HasLiveEdits()) {
    // Changing the reading of an edited segment releases it permanently,
    // even if the same characters are later typed again.
    std::erase_if(live_edits_, [&](const LiveEdit& edit) {
      return !edit.reading.Matches(conversion_request.key());
    });
  } else {
    live_edits_.clear();
  }

  if (constraint != nullptr) {
    // Zenz's fix: the surface starts with the prefix, or Mozc's own
    // conversion is shown.
    // A replay must keep its original dictionary. Even without a saved
    // plan the prefix and its additional candidates must agree on one.
    const auto dictionary = preferences.checked_plan
                                ? preferences.checked_plan->dictionary
                                : DictionarySnapshot{};
    const auto* plan = preferences.checked_plan.get();
    std::optional<uint64_t> revision;
    if (plan && plan->homophone) {
      revision = plan->homophone->initial_revision;
      if (!revision) revision = ConversionRevision::Capture();
    }
    Segments fixed = segments_;
    SurfacePrefixOutcome applied = SurfacePrefixOutcome::kNotAsked;
    if (converter_->StartConversionWithSurfacePrefix(
            conversion_request, *constraint, &fixed, &applied) &&
        applied == SurfacePrefixOutcome::kApplied &&
        FinishConversionRanking(composer, context, preferences,
                                conversion_request, &fixed,
                                constraint) != RankingResult::kFailed &&
        MarkSurfacePrefixSegments(constraint->prefix, &fixed)) {
      // After the ranking: the prefix's candidates stay first.
      const bool homophone = plan && plan->homophone;
      const bool allowed =
          AddFreeCandidates(conversion_request, &fixed, homophone);
      // ResizeSegments may have overlapped a new suppression entry. Discard
      // the entire tentative list before publishing and convert normally.
      if (allowed &&
          (!homophone ||
           (revision && ConversionRevision::Current(*revision))) &&
          dictionary.Current() &&
          (!plan || !plan->ChecksPublication() ||
           Clock::GetAbslTime() < plan->publish_before)) {
        segments_ = std::move(fixed);
        if (outcome != nullptr) {
          *outcome = SurfacePrefixOutcome::kApplied;
        }
        return FinishStartedConversion();
      }
    }
    if (outcome != nullptr) {
      *outcome = applied == SurfacePrefixOutcome::kApplied
                     ? SurfacePrefixOutcome::kNoPath
                     : applied;
    }
  }

  if (!converter_->StartConversion(conversion_request, &segments_)) {
    LOG(WARNING) << "StartConversion() failed";
    ResetState(/*keep_live_edits=*/true);
    return false;
  }
  const RankingResult ranking = FinishConversionRanking(
      composer, context, preferences, conversion_request, &segments_);
  if (ranking == RankingResult::kFailed) {
    ResetState(/*keep_live_edits=*/true);
    return false;
  }
  if (shown && !constraint && !preferences.checked_plan &&
      !conversion_request.incognito_mode() && !HasLiveEdits() &&
      (segments_.conversion_segments_size() > 1 ||
       (segments_.conversion_segments_size() == 1 &&
        conversion_request.config().use_rinna_reranking() &&
        !context.preceding_text().empty()))) {
    for (const Segment& segment : segments_.conversion_segments()) {
      if (!segment.candidates_size()) return FinishStartedConversion();
      const auto& top = segment.candidate(0);
      if (top.key != segment.key() ||
          top.reading_correction !=
              converter::Candidate::ReadingCorrection::kNone ||
          (top.attributes & (converter::Attribute::SPELLING_CORRECTION |
                             converter::Attribute::TYPING_CORRECTION |
                             converter::Attribute::POST_CORRECTION))) {
        return FinishStartedConversion();
      }
    }
    *shown =
        ExtractForCheck(preferences, conversion_request, segments_, ranking,
                        /*collect_homophones=*/true);
    if (segments_.conversion_segments_size() == 1 && *shown &&
        (!(*shown)->plain_homophone || (*shown)->homophones.size() < 2))
      shown->reset();
  }
  return FinishStartedConversion();
}

bool EngineConverter::AddFreeCandidates(const ConversionRequest& request,
                                        Segments* segments,
                                        bool reject_history) const {
  // The user chooses among these as from any conversion: the word the fix
  // replaced is there to be picked (and the fix turned down).
  std::vector<uint8_t> sizes;
  for (const Segment& segment : segments->conversion_segments()) {
    const size_t length = Util::CharsLen(segment.key());
    if (length == 0 || length > std::numeric_limits<uint8_t>::max()) {
      return true;
    }
    sizes.push_back(static_cast<uint8_t>(length));
  }
  Segments free = *segments;
  if (sizes.empty() ||
      !converter_->ResizeSegments(&free, request, 0, sizes) ||
      free.conversion_segments_size() != segments->conversion_segments_size()) {
    return true;
  }
  for (size_t i = 0; i < sizes.size(); ++i) {
    Segment* segment = segments->mutable_conversion_segment(i);
    const Segment& added = free.conversion_segment(i);
    if (segment->candidates_size() == 0 || segment->key() != added.key()) {
      continue;
    }
    // Duplicate spellings and meta candidates disappear in the merge.
    // Respect history on both paths before dropping any evidence.
    if (reject_history && HasSegmentHistoryMatch(added)) return false;
    // The prefix's candidate, then the free conversion's in its order, then
    // the rest of the path's.
    std::vector<converter::Candidate> path;
    for (size_t j = 1; j < segment->candidates_size(); ++j) {
      path.push_back(segment->candidate(j));
    }
    segment->erase_candidates(1, segment->candidates_size() - 1);
    std::vector<std::string> values = {segment->candidate(0).value};
    const auto add = [&](const converter::Candidate& candidate) {
      if (std::find(values.begin(), values.end(), candidate.value) !=
          values.end()) {
        return;
      }
      values.push_back(candidate.value);
      *segment->push_back_candidate() = candidate;
    };
    for (size_t j = 0; j < added.candidates_size(); ++j) {
      add(added.candidate(j));
    }
    for (const converter::Candidate& candidate : path) {
      add(candidate);
    }
  }
  return true;
}

namespace {

bool CanReplay(const converter::Candidate& candidate, absl::string_view key) {
  return candidate.key == key && !candidate.value.empty() &&
         !(candidate.attributes & kFromUser) &&
         candidate.effective_converted_segment_count() == 1;
}

// A missing spelling may be inserted from the checked sentence. If present,
// move it without duplication, unless that would override a protected word.
std::optional<size_t> FindOriginalCandidate(
    const Segment& segment, const converter::Candidate& original) {
  for (size_t i = 1; i < segment.candidates_size(); ++i) {
    const auto& candidate = segment.candidate(i);
    if (candidate.value != original.value) continue;
    if (!CanReplay(candidate, original.key) ||
        !candidate.proper_noun_spans.empty()) {
      return std::nullopt;
    }
    return i;
  }
  return segment.candidates_size();
}

bool PlainReading(const converter::Candidate& word, absl::string_view key) {
  return CanReplay(word, key) &&
         word.user_dictionary_spans.empty() &&
         word.reading_correction ==
             converter::Candidate::ReadingCorrection::kNone &&
         !(word.attributes & (converter::Attribute::SPELLING_CORRECTION |
                              converter::Attribute::TYPING_CORRECTION |
                              converter::Attribute::POST_CORRECTION |
                              converter::Attribute::COMMAND_CANDIDATE));
}

bool PlainWord(const converter::Candidate& word, absl::string_view key) {
  return word.proper_noun_spans.empty() && PlainReading(word, key);
}

bool PlainContextRow(const converter::Candidate& row, absl::string_view key) {
  using converter::Attribute;
  constexpr uint32_t excluded =
      Attribute::CONTEXT_SENSITIVE | Attribute::RERANKED |
      Attribute::NO_MODIFICATION | Attribute::TYPING_COMPLETION |
      Attribute::PARTIALLY_KEY_CONSUMED;
  if (!PlainWord(row, key) || !row.corrected_reading.empty() ||
      row.typing_correction_origin || row.typing_correction_scope ||
      row.segment_history_match || row.collocation_id ||
      (row.attributes & excluded) ||
      (row.ranking_constraints & converter::RankingConstraint::NO_TOP))
    return false;

  bool kanji = false;
  for (ConstChar32Iterator it(row.value); !it.Done(); it.Next()) {
    const auto script = Util::GetScriptType(it.Get());
    if (script == Util::KANJI)
      kanji = true;
    else if (script != Util::HIRAGANA && script != Util::KATAKANA &&
             it.Get() != U'ー')
      return false;
  }
  return kanji;
}

bool PlainHomophone(const converter::Candidate& row, absl::string_view key) {
  return row.content_key == key && PlainContextRow(row, key);
}

// UserSegmentHistoryRewriter scores both ordinary and meta candidates.
bool HasSegmentHistoryMatch(const Segment& part) {
  for (const auto* row : part.candidates()) {
    if (row->segment_history_match) return true;
  }
  for (const auto& row : part.meta_candidates()) {
    if (row.segment_history_match) return true;
  }
  return false;
}

// A rule sees only this conversion's own words. In particular, neither
// HISTORY segments nor a previous key's client text may supply a missing side.
struct InitialContextRule {
  absl::string_view left;
  absl::string_view reading;
  absl::string_view right;
  absl::string_view kanji;
  bool recommendation = false;
  bool before_punctuation = false;
  absl::string_view following_reading = {};
};

bool PlainVerbReading(const Segment& part) {
  const auto& row = part.candidate(0);
  return PlainReading(row, part.key()) && !row.ReadsAsAnother() &&
         row.corrected_reading.empty() && !row.typing_correction_origin &&
         !row.typing_correction_scope &&
         !(row.attributes & (converter::Attribute::RERANKED |
                             converter::Attribute::NO_MODIFICATION)) &&
         !HasSegmentHistoryMatch(part);
}

bool PlainVerbNeighbor(const Segment& part) {
  return part.candidate(0).proper_noun_spans.empty() && PlainVerbReading(part);
}

bool FinalPunctuation(const Segments& segments, size_t index) {
  if (index + 1 != segments.conversion_segments_size()) return false;
  const auto& part = segments.conversion_segment(index);
  const auto key = part.key();
  return (key == "。" || key == "、" || key == "！" || key == "？") &&
         part.candidate(0).value == key && PlainVerbNeighbor(part);
}

// A match can end at a word boundary or before that word's particles,
// never in the middle of a compound such as 追加料金.
bool MatchesFollowing(const Segments& segments, size_t index,
                      const InitialContextRule& rule, size_t end) {
  absl::string_view right = rule.right;
  for (; !right.empty() && index < end; ++index) {
    const auto& part = segments.conversion_segment(index);
    const auto& row = part.candidate(0);
    // A verb's right context can include the beginning of a functional
    // suffix (気になった + のですが). Never split a compound's content.
    if (!rule.left.empty()) {
      if (!PlainVerbNeighbor(part) || row.content_value.empty()) return false;
      if (right.starts_with(row.content_value) && row.value.starts_with(right)) {
        // A further word can change the interpretation (入力した金額).
        return index + 1 == end || FinalPunctuation(segments, index + 1);
      }
    } else if (!rule.recommendation && row.content_value == right &&
               row.value.starts_with(right))
      return true;
    if (!absl::ConsumePrefix(&right, row.value)) return false;
  }
  if (!right.empty()) return false;
  if (!rule.recommendation) return true;

  // Distinguish a recommendation from 昨日…ほうが良かった or
  // 昨日…ほうがいいと言った. Check the remaining reading across segments.
  const auto matches_tail = [&](std::u32string_view tail) {
    bool at_end = false;
    for (size_t i = index; i < segments.conversion_segments_size(); ++i) {
      const auto key = segments.conversion_segment(i).key();
      for (ConstChar32Iterator it(key); !it.Done(); it.Next()) {
        if (std::u32string_view(U"。．.！？!?").find(it.Get()) !=
            std::u32string_view::npos) {
          at_end = true;
          continue;
        }
        if (at_end || tail.empty() || tail.front() != it.Get()) return false;
        tail.remove_prefix(1);
      }
    }
    return true;
  };
  return matches_tail(U"いいでしょうか") || matches_tail(U"いいですか");
}

// Preserve the existing first match, even if its candidate cannot move.
// A non-final verb is only a fallback after all original rules have run.
struct FollowingVerb {
  size_t index = 0;
  const InitialContextRule* rule = nullptr;
  absl::string_view ending;
  bool ambiguous = false;
};

bool MatchesInitialRule(const InitialContextRule& rule,
                        const Segments& segments, size_t index,
                        const zenz::HomophoneForm& form) {
  const auto key = segments.conversion_segment(index).key();
  if (rule.left.empty()) {
    return !rule.right.empty() && key == rule.reading &&
           MatchesFollowing(segments, index + 1, rule,
                            segments.conversion_segments_size());
  }
  // A verb's lookup key includes the first kana of the inflection.
  // Match the entire previous segment so クッキーを cannot match キーを.
  if (!index || form.ending.empty() ||
      segments.conversion_segment(index - 1).candidate(0).value != rule.left)
    return false;
  const auto stem_bytes = key.size() - form.ending.size();
  const auto first = Util::Utf8SubString(form.ending, 0, 1);
  return key.substr(0, stem_bytes + first.size()) == rule.reading;
}

const InitialContextRule* InitialStem(const Segments& segments, size_t index,
                                      absl::string_view& ending,
                                      FollowingVerb& fallback) {
  static constexpr InitialContextRule rules[] = {
#include "engine/initial_context_data.inc"
  };
  // Skip a run of identical readings with one prefix check. The table
  // need not be sorted and no index is built on the typing path.
  static constexpr auto next = [] {
    std::array<size_t, std::size(rules)> result{};
    size_t end = result.size();
    for (size_t i = result.size(); i > 0; --i) {
      result[i - 1] = end;
      if (i > 1 && rules[i - 2].reading != rules[i - 1].reading) end = i - 1;
    }
    return result;
  }();
  const auto& part = segments.conversion_segment(index);
  const auto key = part.key();
  const InitialContextRule* match = nullptr;
  std::optional<zenz::HomophoneForm> form;
  for (size_t i = 0; i < next.size();) {
    if (!key.starts_with(rules[i].reading)) {
      i = next[i];
      continue;
    }
    if (!form) {
      form = zenz::HomophoneForm::Parse(part.candidate(0).value);
      if (!form || !form->MatchesReading(key)) return nullptr;
      ending = form->ending;
    }
    const auto& rule = rules[i++];
    if (!MatchesInitialRule(rule, segments, index, *form)) continue;
    if (!rule.left.empty() && index + 1 < segments.conversion_segments_size()) {
      if (fallback.rule) {
        fallback.ambiguous = true;
      } else {
        fallback = {index, &rule, ending};
      }
      continue;
    }
    if (match && match->kanji != rule.kanji) return nullptr;
    match = &rule;
  }
  return match;
}

void ApplyInitialStem(Segment& part, absl::string_view ending,
                      const InitialContextRule& rule) {
  const auto wanted = rule.kanji;
  const auto& top = part.candidate(0);
  if (!PlainContextRow(top, part.key())) return;
  const size_t limit =
      std::min<size_t>(part.candidates_size(), zenz::kMaxHomophones);
  std::optional<size_t> selected;
  for (size_t j = 0; j < limit; ++j) {
    const auto& row = part.candidate(j);
    if (row.value.size() != wanted.size() + ending.size() ||
        !row.value.starts_with(wanted) || !row.value.ends_with(ending))
      continue;
    if (!PlainContextRow(row, part.key()) ||
        row.content_key != top.content_key ||
        row.functional_value() != top.functional_value())
      return;
    // Inflections may have several dictionary analyses with the same
    // spelling and split. Preserve their order and veto any protected row.
    if (selected) {
      if (rule.left.empty() ||
          row.content_value != part.candidate(*selected).content_value)
        return;
      continue;
    }
    selected = j;
  }
  // Only a real promotion needs a history scan or a pin-store lookup.
  if (!selected || !*selected || HasSegmentHistoryMatch(part) ||
      !PinnedCandidateStore::Instance().CaptureUnpinnedRevision(part.key()))
    return;
  // Keep the new default consistent with the history rewriter's marker.
  // Moving a candidate automatically is not a user's RERANKED selection.
  for (auto* candidate : part.candidates()) {
    candidate->attributes &= ~converter::Attribute::BEST_CANDIDATE;
  }
  part.move_candidate(*selected, 0);
  part.mutable_candidate(0)->attributes |=
      converter::Attribute::CONTEXT_SENSITIVE |
      converter::Attribute::BEST_CANDIDATE;
}

// A pending consonant can appear as a final segment of its own, or
// as ん in the last reading. Never trim literal Latin text or a fixed ん.
bool MatchesTyping(const Segments& segments, size_t start,
                   const InitialContextRule& rule,
                   const composer::ComposerData& input) {
  if (rule.following_reading.empty()) return false;
  size_t end = segments.conversion_segments_size();
  const auto& last = segments.conversion_segment(end - 1);
  const auto pending = input.GetPendingRomanInputLength();
  const bool pending_n = pending == 1 && last.key().ends_with("ん") &&
                         input.GetRawString().ends_with("n");
  const bool separate =
      pending && last.candidate(0).value == last.key() &&
      ((last.key().size() == pending && Util::IsLowerAscii(last.key())) ||
       (pending_n && last.key() == "ん"));
  if (separate) {
    if (!PlainVerbNeighbor(last)) return false;
    if (--end == start) return true;
    if (MatchesFollowing(segments, start, rule, end)) return true;
  }
  auto rest = rule.following_reading;
  for (size_t i = start; i < end; ++i) {
    const auto& part = segments.conversion_segment(i);
    // A partial reading (にゅう in にゅうりょく) may temporarily
    // yield a name. Do not consult its spelling or move that candidate.
    if (!PlainVerbReading(part)) return false;
    absl::string_view key = part.key();
    if (i + 1 == end && !separate && pending) {
      if (pending_n) {
        absl::ConsumeSuffix(&key, "ん");
      } else if (key.size() > pending &&
                 Util::IsLowerAscii(key.substr(key.size() - pending))) {
        key.remove_suffix(pending);
      }
    }
    if (!absl::ConsumePrefix(&rest, key)) return false;
  }
  // A complete reading needs the original spelling and boundary checks.
  return !rest.empty();
}

void RankImmediateLive(Segments* segments, const composer::ComposerData& input) {
  const size_t count = segments->conversion_segments_size();
  if (count < 2) return;
  for (const auto& part : segments->conversion_segments()) {
    if (part.segment_type() != Segment::FREE || !part.candidates_size()) return;
  }
  FollowingVerb fallback;
  for (size_t i = 0; i < count; ++i) {
    Segment& part = *segments->mutable_conversion_segment(i);
    if (part.candidates_size() < 2) continue;
    absl::string_view ending;
    const auto* match = InitialStem(*segments, i, ending, fallback);
    if (!match) continue;
    ApplyInitialStem(part, ending, *match);
    return;
  }
  if (!fallback.rule || fallback.ambiguous) return;
  const auto& rule = *fallback.rule;
  const size_t i = fallback.index;
  const bool punctuation =
      rule.before_punctuation && FinalPunctuation(*segments, i + 1);
  if (!punctuation &&
      (rule.right.empty() || (!MatchesFollowing(*segments, i + 1, rule, count) &&
                              !MatchesTyping(*segments, i + 1, rule, input))))
    return;
  if (!PlainVerbNeighbor(segments->conversion_segment(i - 1))) return;
  ApplyInitialStem(*segments->mutable_conversion_segment(i), fallback.ending, rule);
}

void CollectHomophones(const Segment& part, const zenz::HomophoneForm& form,
                       absl::string_view context,
                       std::vector<std::string>& words) {
  // The head already passed the same eligibility check. Test duplicates
  // only for the few eligible spellings we need, including earlier vetoes.
  const auto eligible = [&](size_t i) {
    const auto& row = part.candidate(i);
    if (!PlainHomophone(row, part.key())) return false;
    size_t first = 0;
    while (part.candidate(first).value != row.value) ++first;
    return first == i;
  };
  words.reserve(zenz::kMaxHomophones);
  words.push_back(part.candidate(0).value);
  size_t i = 1;
  for (; i < part.candidates_size() && words.size() < zenz::kMaxHomophones;
       ++i) {
    const auto& row = part.candidate(i);
    // Two-kanji checks retain competitors of other forms, as before.
    if (!form.IsKanjiPair() && zenz::HomophoneForm::Parse(row.value) != form)
      continue;
    if (eligible(i)) words.push_back(row.value);
  }

  // Let one lower-ranked compound compete on a shared kanji. Bound both
  // scans, including rejected dictionary entries, and keep dictionary order.
  constexpr size_t kSearchLimit = 4 * zenz::kMaxHomophones;
  const size_t end = std::min<size_t>(part.candidates_size(), kSearchLimit);
  if (i >= end || !form.IsKanjiPair() || words.size() != zenz::kMaxHomophones)
    return;
  absl::string_view rest = context;
  for (int n = 0; n < 8 && !rest.empty(); ++n) {
    char32_t c;
    if (!Util::SplitLastChar32(rest, &rest, &c)) return;
  }
  context.remove_prefix(rest.size());
  const auto shares_kanji = [&](absl::string_view word) {
    while (!word.empty()) {
      char32_t c;
      absl::string_view suffix;
      if (!Util::SplitFirstChar32(word, &c, &suffix)) return false;
      if (zenz::NonNumericKanji(c) &&
          context.find(word.substr(0, word.size() - suffix.size())) !=
              context.npos)
        return true;
      word = suffix;
    }
    return false;
  };
  if (shares_kanji(words.back())) return;
  for (; i < end; ++i) {
    const auto& value = part.candidate(i).value;
    if (zenz::HomophoneForm::Parse(value) == form &&
        shares_kanji(Util::Utf8SubString(value, 0, 1)) && eligible(i)) {
      words.back() = value;
      return;
    }
  }
}

bool SingleKana(const converter::Candidate& word, absl::string_view key) {
  return PlainWord(word, key) && Util::CharsLen(key) >= 4 &&
         Util::IsScriptType(key, Util::HIRAGANA) &&
         (word.value == key || word.value == japanese::HiraganaToKatakana(key));
}

bool ChangesSingleKanaStem(const converter::Candidate& word,
                           absl::string_view key) {
  return PlainWord(word, key) && word.key.starts_with(word.content_key) &&
         word.value.starts_with(word.content_value) &&
         !word.functional_key().empty() &&
         word.functional_key() == word.functional_value() &&
         zenz::ChangesKanaStem(word.content_key, word.content_value);
}

bool RerankConfigured(const Config& config) {
  return config.use_rinna_reranking() && config.use_zenz_live_correction();
}

}  // namespace

// Check the entire plan before moving anything. Only an unchanged position
// may recover its previous spelling. The converter must supply each edit.
bool EngineConverter::PreserveCheckedSegments(const CheckedSegmentPlan& plan,
                                              absl::string_view target,
                                              Segments* result) const {
  const size_t n = result->conversion_segments_size();
  const bool require_typed_reading =
      plan.require_exact_replay && RerankConfigured(*config_);
  if (plan.replay != SegmentReplay::kStandard &&
      (!require_typed_reading || plan.restore_focus_source))
    return false;
  if (plan.replay == SegmentReplay::kBoundaryShift) {
    // The plan holds the approved *post-shift* path. Matching the surface
    // alone would allow a different split. Never restore missing words here.
    if (n < 2 || n != plan.original.size() || !plan.changed.empty() ||
        HasLiveEdits() || result->MatchesContextualChoice())
      return false;
    for (size_t i = 0; i < n; ++i) {
      const auto& expected = plan.original[i];
      const Segment& part = result->conversion_segment(i);
      if (!part.candidates_size() || part.key().empty() ||
          part.key() != expected.key ||
          !CheckedSegmentPlan::IsBoundaryWord(expected))
        return false;
      const auto& head = part.candidate(0);
      if (!CanReplay(head, part.key()) ||
          !CheckedSegmentPlan::IsBoundaryWord(head) ||
          head.value != expected.value ||
          !absl::ConsumePrefix(&target, head.value))
        return false;
    }
    return target.empty();
  }
  if (plan.replay == SegmentReplay::kShortPair) {
    if (n != 2 || plan.original.size() != n || plan.changed.size() != 1)
      return false;
  } else if (plan.replay == SegmentReplay::kSingleKana) {
    if (n != 1 || plan.original.size() != 1 || plan.changed.size() != 1 ||
        plan.changed.front().first != 0)
      return false;
    const Segment& part = result->conversion_segment(0);
    if (!part.candidates_size() || !SingleKana(plan.original[0], part.key()) ||
        !ChangesSingleKanaStem(part.candidate(0), part.key()))
      return false;
  } else if (plan.replay == SegmentReplay::kReplaceBoth) {
    if (n != 2 || plan.original.size() != n || plan.changed.size() != n ||
        plan.changed[0].first != 0 || plan.changed[1].first != 1)
      return false;
  } else if (n < 3) {
    return false;
  }
  if (plan.changed.empty() || plan.changed.size() > 3 || HasLiveEdits() ||
      result->MatchesContextualChoice()) {
    return false;
  }
  if (plan.replay == SegmentReplay::kJoinLastEdits) {
    if (plan.original.size() != n + 1) return false;
    const auto eligible = [](const converter::Candidate& c,
                             absl::string_view key) {
      return !key.empty() && CanReplay(c, key) && !c.ReadsAsAnother() &&
             c.user_dictionary_spans.empty() && c.proper_noun_spans.empty();
    };
    for (const auto& old : plan.original) {
      if (!eligible(old, old.key)) return false;
    }
    for (size_t i = 0; i < n; ++i) {
      const Segment& part = result->conversion_segment(i);
      if (!part.candidates_size()) return false;
      const auto& top = part.candidate(0);
      if (!eligible(top, part.key()) ||
          !plan.MatchesJoinedPath(i, part.key(), top.value) ||
          !target.starts_with(top.value))
        return false;
      target.remove_prefix(top.value.size());
    }
    return target.empty();
  }
  if (plan.original.size() != n) return false;
  std::vector<std::pair<size_t, size_t>> restore;
  size_t changed = 0;
  for (size_t i = 0; i < n; ++i) {
    const Segment& part = result->conversion_segment(i);
    if (part.candidates_size() == 0) return false;
    const auto& top = part.candidate(0);
    const auto& old = plan.original[i];
    if (!CanReplay(top, part.key()) || !CanReplay(old, part.key()) ||
        (require_typed_reading &&
         (top.ReadsAsAnother() || old.ReadsAsAnother()))) {
      return false;
    }
    // A selected name must already be the same dictionary path in this
    // segment. Never edit it or manufacture it by restoring a saved top.
    if (plan.require_exact_replay) {
      // An unselected temporary spelling can carry name metadata. Only
      // ordinary focus restores a checked non-name in its place. The edit
      // below must still be supplied by the converter without any name.
      const bool restore = plan.restore_focus_source && require_typed_reading &&
                           old.proper_noun_spans.empty() &&
                           old.value != top.value;
      if ((plan.restore_focus_source && !old.proper_noun_spans.empty()) ||
          !old.user_dictionary_spans.empty() ||
          !top.user_dictionary_spans.empty() ||
          (!restore && top.proper_noun_spans != old.proper_noun_spans) ||
          (!old.proper_noun_spans.empty() && top.value != old.value)) {
        return false;
      }
    } else if (!old.proper_noun_spans.empty()) {
      return false;
    }
    const auto edit = std::find_if(plan.changed.begin(), plan.changed.end(),
                                   [i](const auto& e) { return e.first == i; });
    const bool edited = edit != plan.changed.end();
    const auto& word = edited ? edit->second : old.value;
    if (!target.starts_with(word)) return false;
    target.remove_prefix(word.size());
    if (edited) {
      if (top.value != word || top.value == old.value ||
          !top.proper_noun_spans.empty()) {
        return false;
      }
      ++changed;
    } else if (old.value != top.value) {
      // A name on the discarded temporary top was never selected.
      auto index = FindOriginalCandidate(part, old);
      if (!index) return false;
      if (plan.require_exact_replay && *index < part.candidates_size() &&
          (!part.candidate(*index).user_dictionary_spans.empty() ||
           (require_typed_reading &&
            part.candidate(*index).ReadsAsAnother()))) {
        return false;
      }
      restore.emplace_back(i, *index);
    }
  }
  if (!target.empty() || changed != plan.changed.size()) return false;
  for (const auto& [i, index] : restore) {
    Segment* segment = result->mutable_conversion_segment(i);
    if (index < segment->candidates_size()) {
      segment->move_candidate(index, 0);
    } else {
      *segment->push_front_candidate() = plan.original[i];
    }
  }
  return true;
}

bool EngineConverter::MarkSurfacePrefixSegments(absl::string_view prefix,
                                                Segments* segments) const {
  // The surface must still start with the prefix after the ranking; full and
  // half width ASCII count as the same.
  const std::string folded =
      japanese::FullWidthAsciiToHalfWidthAscii(prefix);
  std::string value;
  for (const Segment& segment : segments->conversion_segments()) {
    if (segment.candidates_size() == 0) {
      return false;
    }
    absl::StrAppend(&value, japanese::FullWidthAsciiToHalfWidthAscii(
                                segment.candidate(0).value));
  }
  if (!absl::StartsWith(value, folded)) {
    return false;
  }
  // A prefix can include both the user's own choices and a Zenz correction.
  size_t covered = 0;
  size_t reading_offset = 0;
  for (Segment& segment : segments->conversion_segments()) {
    if (covered >= folded.size()) {
      break;
    }
    converter::Candidate* top = segment.mutable_candidate(0);
    if (!IsExplicitLiveChoice(segment, reading_offset)) {
      top->automatic_surface =
          segments->conversion_segments_size() == 1 &&
          !(top->attributes & converter::Attribute::NO_LEARNING) &&
          PlainWord(*top, segment.key()) && !top->ReadsAsAnother();
      top->attributes |= converter::Attribute::NO_LEARNING;
    }
    reading_offset += segment.key_len();
    covered +=
        japanese::FullWidthAsciiToHalfWidthAscii(top->value).size();
  }
  return true;
}

void EngineConverter::PlaceKanaCandidates(Segments::range segments) {
  // The rewriter placed the reading's kana; the steps after the rewriters
  // (corrections, ranking, the pin, Zenz's fix) may have pushed them off
  // the first page.
  if (request_->mixed_conversion()) {
    return;
  }
  const int page_size = request_->candidate_page_size();
  if (page_size <= 0) {
    return;
  }
  for (Segment& segment : segments) {
    KanaSlotRewriter::ApplyToSegment(static_cast<size_t>(page_size), &segment);
  }
}

bool EngineConverter::FinishStartedConversion() {
  PlaceKanaCandidates(segments_.conversion_segments());
  segment_index_ = 0;
  state_ = CONVERSION;
  // If TalkBack is enabled, the candidate list should be always visible to
  // propagate the candidate words to TalkBack. Otherwise, the candidate list
  // is not visible on the first conversion.
  candidate_list_visible_ = request_->is_a11y_talkback_enabled();
  UpdateCandidateList();
  InitializeSelectedCandidateIndices();
  return true;
}

namespace {

// The characters of a segment that are the user's word.  The user's word is
// the segment's content word (戻り値 of 戻り値の方): the words after it in
// the same segment are Mozc's and may be fixed.  A candidate the user pinned
// is theirs as a whole, and so is a segment whose content word cannot be
// placed in it.
std::pair<size_t, size_t> UserWordRange(const converter::Candidate& top,
                                        const size_t start, const size_t length,
                                        const bool whole_segment) {
  if (whole_segment || top.content_value.empty() ||
      top.content_value == top.value) {
    return {start, start + length};
  }
  const size_t at = top.value.find(top.content_value);
  if (at == std::string::npos ||
      top.value.find(top.content_value, at + 1) != std::string::npos) {
    return {start, start + length};
  }
  const size_t from =
      start + Util::CharsLen(absl::string_view(top.value).substr(0, at));
  return {from, from + Util::CharsLen(top.content_value)};
}

}  // namespace

std::optional<ConversionForCheck> EngineConverter::ConvertForCheck(
    const composer::Composer& composer, const commands::Context& context,
    const ConversionPreferences& preferences,
    const SurfacePrefixConstraint* constraint,
    SurfacePrefixOutcome* outcome) const {
  if (outcome != nullptr) {
    *outcome = SurfacePrefixOutcome::kNotAsked;
  }
  DCHECK(request_);
  DCHECK(config_);
  const ConversionRequest conversion_request = MakeConversionRequest(
      composer, context, preferences, /*without_side_effects=*/true);
  // The committed segments before the reading weigh on the conversion, as
  // in Convert().
  Segments segments = segments_;
  segments.clear_contextual_choice();
  const bool converted =
      constraint == nullptr
          ? converter_->StartConversion(conversion_request, &segments)
          : converter_->StartConversionWithSurfacePrefix(
                conversion_request, *constraint, &segments, outcome);
  if (!converted) {
    return std::nullopt;
  }
  const bool applied = outcome && *outcome == SurfacePrefixOutcome::kApplied;
  const RankingResult ranking = FinishConversionRanking(
      composer, context, preferences, conversion_request, &segments,
      applied ? constraint : nullptr);
  if (ranking == RankingResult::kFailed) {
    if (applied && preferences.checked_plan &&
        (preferences.checked_plan->require_exact_replay ||
         !preferences.checked_plan->dictionary.Current())) {
      *outcome = SurfacePrefixOutcome::kNoPath;
    }
    return std::nullopt;
  }
  // As on screen, a user edit wins over a conflicting Zenz prefix.
  if (HasLiveEdits() && constraint && applied &&
      !MarkSurfacePrefixSegments(constraint->prefix, &segments)) {
    *outcome = SurfacePrefixOutcome::kNoPath;
  }
  return ExtractForCheck(preferences, conversion_request, segments, ranking,
                         /*collect_homophones=*/constraint == nullptr);
}

std::optional<ConversionForCheck> EngineConverter::ExtractForCheck(
    const ConversionPreferences& preferences,
    const ConversionRequest& conversion_request, const Segments& segments,
    RankingResult ranking, bool collect_homophones) const {
  const bool contextual_choice = !conversion_request.incognito_mode() &&
                                 preferences.use_history &&
                                 segments.MatchesContextualChoice();
  ConversionForCheck result;
  const bool extended = Util::CharsLen(conversion_request.key()) >= 41;
  size_t chars = 0;
  size_t key_offset = 0;
  size_t reading_offset = 0;
  for (const Segment& segment : segments.conversion_segments()) {
    if (segment.candidates_size() == 0) {
      return std::nullopt;
    }
    const converter::Candidate& top = segment.candidate(0);
    const size_t length = Util::CharsLen(top.value);
    const bool whole_segment = ranking == RankingResult::kPinned ||
                               contextual_choice ||
                               IsExplicitLiveChoice(segment, reading_offset);
    if (segments.conversion_segments_size() == 1 && !whole_segment &&
        !preferences.checked_plan && PlainWord(top, segment.key()) &&
        top.corrected_reading.empty() && !top.typing_correction_origin &&
        !top.typing_correction_scope) {
      result.plain_single_word = true;
      const auto& left = conversion_request.context().preceding_text();
      if (!left.empty() && left.size() <= 32 && !top.segment_history_match &&
          !top.collocation_id && !conversion_request.incognito_mode() &&
          !conversion_request.context().is_private_input() &&
          !(top.attributes & converter::Attribute::CONTEXT_SENSITIVE) &&
          Util::CharsLen(segment.key()) <= 8) {
        for (size_t i = 1; i < segment.candidates_size(); ++i) {
          const auto& row = segment.candidate(i);
          if (!row.preceding_compound_id) continue;
          if (PlainWord(row, segment.key()) && !row.segment_history_match &&
              row.preceding_compound_id ==
                  converter::Candidate::PrecedingCompoundId(
                      left, segment.key(), top.value, row.value))
            result.preceding_compound = row.value;
          break;
        }
      }
    }
    if ((whole_segment || (top.attributes & kFromUser) != 0) && length > 0) {
      result.user_ranges.push_back(
          UserWordRange(top, chars, length, whole_segment));
    }
    for (const converter::ProperNounSpan& span : top.proper_noun_spans) {
      // As GetSelectedProperNounSpans: stale lexical metadata is not used.
      if (span.key.empty() || span.value.empty() ||
          span.key_offset > top.key.size() ||
          span.value_offset > top.value.size() ||
          top.key.compare(span.key_offset, span.key.size(), span.key) != 0 ||
          top.value.compare(span.value_offset, span.value.size(),
                            span.value) != 0) {
        continue;
      }
      converter::ProperNounSpan selected = span;
      selected.key_offset += key_offset;
      selected.value_offset += result.value.size();
      result.proper_nouns.push_back(std::move(selected));
    }
    // Replaying a checked path only needs the selected words and protection
    // metadata. Never offer its alternatives for another scoring pass.
    if (!preferences.checked_plan && segments.conversion_segments_size() >= 3) {
      auto& group = result.focus_groups.emplace_back();
      group.push_back(top.value);
      if (!whole_segment && !(top.attributes & kFromUser)) {
        for (size_t j = 1; j < segment.candidates_size() && j < 8; ++j) {
          const auto& candidate = segment.candidate(j);
          if (candidate.key == top.key && !(candidate.attributes & kFromUser)) {
            group.push_back(candidate.value);
          }
        }
      }
    }
    result.segments.push_back({std::string(segment.key()), top.value,
                               top.content_key, top.content_value, top.key});
    key_offset += result.segments.back().ReadingForCheck().size();
    reading_offset += segment.key_len();
    absl::StrAppend(&result.value, top.value);
    chars += length;
  }
  // Capture only an eligible source. A replay itself will not be rescored.
  // Single-word review keeps only the first two distinct spellings.
  // Ordinary focus still requires at least three segments.
  const bool rerank = RerankConfigured(conversion_request.config());
  const bool single = !preferences.checked_plan && rerank &&
                      segments.conversion_segments_size() == 1;
  if (single) {
    const auto& part = segments.conversion_segment(0);
    if (conversion_request.incognito_mode() || !result.user_ranges.empty() ||
        !result.proper_nouns.empty() || HasLiveEdits())
      return result;
    const auto& top = part.candidate(0);
    const auto& context = conversion_request.context();
    const auto form =
        result.plain_single_word && !context.preceding_text().empty()
            ? zenz::HomophoneForm::Parse(top.value)
            : std::nullopt;
    if (form && form->MatchesReading(part.key()) &&
        !context.is_private_input() &&
        !conversion_request.config().presentation_mode() &&
        context.input_field_type() == commands::Context::NORMAL &&
        conversion_request.composer().GetInputFieldType() ==
            commands::Context::NORMAL &&
        conversion_request.composer().source_text().empty() &&
        conversion_request.composer().GetHandwritingCompositions().empty() &&
        (!context.has_zenz_preceding_text() ||
         context.zenz_preceding_text() == context.preceding_text()) &&
        !segments.resized() && part.segment_type() == Segment::FREE &&
        part.key_len() >= 2 && part.key_len() <= 12 &&
        part.key() == conversion_request.key() &&
        Util::IsScriptType(part.key(), Util::HIRAGANA) &&
        PlainHomophone(top, part.key()) && !HasSegmentHistoryMatch(part) &&
        !PinnedCandidateStore::Instance().Lookup(part.key())) {
      result.plain_homophone = true;
      if (collect_homophones && result.preceding_compound.empty())
        CollectHomophones(part, *form, context.preceding_text(),
                          result.homophones);
    }
    if (!SingleKana(top, part.key()) ||
        PinnedCandidateStore::Instance().Lookup(part.key()))
      return result;
  }
  if (!preferences.checked_plan &&
      (single || !result.focus_groups.empty() ||
       (rerank && segments.conversion_segments_size() == 2)) &&
      result.user_ranges.empty() &&
      (extended || rerank || result.proper_nouns.empty()) && !HasLiveEdits()) {
    result.checked_heads.reserve(segments.conversion_segments_size());
    for (const Segment& part : segments.conversion_segments()) {
      if (!CanReplay(part.candidate(0), part.key())) {
        result.checked_heads.clear();
        break;
      }
      result.checked_heads.push_back(part.candidate(0));
    }
    if ((extended || rerank) && !result.checked_heads.empty()) {
      for (const Segment& part : segments.conversion_segments()) {
        auto& group = result.review_groups.emplace_back();
        const auto& top = part.candidate(0);
        group.push_back(top.value);
        if (!top.proper_noun_spans.empty()) continue;
        // Use the candidate list's first occurrence rule *before* filtering.
        // A protected or mismatched spelling still occupies its own rank.
        CandidateList visible;
        visible.AddCandidate(0, top.value);
        const size_t limit = single ? 2 : 10;
        for (size_t j = 1; j < part.candidates_size() && group.size() < limit;
             ++j) {
          const auto& candidate = part.candidate(j);
          visible.AddCandidate(j, candidate.value);
          if (visible.size() == group.size()) continue;
          if ((!single || ChangesSingleKanaStem(candidate, part.key())) &&
              CanReplay(candidate, part.key()) &&
              (!rerank || !candidate.ReadsAsAnother()) &&
              candidate.user_dictionary_spans.empty() &&
              candidate.proper_noun_spans.empty()) {
            group.push_back(candidate.value);
          } else {
            group.emplace_back();
          }
        }
      }
    }
  }
  return result;
}

bool EngineConverter::GetReadingText(absl::string_view source_text,
                                     std::string* reading) {
  DCHECK(reading);
  reading->clear();
  Segments reverse_segments;
  // TODO(team): Replace with StartReverseConversionForRequest()
  // once it is implemented.
  if (!converter_->StartReverseConversion(&reverse_segments, source_text)) {
    return false;
  }
  if (reverse_segments.segments_size() == 0) {
    LOG(WARNING) << "no segments from reverse conversion";
    return false;
  }
  for (const Segment& segment : reverse_segments) {
    if (segment.candidates_size() == 0) {
      LOG(WARNING) << "got an empty segment from reverse conversion";
      return false;
    }
    reading->append(segment.candidate(0).value);
  }
  return true;
}

namespace {
Attributes GetT13nAttributes(const transliteration::TransliterationType type) {
  Attributes attributes = NO_ATTRIBUTES;
  switch (type) {
    case transliteration::HIRAGANA:  // "ひらがな"
      attributes = HIRAGANA;
      break;
    case transliteration::FULL_KATAKANA:  // "カタカナ"
      attributes = (FULL_WIDTH | KATAKANA);
      break;
    case transliteration::HALF_ASCII:  // "ascII"
      attributes = (HALF_WIDTH | ASCII | ASIS);
      break;
    case transliteration::HALF_ASCII_UPPER:  // "ASCII"
      attributes = (HALF_WIDTH | ASCII | UPPER);
      break;
    case transliteration::HALF_ASCII_LOWER:  // "ascii"
      attributes = (HALF_WIDTH | ASCII | LOWER);
      break;
    case transliteration::HALF_ASCII_CAPITALIZED:  // "Ascii"
      attributes = (HALF_WIDTH | ASCII | CAPITALIZED);
      break;
    case transliteration::FULL_ASCII:  // "ａｓｃＩＩ"
      attributes = (FULL_WIDTH | ASCII | ASIS);
      break;
    case transliteration::FULL_ASCII_UPPER:  // "ＡＳＣＩＩ"
      attributes = (FULL_WIDTH | ASCII | UPPER);
      break;
    case transliteration::FULL_ASCII_LOWER:  // "ａｓｃｉｉ"
      attributes = (FULL_WIDTH | ASCII | LOWER);
      break;
    case transliteration::FULL_ASCII_CAPITALIZED:  // "Ａｓｃｉｉ"
      attributes = (FULL_WIDTH | ASCII | CAPITALIZED);
      break;
    case transliteration::HALF_KATAKANA:  // "ｶﾀｶﾅ"
      attributes = (HALF_WIDTH | KATAKANA);
      break;
    default:
      LOG(ERROR) << "Unknown type: " << type;
      break;
  }
  return attributes;
}

// Cycles ASCII (= Alphanumeric) cases to ASIS → UPPER → LOWER → CAPITALIZED.
// example:
//   "moZc": moZc (ASIS) → MOZC (UPPER) → mozc (LOWER) → Mozc (CAPITALIZED) →
//           moZc (ASIS) → ...
//
// If UPPER, LOWER, or CAPITALIZED is the same as ASIS, skip it and cycle to the
// next case.
// example:
//   "mozc": mozc (ASIS | LOWER) → MOZC (UPPER) → Mozc (CAPITALIZED) →
//           mozc (ASIS | LOWER) →
//   "MOZC": MOZC (ASIS | UPPER) → mozc (LOWER) → Mozc (CAPITALIZED) →
//           MOZC (ASIS | UPPER) →
//   "m": m (ASIS | LOWER) → M (UPPER | CAPACALIZED) → m (ASIS | LOWER) →
//   "M": M (ASIS | UPPER | CAPACALIZED) → m (LOWER) →
//        M (ASIS | UPPER | CAPACALIZED) →
void CycleAlphaCase(Attributes query_attr, CandidateList& candidate_list) {
  Attributes current_attr =
      candidate_list.GetDeepestFocusedCandidate().attributes();

  // If the current case is same as the user typed, move to the next case.
  if (current_attr & ASIS) {
    // The next case is basically UPPER.
    // However, if the ASIS is also UPPER, skip it and move to the LOWER case.
    query_attr |= ((current_attr & UPPER) ? LOWER : UPPER);
    candidate_list.MoveNextAttributes(query_attr);
    return;
  }

  // Move to the next case. If the next case is also ASIS, skip it as it's
  // already cycled before.
  // Try up to 3 times as there are 4 cases and avoid infinite loop.
  const Attributes base_query_attr = query_attr;
  for (int i = 0; i < 3; ++i) {
    // Set query_attr to the next case and move it.
    if (current_attr & UPPER) {
      query_attr = base_query_attr | LOWER;
    } else if (current_attr & LOWER) {
      query_attr = base_query_attr | CAPITALIZED;
    } else if (current_attr & CAPITALIZED) {
      query_attr = base_query_attr | ASIS;
    } else {  // nothing.
      query_attr = base_query_attr | UPPER;
    }
    candidate_list.MoveNextAttributes(query_attr);

    // If the next case is intentional ASIS, no need to skip it.
    if (query_attr & ASIS) {
      break;
    }

    const Attributes new_attr =
        candidate_list.GetDeepestFocusedCandidate().attributes();

    // If the next case is not ASIS, no need to skip it.
    if (!(new_attr & ASIS)) {
      break;
    }

    // This checks an edge case. Even if the next case is also ASIS,
    // but the next case is only available case, we should not skip it.
    // If all possible attributes are covered by the current and next cases,
    // it means the next case is only available case.
    const Attributes sum_attr = new_attr | current_attr;
    if ((sum_attr & ASIS) && (sum_attr & UPPER) && (sum_attr & LOWER) &&
        (sum_attr & CAPITALIZED)) {
      break;
    }

    // The new case also contains ASIS, skip it and get the next case.
    current_attr = new_attr;
  }
}
}  // namespace

bool EngineConverter::ConvertToTransliteration(
    const composer::Composer& composer, const commands::Context& context,
    const transliteration::TransliterationType type) {
  DCHECK(CheckState(COMPOSITION | SUGGESTION | PREDICTION | CONVERSION));
  if (CheckState(PREDICTION)) {
    // TODO(komatsu): A better way is to transliterate the key of the
    // focused candidate.  However it takes a long time.
    Cancel();
    DCHECK(CheckState(COMPOSITION));
  }

  Attributes query_attr =
      (GetT13nAttributes(type) &
       (HALF_WIDTH | FULL_WIDTH | ASCII | HIRAGANA | KATAKANA));

  if (CheckState(COMPOSITION | SUGGESTION)) {
    if (!Convert(composer, context)) {
      LOG(ERROR) << "Conversion failed";
      return false;
    }

    // TODO(komatsu): This is a workaround to transliterate the whole
    // preedit as a single segment.  We should modify
    // converter/converter.cc to enable to accept mozc::Segment::FIXED
    // from the session layer.
    if (segment_index_ + 1 != segments_.conversion_segments_size()) {
      size_t offset = 0;
      for (const Segment& segment :
           segments_.conversion_segments().drop(segment_index_ + 1)) {
        offset += segment.key_len();
      }
      ResizeSegmentWidth(composer, context, offset);
    }

    DCHECK(CheckState(CONVERSION));

    // The initial transliteration to ASCII is always as-is case.
    // e.g. もZc → moZc
    if (query_attr & ASCII) {
      query_attr |= ASIS;
    }
    candidate_list_.MoveToAttributes(query_attr);
  } else {
    DCHECK(CheckState(CONVERSION));
    Attributes current_attr =
        candidate_list_.GetDeepestFocusedCandidate().attributes();
    const Attributes common_attr = current_attr & query_attr;

    // Transliterations among half-width and full-width will keep the case.
    // e.g. Mozc → Ｍｏｚｃ
    if ((common_attr & ASCII) &&
        ((((query_attr & HALF_WIDTH) && (current_attr & FULL_WIDTH))) ||
         (((query_attr & FULL_WIDTH) && (current_attr & HALF_WIDTH))))) {
      query_attr |= (current_attr & (UPPER | LOWER | CAPITALIZED | ASIS));
    }

    if ((common_attr & ASCII) &&
        ((common_attr & HALF_WIDTH) || (common_attr & FULL_WIDTH))) {
      CycleAlphaCase(query_attr, candidate_list_);
    } else {
      candidate_list_.MoveNextAttributes(query_attr);
    }
  }
  candidate_list_visible_ = false;
  // Treat as top conversion candidate on usage stats.
  selected_candidate_indices_[segment_index_] = 0;
  replacement_.reset();
  SegmentFocus(GetCandidateIndexForConverter(segment_index_));
  return true;
}

bool EngineConverter::ConvertToHalfWidth(const composer::Composer& composer,
                                         const commands::Context& context) {
  DCHECK(CheckState(COMPOSITION | SUGGESTION | PREDICTION | CONVERSION));
  if (CheckState(PREDICTION)) {
    // TODO(komatsu): A better way is to transliterate the key of the
    // focused candidate.  However it takes a long time.
    Cancel();
    DCHECK(CheckState(COMPOSITION));
  }

  std::string composition;
  if (CheckState(COMPOSITION | SUGGESTION)) {
    composition = composer.GetStringForPreedit();
  } else {
    composition = GetSelectedCandidate(segment_index_).value;
  }

  // TODO(komatsu): make a function to return a logical sum of ScriptType.
  // If composition_ is "あｂｃ", it should be treated as Katakana.
  if (Util::ContainsScriptType(composition, Util::KATAKANA) ||
      Util::ContainsScriptType(composition, Util::HIRAGANA) ||
      Util::ContainsScriptType(composition, Util::KANJI) ||
      Util::IsKanaSymbolContained(composition)) {
    return ConvertToTransliteration(composer, context,
                                    transliteration::HALF_KATAKANA);
  } else {
    return ConvertToTransliteration(composer, context,
                                    transliteration::HALF_ASCII);
  }
}

bool EngineConverter::SwitchKanaType(const composer::Composer& composer,
                                     const commands::Context& context) {
  DCHECK(CheckState(COMPOSITION | SUGGESTION | PREDICTION | CONVERSION));
  if (CheckState(PREDICTION)) {
    // TODO(komatsu): A better way is to transliterate the key of the
    // focused candidate.  However it takes a long time.
    Cancel();
    DCHECK(CheckState(COMPOSITION));
  }

  Attributes attributes = NO_ATTRIBUTES;
  if (CheckState(COMPOSITION | SUGGESTION)) {
    if (!Convert(composer, context)) {
      LOG(ERROR) << "Conversion failed";
      return false;
    }

    // TODO(komatsu): This is a workaround to transliterate the whole
    // preedit as a single segment.  We should modify
    // converter/converter.cc to enable to accept mozc::Segment::FIXED
    // from the session layer.
    if (segments_.conversion_segments_size() != 1) {
      uint8_t offset = 0;
      for (size_t i = 0; i < segments_.conversion_segments_size(); ++i) {
        offset += segments_.conversion_segment(i).key_len();
      }
      DCHECK(request_);
      DCHECK(config_);
      const ConversionRequest conversion_request =
          RequestBuilder(context)
              .SetComposer(composer)
              .SetRequestType(ConversionRequest::CONVERSION)
              .Build();
      if (!converter_->ResizeSegments(&segments_, conversion_request, 0,
                                      {offset})) {
        LOG(WARNING) << "ResizeSegment failed for segments.";
        DLOG(WARNING) << segments_.DebugString();
      }
      UpdateCandidateList();
    }

    attributes = (FULL_WIDTH | KATAKANA);
  } else {
    const Attributes current_attributes =
        candidate_list_.GetDeepestFocusedCandidate().attributes();
    // "漢字" -> "かんじ" -> "カンジ" -> "ｶﾝｼﾞ" -> "かんじ" -> ...
    if (current_attributes & HIRAGANA) {
      attributes = (FULL_WIDTH | KATAKANA);
    } else if ((current_attributes & KATAKANA) &&
               (current_attributes & FULL_WIDTH)) {
      attributes = (HALF_WIDTH | KATAKANA);
    } else {
      attributes = HIRAGANA;
    }
  }

  DCHECK(CheckState(CONVERSION));
  candidate_list_.MoveNextAttributes(attributes);
  candidate_list_visible_ = false;
  // Treat as top conversion candidate on usage stats.
  selected_candidate_indices_[segment_index_] = 0;
  replacement_.reset();
  SegmentFocus(GetCandidateIndexForConverter(segment_index_));
  return true;
}

bool EngineConverter::Suggest(const composer::Composer& composer,
                              const commands::Context& context,
                              const ConversionPreferences& preferences) {
  DCHECK(CheckState(COMPOSITION | SUGGESTION));
  candidate_list_visible_ = false;

  // A passive suggestion can interrupt conversion while the same
  // composition is still being edited.
  ResetState(/*keep_live_edits=*/true);

  // If we are on a password field, suppress suggestion.
  if (!preferences.request_suggestion ||
      composer.GetInputFieldType() == commands::Context::PASSWORD) {
    return false;
  }

  // Initialize the conversion request and segments for suggestion.
  ConversionRequest::Options options;
  options.enable_user_history_for_conversion = preferences.use_history;
  segments_.clear_conversion_segments();

  const size_t cursor = composer.GetCursor();

  // We have four (2x2) conditions for
  // (use_prediction_candidate, use_partial_composition):
  // - (false, false): Original suggestion behavior on desktop.
  // - (false, true): Never happens.
  // - (true, false): Mobile suggestion with richer candidates through
  //                  prediction API.
  // - (true, true): Mobile suggestion with richer candidates through
  //                  prediction API, using partial composition text.
  const bool use_prediction_candidate = request_->mixed_conversion();
  const bool use_partial_composition =
      (cursor != composer.GetLength() && cursor != 0 &&
       request_->mixed_conversion());

  // Setup request based on the above two flags.
  options.use_actual_converter_for_realtime_conversion = true;
  if (use_partial_composition) {
    // Auto partial suggestion should be activated only when we use all the
    // composition.
    // Note: For now, use_partial_composition is only for mobile typing.
    SetRequestType(ConversionRequest::PARTIAL_PREDICTION, options);
  } else {
    options.create_partial_candidates = request_->auto_partial_suggestion();
    if (use_prediction_candidate) {
      SetRequestType(ConversionRequest::PREDICTION, options);
    } else {
      SetRequestType(ConversionRequest::SUGGESTION, options);
    }
  }

  DCHECK(config_);
  auto suggestion_builder = RequestBuilder(context);
  suggestion_builder.SetComposer(composer).SetOptions(std::move(options));
  if (!use_partial_composition && !use_prediction_candidate &&
      ExactCandidateOnlyRule(composer, *config_, *request_) != nullptr) {
    // The full conversion key includes the unresolved final Roman suffix.
    // Other suggestions must retain their original predictive trimming.
    suggestion_builder.SetKey(composer.GetQueryForConversion());
  }
  const ConversionRequest conversion_request = suggestion_builder.Build();

  // Start actual suggestion/prediction.
  bool result = converter_->StartPrediction(conversion_request, &segments_);
  if (!result) {
    MOZC_VLOG(1)
        << "Start(Partial?)(Suggestion|Prediction)ForRequest() returns no "
           "suggestions.";
    // Clear segments and keep the context
    converter_->CancelConversion(&segments_);
    return false;
  }

  // Fill incognito candidates if required.
  // The candidates are always from suggestion API
  // as richer results are not needed.
  if (request_->fill_incognito_candidate_words()) {
    ConversionRequest::Options incognito_options = conversion_request.options();
    incognito_options.enable_user_history_for_conversion = false;
    incognito_options.request_type = use_partial_composition
                                         ? ConversionRequest::PARTIAL_SUGGESTION
                                         : ConversionRequest::SUGGESTION;
    incognito_options.incognito_mode = true;
    const ConversionRequest incognito_conversion_request =
        ConversionRequestBuilder::From(conversion_request)
            .SetConfigView(*config_)
            .SetOptions(std::move(incognito_options))
            .Build();
    incognito_segments_.Clear();
    result = converter_->StartPrediction(incognito_conversion_request,
                                         &incognito_segments_);
    if (!result) {
      MOZC_VLOG(1)
          << "Start(Partial?)SuggestionForRequest() for incognito request "
             "returned no suggestions.";
      // TODO(noriyukit): Check if fall through here is ok.
    }
  }
  DCHECK_EQ(segments_.conversion_segments_size(), 1);

  // Copy current suggestions so that we can merge
  // prediction/suggestions later
  previous_suggestions_ = segments_.conversion_segment(0);
  echo_ids_.clear();

  // Overwrite the request type to SUGGESTION.
  // Without this logic, a candidate gets focused that is unexpected behavior.
  request_type_ = ConversionRequest::SUGGESTION;

  // TODO(komatsu): the next line can be deleted.
  segment_index_ = 0;
  state_ = SUGGESTION;
  UpdateCandidateList();
  candidate_list_visible_ = true;
  InitializeSelectedCandidateIndices();
  return true;
}

bool EngineConverter::IsOmittedSuggestion(int id) const {
  return id >= 0 && std::binary_search(echo_ids_.begin(), echo_ids_.end(),
                                       static_cast<size_t>(id));
}

bool EngineConverter::OnlyRepeatedPreedit() const {
  return CheckState(SUGGESTION) && !echo_ids_.empty() &&
         segments_.conversion_segments_size() == 1 &&
         echo_ids_.size() == segments_.conversion_segment(0).candidates_size();
}

bool EngineConverter::ProjectSuggestions(const commands::Preedit& preedit,
                                         bool pending) {
  if (!CheckState(SUGGESTION) || segments_.conversion_segments_size() != 1 ||
      request_->mixed_conversion()) {
    return false;
  }
  const Segment& segment = segments_.conversion_segment(0);
  std::vector<size_t> omitted;
  for (size_t i = 0; i < segment.candidates_size(); ++i) {
    const auto& row = segment.candidate(i);
    if ((row.attributes & (converter::Attribute::PARTIALLY_KEY_CONSUMED |
                           converter::Attribute::COMMAND_CANDIDATE)) == 0 &&
        row.effective_converted_segment_count() == 1 &&
        (commands::RepeatsPreedit(preedit, row.value) ||
         (pending && IsOmittedSuggestion(i)))) {
      omitted.push_back(i);
    }
  }
  // A held list can lose its last visible row to a pending suffix. An
  // earlier omission is not an exact match for the new text. Never promote
  // that stale list on Tab: request predictions for the current reading.
  if (pending && !omitted.empty() &&
      omitted.size() == segment.candidates_size() &&
      std::any_of(omitted.begin(), omitted.end(), [&](size_t i) {
        return !commands::RepeatsPreedit(preedit, segment.candidate(i).value);
      })) {
    InvalidatePredictions();
    return true;
  }
  if (echo_ids_ == omitted) return false;
  echo_ids_ = std::move(omitted);
  UpdateCandidateList();
  return true;
}

bool EngineConverter::IsEmptySegment(const Segment& segment) const {
  return ((segment.candidates_size() == 0) &&
          (segment.meta_candidates_size() == 0));
}

bool EngineConverter::Predict(const composer::Composer& composer,
                              const commands::Context& context,
                              const ConversionPreferences& preferences) {
  // TODO(komatsu): DCHECK should be
  // DCHECK(CheckState(COMPOSITION | SUGGESTION | PREDICTION));
  DCHECK(CheckState(COMPOSITION | SUGGESTION | CONVERSION | PREDICTION));
  ResetResult();

  // Keep the focused suggestion's provenance until a replacement candidate
  // list has actually been built. A failed expansion must not turn the held
  // suggestion into an unrelated prediction.
  // Initialize the segments and conversion_request for prediction
  ConversionRequest::Options options;
  options.enable_user_history_for_conversion = preferences.use_history;
  DCHECK(request_);
  DCHECK(config_);
  SetRequestType(ConversionRequest::PREDICTION, options);
  options.explicit_prediction = true;
  options.use_actual_converter_for_realtime_conversion = true;
  const ConversionRequest conversion_request =
      RequestBuilder(context)
          .SetComposerData(composer.CreateComposerDataForExplicitPrediction())
          .SetOptions(std::move(options))
          .Build();

  const bool predict_first =
      !CheckState(PREDICTION) && IsEmptySegment(previous_suggestions_);

  const bool predict_expand =
      (CheckState(PREDICTION) && !IsEmptySegment(previous_suggestions_) &&
       candidate_list_.size() > 0 && candidate_list_.focused() &&
       candidate_list_.focused_index() == candidate_list_.last_index());

  if (predict_expand) {
    // Expansion is speculative: preserve the held suggestion and its focused
    // candidate if the predictor fails or produces no usable candidates.
    // In particular, never rebuild CandidateList from an empty Segments.
    Segments expanded = segments_;
    expanded.clear_conversion_segments();
    if (!converter_->StartPredictionWithPreviousSuggestion(
            conversion_request, previous_suggestions_, &expanded) ||
        expanded.conversion_segments_size() != 1 ||
        expanded.conversion_segment(0).candidates_size() == 0) {
      return false;
    }
    if (suggestion_prefix_size_ != 0) {
      // Rewriting may change even an identical-looking row's consumption,
      // command or learning attributes. Keep the actual old rows as a prefix.
      const Segment& held = segments_.conversion_segment(0);
      Segment* fresh = expanded.mutable_conversion_segment(0);
      if (fresh->key() != held.key()) return false;
      Segment merged = held;
      for (const auto& row : fresh->candidates()) {
        bool duplicate = false;
        for (size_t i = 0; i < merged.candidates_size(); ++i) {
          if (!IsOmittedSuggestion(i) &&
              merged.candidate(i).value == row->value) {
            duplicate = true;
            break;
          }
        }
        if (!duplicate) *merged.add_candidate() = *row;
      }
      *fresh = std::move(merged);
      previous_suggestions_.clear();
    }
    segments_ = std::move(expanded);
  } else {
    segments_.clear_conversion_segments();
    if (predict_first) {
      if (!converter_->StartPredictionWithPreviousSuggestion(
              conversion_request, previous_suggestions_, &segments_)) {
        ResetState();
        return false;
      }
    } else {
      converter_->PrependCandidates(conversion_request, previous_suggestions_,
                                    &segments_);
    }
  }

  KeepSuggestionsFirst();

  if (!predict_expand) {
    suggestion_prefix_size_ = 0;
    echo_ids_.clear();
  }
  retired_prediction_ = false;
  segment_index_ = 0;
  state_ = PREDICTION;
  UpdateCandidateList();
  candidate_list_visible_ = true;
  InitializeSelectedCandidateIndices();
  return true;
}

void EngineConverter::KeepSuggestionsFirst() {
  if (segments_.conversion_segments_size() != 1) {
    return;
  }
  Segment* segment = segments_.mutable_conversion_segment(0);
  int place = 0;
  for (size_t i = 0; i < previous_suggestions_.candidates_size(); ++i) {
    const converter::Candidate& suggestion = previous_suggestions_.candidate(i);
    const int size = static_cast<int>(segment->candidates_size());
    for (int j = place; j < size; ++j) {
      const converter::Candidate& candidate = segment->candidate(j);
      if (candidate.key == suggestion.key &&
          candidate.value == suggestion.value) {
        segment->move_candidate(j, place);
        ++place;
        break;
      }
    }
  }
}

bool EngineConverter::MaybeExpandPrediction(const composer::Composer& composer,
                                            const commands::Context& context) {
  DCHECK(CheckState(PREDICTION | CONVERSION));

  // Expand the current suggestions and fill with Prediction results.
  if (!CheckState(PREDICTION) || IsEmptySegment(previous_suggestions_) ||
      !candidate_list_.focused() ||
      candidate_list_.focused_index() != candidate_list_.last_index()) {
    return true;
  }
  // A displayed suggestion can be held while a trailing romaji is pending.
  // Do not merge that stale list into a prediction for a different key.
  // On a matching key the original end-of-list expansion remains available.
  if (suggestion_prefix_size_ != 0 &&
      previous_suggestions_.key() != composer.GetQueryForPrediction()) {
    return true;
  }

  DCHECK(CheckState(PREDICTION));
  ResetResult();

  // Candidate indices and integer IDs are local to one prediction result.
  // Preserve the focused candidate by its reading and surface, rather than
  // interpreting an old index as a candidate in a newly generated list.
  if (segments_.conversion_segments_size() != 1) {
    return true;
  }
  const Segment& previous_segment = segments_.conversion_segment(0);
  const int previous_id = candidate_list_.focused_id();
  if (!previous_segment.is_valid_index(previous_id)) {
    return true;
  }
  const converter::Candidate& previous_candidate =
      previous_segment.candidate(previous_id);
  const bool held_prefix = suggestion_prefix_size_ != 0;
  const std::string previous_key = previous_candidate.key;
  const std::string previous_value = previous_candidate.value;
  if (!Predict(composer, context, conversion_preferences_)) {
    return false;
  }

  if (held_prefix) {
    // The exact old prefix was copied in order, including hidden duplicates.
    candidate_list_.MoveToId(previous_id);
    UpdateSelectedCandidateIndex();
    return true;
  }

  // Successful expansion always has a nonempty regular candidate list (the
  // speculative Predict path rejects empty results). The old candidate may
  // have moved, disappeared, or received a different numeric candidate ID.
  const Segment& expanded_segment = segments_.conversion_segment(0);
  bool restored = false;
  for (size_t i = 0; i < candidate_list_.size(); ++i) {
    const Candidate& item = candidate_list_.candidate(i);
    if (item.HasSubcandidateList() ||
        !expanded_segment.is_valid_index(item.id())) {
      continue;
    }
    const converter::Candidate& candidate =
        expanded_segment.candidate(item.id());
    if (candidate.key == previous_key && candidate.value == previous_value) {
      restored = candidate_list_.MoveToId(item.id());
      break;
    }
  }
  if (!restored) {
    // No equivalent candidate survived: do not select an unrelated result at
    // the old integer index. CandidateNext() will wrap from here to the new
    // first candidate. This also works when the expanded list shrinks.
    candidate_list_.MoveLast();
  }
  UpdateSelectedCandidateIndex();
  return true;
}

void EngineConverter::InvalidatePredictions() {
  previous_suggestions_.clear();
  incognito_segments_.Clear();
  if (CheckState(SUGGESTION)) {
    Cancel();
  } else if (CheckState(PREDICTION) && !retired_prediction_) {
    // Keep Enter and Escape working on the same visible preedit. Remove
    // every other row, including aliases, shortcut targets and debug output.
    Segment* segment = segments_.mutable_conversion_segment(0);
    const int id = candidate_list_.focused_id();
    const bool from_suggestion =
        id >= 0 && static_cast<size_t>(id) < suggestion_prefix_size_;
    const converter::Candidate selected = segment->candidate(id);
    segment->clear_candidates();
    segment->clear_meta_candidates();
    segment->removed_candidates_for_debug_.clear();
    *segment->add_candidate() = selected;
    echo_ids_.clear();
    suggestion_prefix_size_ = from_suggestion ? 1 : 0;
    UpdateCandidateList();
    InitializeSelectedCandidateIndices();
    candidate_list_visible_ = false;
    retired_prediction_ = true;
  }
}

void EngineConverter::Cancel() {
  live_edits_.clear();
  CancelForLiveEditing();
}

bool EngineConverter::CanResumeLiveEditing() const {
  return CheckState(CONVERSION) &&
         !GetSelectedCommand(0, segments_.conversion_segments_size());
}

void EngineConverter::CancelForLiveEditing() {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  ResetResult();

  // Clear segments and keep the context
  converter_->CancelConversion(&segments_);
  ResetState(/*keep_live_edits=*/true);
}

void EngineConverter::Reset() {
  DCHECK(CheckState(COMPOSITION | SUGGESTION | PREDICTION | CONVERSION));
  live_edits_.clear();

  // Even if composition mode, call ResetConversion
  // in order to clear history segments.
  converter_->ResetConversion(&segments_);

  // Reset() must also clear the pending output result.  In COMPOSITION state,
  // callers such as Session::CommitStringDirectly() may reset the converter
  // before setting their own direct-commit result.  If a previous CommitPreedit
  // left result_ populated, PopOutput() would otherwise emit that stale result
  // instead of the direct-commit string.
  ResetResult();

  if (CheckState(COMPOSITION)) {
    return;
  }

  // Reset segments (and its internal context)
  ResetState();
}

bool EngineConverter::CanLearnSuggestionSegments() const {
  return !request_->mixed_conversion() && !request_->zero_query_suggestion() &&
         conversion_preferences_.use_history;
}

EngineConverter::ConversionCommit EngineConverter::Commit(
    const composer::Composer& composer, const commands::Context& context) {
  DCHECK(CheckState(PREDICTION | CONVERSION));
  ResetResult();

  const size_t end = segments_.conversion_segments_size();
  auto candidate_ids = MakeCommitSelection(end);
  if (!candidate_ids) return ConversionCommit::kRejected;
  if (!UpdateResult(0, end, nullptr)) {
    Cancel();
    ResetState();
    return ConversionCommit::kCommand;
  }

  const auto accepted =
      CheckState(CONVERSION) &&
              request_type_ == ConversionRequest::CONVERSION &&
              conversion_preferences_.use_history &&
              suggestion_prefix_size_ == 0 &&
              !ConversionRequest::IsIncognitoMode(*config_, *request_) &&
              candidate_ids->front() == 0
          ? segments_.SingleChoiceAt(0)
          : std::nullopt;
  if (!converter_->CommitConversionSegments(&segments_, *candidate_ids)) {
    ResetResult();
    return ConversionCommit::kRejected;
  }
  CommitSegmentsSize(state_, context);
  DCHECK(request_);
  DCHECK(config_);
  // A suggestion promoted to a focused prediction still represents the
  // original explicitly selected suggestion.  Do not lose that provenance
  // when Session switches to CONVERSION and uses the ordinary Commit path.
  // This marker is set only by successful suggestion-list focus and cleared
  // on a fresh conversion, prediction, cancellation, or completed commit.
  ConversionRequest::Options options;
  using Choice = ConversionOptions::Choice;
  if (CheckState(CONVERSION) && replacement_ &&
      replacement_ == segments_.SingleChoiceAt(0)) {
    options.conversion_choice = Choice::kReplaced;
  } else if (accepted && accepted == segments_.SingleChoiceAt(0)) {
    options.conversion_choice = Choice::kAccepted;
  }
  options.enable_verified_suggestion_segment_learning =
      candidate_ids->front() >= 0 &&
      static_cast<size_t>(candidate_ids->front()) < suggestion_prefix_size_ &&
      CanLearnSuggestionSegments();
  const ConversionRequest conversion_request =
      RequestBuilder(context).SetComposer(composer).SetOptions(options).Build();
  converter_->FinishConversion(conversion_request, &segments_);
  ResetState();
  return ConversionCommit::kCommitted;
}

void EngineConverter::CommitContext(const composer::Composer& composer,
                                    const commands::Context& context) {
  const ConversionRequest conversion_request =
      RequestBuilder(context).SetComposer(composer).Build();
  converter_->CommitContext(conversion_request);
}

void EngineConverter::LookupUserDictionaryPrefixEntries(
    absl::string_view key,
    std::vector<UserDictionaryLookupResult>* results) const {
  if (results == nullptr) {
    return;
  }
  results->clear();
  if (!converter_) {
    return;
  }
  converter_->LookupUserDictionaryPrefixEntries(key, results);
}

EngineConverter::SuggestionCommit EngineConverter::CommitSuggestionInternal(
    const composer::Composer& composer, const commands::Context& context,
    size_t* consumed_key_size) {
  DCHECK(consumed_key_size);
  DCHECK(CheckState(SUGGESTION) || SelectedPartialPredictionId().has_value());
  ResetResult();
  const std::string preedit = composer.GetStringForPreedit();
  size_t consumed = 0;
  const size_t end = segments_.conversion_segments_size();
  if (end != 1) return SuggestionCommit::kRejected;
  const int id = GetCandidateIndexForConverter(0);
  const Segment& segment = segments_.conversion_segment(0);
  if (!segment.is_valid_index(id) ||
      segment.candidate(id).effective_converted_segment_count() != 1) {
    return SuggestionCommit::kRejected;
  }

  const auto& selected = segment.candidate(id);
  if ((selected.attributes & converter::Attribute::PARTIALLY_KEY_CONSUMED) &&
      (selected.consumed_key_size == 0 ||
       selected.consumed_key_size > composer.GetLength())) {
    return SuggestionCommit::kRejected;
  }
  // An expanded manual row need not have come from the suggestion list.
  const bool from_suggestion =
      CheckState(SUGGESTION) ||
      (id >= 0 && static_cast<size_t>(id) < suggestion_prefix_size_);

  if (!UpdateResult(0, end, &consumed)) {
    // UpdateResult executes command candidates without producing text. Do
    // not call Cancel when the current state is SUGGESTION.
    ResetState();
    return SuggestionCommit::kCommand;
  }

  const size_t preedit_length = Util::CharsLen(preedit);

  // TODO(horo): When we will support hardware keyboard and introduce
  // shift+enter keymap in Android, this if condition may be insufficient.
  if (request_->zero_query_suggestion() && consumed < composer.GetLength()) {
    // A candidate was chosen from partial suggestion.
    if (consumed == 0 || consumed > preedit_length ||
        !converter_->CommitPartialSuggestionSegmentValue(
            &segments_, 0, id, Util::Utf8SubString(preedit, 0, consumed),
            Util::Utf8SubString(preedit, consumed,
                                preedit_length - consumed))) {
      LOG(WARNING) << "CommitPartialSuggestionSegmentValue failed";
      ResetResult();
      return SuggestionCommit::kRejected;
    }
    state_ = SUGGESTION;
    CommitSegmentsSize(state_, context);
    InitializeSelectedCandidateIndices();
    // One or more segments must exist because new segment is inserted
    // just after the committed segment.
    DCHECK_GT(segments_.conversion_segments_size(), 0);
    *consumed_key_size = consumed;
    return SuggestionCommit::kSubmittedPrefix;
  } else {
    // Not partial suggestion so let's reset the state.
    if (!converter_->CommitSegmentValue(&segments_, 0, id)) {
      LOG(WARNING) << "CommitSegmentValue failed";
      ResetResult();
      return SuggestionCommit::kRejected;
    }
    CommitSegmentsSize(state_, context);
    DCHECK(config_);
    // Only a complete desktop suggestion commit may request a separate
    // learning view. The ordinary commit, output, and undo ownership stay
    // unchanged; mobile/mixed and zero-query commits retain their old path.
    ConversionRequest::Options options;
    options.enable_verified_suggestion_segment_learning =
        from_suggestion && CanLearnSuggestionSegments();
    const ConversionRequest conversion_request = RequestBuilder(context)
                                                     .SetComposer(composer)
                                                     .SetOptions(options)
                                                     .Build();
    converter_->FinishConversion(conversion_request, &segments_);
    DCHECK_EQ(0, segments_.conversion_segments_size());
    ResetState();
  }
  *consumed_key_size = consumed;
  return SuggestionCommit::kCommitted;
}

EngineConverter::SuggestionCommit EngineConverter::CommitSuggestionByIndex(
    const size_t index, const composer::Composer& composer,
    const commands::Context& context, size_t* consumed_key_size) {
  DCHECK(CheckState(SUGGESTION));
  *consumed_key_size = 0;
  if (OnlyRepeatedPreedit() || index >= candidate_list_.size() ||
      !candidate_list_.MoveToPageIndex(index)) {
    return SuggestionCommit::kUnknownId;
  }
  UpdateSelectedCandidateIndex();
  return CommitSuggestionInternal(composer, context, consumed_key_size);
}

std::optional<int> EngineConverter::SelectedPartialPredictionId() const {
  if (!CheckState(PREDICTION) || segments_.conversion_segments_size() != 1 ||
      candidate_list_.size() == 0) {
    return std::nullopt;
  }
  const int id = GetCandidateIndexForConverter(0);
  const Segment& segment = segments_.conversion_segment(0);
  if (!segment.is_valid_index(id) ||
      !(segment.candidate(id).attributes &
        converter::Attribute::PARTIALLY_KEY_CONSUMED)) {
    return std::nullopt;
  }
  return id;
}

EngineConverter::SuggestionCommit EngineConverter::CommitSuggestionById(
    const int id, const composer::Composer& composer,
    const commands::Context& context, size_t* consumed_key_size) {
  *consumed_key_size = 0;
  if (!CheckState(SUGGESTION)) {
    // Never resolve an old ID against an expanded or retired prediction.
    if (SelectedPartialPredictionId() != id)
      return SuggestionCommit::kUnknownId;
    return CommitSuggestionInternal(composer, context, consumed_key_size);
  }
  if (IsOmittedSuggestion(id)) return SuggestionCommit::kUnknownId;
  // CandidateMoveToId would overwrite candidates used by EXPAND_SUGGESTION.
  if (!candidate_list_.MoveToId(id)) {
    return SuggestionCommit::kUnknownId;
  }
  UpdateSelectedCandidateIndex();
  return CommitSuggestionInternal(composer, context, consumed_key_size);
}

EngineConverter::ConversionCommit EngineConverter::CommitHeadToFocusedSegments(
    const composer::Composer& composer, const commands::Context& context,
    size_t* consumed_key_size) {
  return CommitSegmentsInternal(composer, context, segment_index_,
                                consumed_key_size);
}

EngineConverter::ConversionCommit EngineConverter::CommitFirstSegment(
    const composer::Composer& composer, const commands::Context& context,
    size_t* consumed_key_size) {
  return CommitSegmentsInternal(composer, context, 0, consumed_key_size);
}

std::optional<std::vector<int>> EngineConverter::MakeCommitSelection(
    size_t end) const {
  if (end == 0 || end > segments_.conversion_segments_size()) {
    return std::nullopt;
  }
  std::vector<int> ids;
  ids.reserve(end);
  for (size_t i = 0; i < end;) {
    const int id = GetCandidateIndexForConverter(i);
    const Segment& segment = segments_.conversion_segment(i);
    if (!segment.is_valid_index(id)) return std::nullopt;
    const size_t span =
        segment.candidate(id).effective_converted_segment_count();
    if (span > end - i) return std::nullopt;
    ids.push_back(id);
    i += span;
  }
  return ids;
}

EngineConverter::ConversionCommit EngineConverter::CommitSegmentsInternal(
    const composer::Composer& composer, const commands::Context& context,
    size_t last_segment, size_t* consumed_key_size) {
  DCHECK(CheckState(PREDICTION | CONVERSION));
  ResetResult();
  *consumed_key_size = 0;

  const size_t size = segments_.conversion_segments_size();
  if (last_segment >= size) return ConversionCommit::kRejected;
  const int id = GetCandidateIndexForConverter(last_segment);
  const Segment& last = segments_.conversion_segment(last_segment);
  if (!last.is_valid_index(id)) return ConversionCommit::kRejected;
  const size_t span = last.candidate(id).effective_converted_segment_count();
  if (span > size - last_segment) {
    return ConversionCommit::kRejected;
  }
  const size_t segments_to_commit = last_segment + span;

  // A single whole-input choice or a focus at the end uses the ordinary
  // full-commit learning path.
  if (segments_to_commit == size) {
    return Commit(composer, context);
  }

  auto candidate_ids = MakeCommitSelection(segments_to_commit);
  if (!candidate_ids) return ConversionCommit::kRejected;
  if (!UpdateResult(0, segments_to_commit, nullptr)) {
    // If the selected candidate of the first segment has the command
    // attribute, Cancel is performed instead of Commit.
    Cancel();
    ResetState();
    return ConversionCommit::kCommand;
  }

  size_t key_size = 0;
  for (size_t i = 0; i < segments_to_commit; ++i) {
    // Accumulate the size of every covered raw segment's key so that the
    // composer consumes the entire reading of multi-segment candidates.
    key_size += segments_.conversion_segment(i).key_len();
  }
  std::optional<RemainingFocus> remaining_focus;
  if (segment_index_ >= segments_to_commit) {
    const int focused_id = GetCandidateIndexForConverter(segment_index_);
    const Segment& active = segments_.conversion_segment(segment_index_);
    if (active.is_valid_index(focused_id)) {
      const auto& selected = active.candidate(focused_id);
      const size_t coverage = selected.effective_converted_segment_count();
      if (coverage <= size - segment_index_ &&
          !(selected.attributes & converter::Attribute::COMMAND_CANDIDATE)) {
        ReadingRange reading = ReadingFor(segment_index_, coverage);
        reading.ShiftLeft(key_size);
        remaining_focus =
            RemainingFocus{std::move(reading), focused_id, {}, selected};
        for (size_t i = segment_index_; i < segment_index_ + coverage; ++i) {
          remaining_focus->key_sizes.push_back(
              segments_.conversion_segment(i).key_len());
        }
      }
    }
  }
  if (!converter_->CommitSegments(&segments_, *candidate_ids)) {
    ResetResult();
    return ConversionCommit::kRejected;
  }
  candidate_list_visible_ = false;
  *consumed_key_size = key_size;
  if (!live_edits_.empty()) {
    std::erase_if(live_edits_, [&](const LiveEdit& edit) {
      return edit.reading.begin < *consumed_key_size;
    });
    for (LiveEdit& edit : live_edits_) {
      edit.reading.ShiftLeft(*consumed_key_size);
    }
    std::string suffix_reading;
    for (const Segment& segment : segments_.conversion_segments()) {
      absl::StrAppend(&suffix_reading, segment.key());
    }
    std::erase_if(live_edits_, [&](const LiveEdit& edit) {
      return !edit.reading.Matches(suffix_reading);
    });
  }

  // Commit the [0, segments_to_commit - 1] conversion segment.
  CommitSegmentsSize(segments_to_commit);
  replacement_.reset();

  if (!promotions_.empty()) {
    promotions_.erase(promotions_.begin(),
                      promotions_.begin() + segments_to_commit);
  }
  if (segment_index_ >= segments_to_commit) {
    segment_index_ -= segments_to_commit;
    UpdateCandidateList();
    if (remaining_focus) {
      const auto found = remaining_focus->Find(*this, segment_index_);
      // Moving within the rebuilt list is not another selection operation.
      // It must not call the lower focus rewriter or generate learning intent.
      const int fallback = candidate_list_.focused_id();
      if (!found || !candidate_list_.MoveToId(*found) ||
          !remaining_focus->MatchesCandidate(
              segments_.conversion_segment(segment_index_),
              candidate_list_.focused_id())) {
        candidate_list_.MoveToId(fallback);
        // A changed/lost candidate must not reappear after the next char.
        // A manually edited boundary and independent live edits still stand.
        const auto lost_edit = std::find_if(
            live_edits_.begin(), live_edits_.end(), [&](const LiveEdit& edit) {
              return edit.reading.begin == remaining_focus->reading.begin &&
                     edit.reading.end == remaining_focus->reading.end;
            });
        if (lost_edit != live_edits_.end()) {
          if (lost_edit->manual_boundary) {
            lost_edit->choice.reset();
          } else {
            live_edits_.erase(lost_edit);
          }
        }
      }
      UpdateSelectedCandidateIndex();
    }
  } else {
    RestoreSegmentFocus(0);
  }
  return ConversionCommit::kCommitted;
}

namespace {

bool InitRerankedPreeditCommitSegmentsWithSegmentKeys(
    absl::string_view key,
    absl::string_view value,
    const std::vector<std::string>& segment_keys,
    Segments* segments) {
  if (segment_keys.empty()) {
    return false;
  }

  std::string joined_key;
  joined_key.reserve(key.size());
  for (const std::string& segment_key : segment_keys) {
    if (segment_key.empty()) {
      return false;
    }
    joined_key.append(segment_key);
  }

  // This segmented path is intentionally narrow.  It is used only for raw
  // hiragana commits after ConvertCancel, where key and value are identical.
  // If normalization changed the committed value or the saved segment keys no
  // longer match the restored preedit, fall back to the regular single-segment
  // CommitPreedit path.
  if (joined_key != key || joined_key != value) {
    return false;
  }

  segments->clear_conversion_segments();
  for (const std::string& segment_key : segment_keys) {
    Segment* segment = segments->add_segment();
    segment->set_key(segment_key);
    segment->set_segment_type(Segment::FIXED_VALUE);

    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = segment_key;
    candidate->content_key = segment_key;
    candidate->value = segment_key;
    candidate->content_value = segment_key;
    candidate->attributes |= converter::Attribute::RERANKED;
  }
  return true;
}

}  // namespace

void EngineConverter::CommitPreedit(const composer::Composer& composer,
                                    const commands::Context& context) {
  CommitPreedit(composer, context, false);
}

void EngineConverter::CommitPreedit(const composer::Composer& composer,
                                    const commands::Context& context,
                                    bool mark_preedit_as_reranked) {
  CommitPreedit(composer, context, mark_preedit_as_reranked,
                std::vector<std::string>());
}

void EngineConverter::CommitPreedit(
    const composer::Composer& composer,
    const commands::Context& context,
    bool mark_preedit_as_reranked,
    const std::vector<std::string>& segment_keys) {
  const std::string key = composer.GetQueryForConversion();
  const std::string preedit = composer.GetStringForSubmission();
  std::string normalized_preedit = TextNormalizer::NormalizeText(preedit);
  output::FillPreeditResult(preedit, &result_);

  // Add ResultToken
  commands::ResultToken* token = result_.add_tokens();
  token->set_key(preedit);
  token->set_value(preedit);

  // Cursor offset needs to be calculated based on normalized text.
  output::FillCursorOffsetResult(CalculateCursorOffset(normalized_preedit),
                                 &result_);
  if (!mark_preedit_as_reranked ||
      !InitRerankedPreeditCommitSegmentsWithSegmentKeys(
          key, normalized_preedit, segment_keys, &segments_)) {
    segments_.InitForCommit(key, normalized_preedit);
  }
  if (mark_preedit_as_reranked && segments_.conversion_segments_size() == 1 &&
      segments_.conversion_segment(0).candidates_size() == 1) {
    segments_.mutable_conversion_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
  }
  CommitSegmentsSize(EngineConverterInterface::COMPOSITION, context);
  DCHECK(request_);
  DCHECK(config_);
  // the request mode is CONVERSION, as the user experience
  // is similar to conversion. UserHistoryPredictor distinguishes
  // CONVERSION from SUGGESTION now.
  ConversionRequest::Options options;
  SetRequestType(ConversionRequest::CONVERSION, options);
  const ConversionRequest conversion_request =
      RequestBuilder(context)
          .SetComposer(composer)
          .SetOptions(std::move(options))
          .Build();
  converter_->FinishConversion(conversion_request, &segments_);
  ResetState();
}

void EngineConverter::CommitHead(size_t count,
                                 const composer::Composer& composer,
                                 size_t* consumed_key_size) {
  std::string preedit = composer.GetStringForSubmission();
  if (count > preedit.length()) {
    *consumed_key_size = preedit.length();
  } else {
    *consumed_key_size = count;
  }
  Util::Utf8SubString(preedit, 0, *consumed_key_size, &preedit);
  const std::string composition = TextNormalizer::NormalizeText(preedit);
  output::FillPreeditResult(composition, &result_);
  output::FillCursorOffsetResult(CalculateCursorOffset(composition), &result_);
}

void EngineConverter::RenewLearningContext(LearningEnd end) {
  converter_->EndLearningContext(learning_context_->id, end);
  learning_context_->id = LearningContext::NextId();
}

uint64_t EngineConverter::TakeLearningUndoId() {
  const uint64_t id = segments_.revert_id();
  segments_.set_revert_id(0);
  return id;
}

bool EngineConverter::HasSubmittedSegments() const {
  for (const Segment& segment : segments_.history_segments()) {
    if (segment.segment_type() == Segment::SUBMITTED) return true;
  }
  return false;
}

void EngineConverter::RevertLearning(uint64_t id, bool revert_all) {
  if (id == 0) return;
  Segments receipt;
  receipt.set_revert_id(id);
  converter_->RevertConversion(&receipt, revert_all);
}

std::string EngineConverter::GetHistoryValue() const {
  return segments_.history_value();
}

void EngineConverter::ConfirmLearning(uint64_t id) {
  if (id == 0) return;
  Segments receipt;
  receipt.set_revert_id(id);
  converter_->DiscardConversionRevertState(&receipt);
}

bool EngineConverter::DeleteCandidateFromHistory(std::optional<int> id) {
  if (id == std::nullopt) {
    if (!candidate_list_.focused()) {
      return false;
    }
    id = candidate_list_.focused_id();
  } else {
    if (segment_index_ >= segments_.conversion_segments_size()) {
      return false;
    }
    const Segment& segment = segments_.conversion_segment(segment_index_);
    if (!segment.is_valid_index(*id)) {
      return false;
    }
  }
  DCHECK(id.has_value());
  if (IsOmittedSuggestion(*id)) return false;
  return converter_->DeleteCandidateFromHistory(
      segments_, segments_.history_segments_size() + segment_index_, *id);
}

bool EngineConverter::DeleteOrSuppressCandidate(std::optional<int> id) {
  if (segment_index_ >= segments_.conversion_segments_size()) {
    return false;
  }

  if (id == std::nullopt) {
    if (!candidate_list_.focused()) {
      return false;
    }
    id = candidate_list_.focused_id();
  }

  const Segment& segment = segments_.conversion_segment(segment_index_);
  if (IsOmittedSuggestion(*id)) return false;
  switch (GetCandidateDeletionAction(segment, *id,
                                     AllowsLastCandidateSuppression())) {
    case CandidateDeletionAction::kDeleteHistory:
      return converter_->DeleteCandidateFromHistory(
          segments_, segments_.history_segments_size() + segment_index_, *id);
    case CandidateDeletionAction::kSuppress: {
      const converter::Candidate& candidate = segment.candidate(*id);
      // A suggested correction hides only the corrected word, not the rest of
      // the composition that follows it.
      if (const auto& scope = candidate.typing_correction_scope;
          scope && scope->key_bytes <= candidate.key.size() &&
          scope->value_bytes <= candidate.value.size()) {
        return converter_->AddSuppressionEntry(
            absl::string_view(candidate.key).substr(0, scope->key_bytes),
            absl::string_view(candidate.value).substr(0, scope->value_bytes));
      }
      return converter_->AddSuppressionEntry(candidate.key, candidate.value);
    }
    case CandidateDeletionAction::kNone:
      return false;
  }
  return false;
}

void EngineConverter::SegmentFocusInternal(size_t index) {
  DCHECK(CheckState(PREDICTION | CONVERSION));
  candidate_list_visible_ = false;
  if (CheckState(PREDICTION)) {
    return;  // Do nothing.
  }
  ResetResult();

  if (segment_index_ == index) {
    return;
  }

  SegmentFix();
  RestoreSegmentFocus(index);
}

void EngineConverter::SegmentFocusRight() {
  DCHECK_LT(segment_index_, segments_.conversion_segments_size());
  const size_t span =
      GetSelectedCandidate(segment_index_).effective_converted_segment_count();
  if (segment_index_ + span >= segments_.conversion_segments_size()) {
    // If the next segment position reaches or exceeds the tail of the
    // segments, focus on the head.
    SegmentFocusLeftEdge();
  } else {
    SegmentFocusInternal(segment_index_ + span);
  }
}

void EngineConverter::SegmentFocusLast() {
  // The start of the last segment shown: a candidate may cover the last
  // segments, as in SegmentFocusLeft.
  const size_t size = segments_.conversion_segments_size();
  size_t last = 0;
  for (size_t i = 0; i < size; i += GetSegmentSpan(i)) {
    last = i;
  }
  SegmentFocusInternal(last);
}

void EngineConverter::SegmentFocusLeft() {
  if (segment_index_ <= 0) {
    // If |segment_index_| is at the head of the segments,
    // focus on the tail.
    SegmentFocusLast();
  } else {
    // With multi-segment candidates, the previous segment's start index is not
    // necessarily `segment_index_ - 1`. Traverse from the beginning using
    // segment spans to find the start index of the segment immediately
    // preceding `segment_index_`.
    size_t prev = 0;
    for (size_t i = 0; i < segment_index_; i += GetSegmentSpan(i)) {
      prev = i;
    }
    SegmentFocusInternal(prev);
  }
}

void EngineConverter::SegmentFocusLeftEdge() { SegmentFocusInternal(0); }

size_t EngineConverter::SegmentStart(size_t index) const {
  size_t start = 0;
  for (size_t i = 0; i < index; ++i) {
    start += segments_.conversion_segment(i).key_len();
  }
  return start;
}

void EngineConverter::ResizeSegmentWidth(const composer::Composer& composer,
                                         const commands::Context& context,
                                         int delta) {
  DCHECK(CheckState(PREDICTION | CONVERSION));
  candidate_list_visible_ = false;
  if (CheckState(PREDICTION)) {
    return;  // Do nothing.
  }
  ResetResult();

  DCHECK(request_);
  DCHECK(config_);
  const ConversionRequest conversion_request =
      RequestBuilder(context)
          .SetComposer(composer)
          .SetRequestType(ConversionRequest::CONVERSION)
          .Build();
  const Segment& segment = segments_.conversion_segment(segment_index_);
  const converter::Candidate& candidate = GetSelectedCandidate(segment_index_);

  // A step starts at the end of the visible candidate. Use an absolute
  // length: shrinking a joined candidate can land on an existing raw
  // boundary, which would be mistaken for a zero offset (no change).
  const size_t current_len =
      (std::abs(delta) == 1 &&
       candidate.effective_converted_segment_count() > 1 &&
       !candidate.key.empty())
          ? Util::CharsLen(candidate.key)
          : segment.key_len();

  const int target_len = static_cast<int>(current_len) + delta;
  if (target_len <= 0 || target_len > std::numeric_limits<uint8_t>::max()) {
    return;
  }

  // A choice spanning several raw segments before the focus can become
  // one segment when the conversion is rebuilt. Its reading stays the same.
  const size_t focus_start = SegmentStart(segment_index_);
  const auto restore_focus = [&] {
    size_t start = 0;
    segment_index_ = 0;
    while (segment_index_ + 1 < segments_.conversion_segments_size()) {
      start += segments_.conversion_segment(segment_index_).key_len();
      if (start > focus_start) break;
      ++segment_index_;
    }
  };
  if (!converter_->ResizeSegments(&segments_, conversion_request, segment_index_,
                                  {static_cast<uint8_t>(target_len)})) {
    return;
  }
  restore_focus();
  RememberLiveEdit(segment_index_, /*span=*/1, std::nullopt);
  // Resizing can recompute the remaining segments. Preserve independent
  // edits there as well as during subsequent typing.
  if (live_conversion_ && live_edits_.size() > 1) {
    RestoreLiveEdits(conversion_request, &segments_);
    restore_focus();
  }
  PlaceKanaCandidates(segments_.conversion_segments());
  RespectFocusBoundary(segments_, segment_index_);
  SelectCandidateWithinSpan(*segments_.mutable_conversion_segment(segment_index_),
                            1);
  UpdateCandidateList();
  // Old indices may refer to different segments. Earlier choices are now
  // first in their lists, as they are after SegmentFix().
  InitializeSelectedCandidateIndices();
  UpdateSelectedCandidateIndex();
}

void EngineConverter::SegmentWidthExpand(const composer::Composer& composer,
                                         const commands::Context& context) {
  ResizeSegmentWidth(composer, context, 1);
}

void EngineConverter::SegmentWidthShrink(const composer::Composer& composer,
                                         const commands::Context& context) {
  ResizeSegmentWidth(composer, context, -1);
}

bool EngineConverter::FocusSuggestionCandidateWithoutPrediction(const int id) {
  if (!CheckState(SUGGESTION) || segments_.conversion_segments_size() == 0 ||
      !candidate_list_.MoveToId(id)) {
    return false;
  }

  ResetResult();

  // Keep the exact displayed suggestion segments/candidate IDs.  Transition
  // only the state needed for focused candidate navigation.
  if (OnlyRepeatedPreedit()) echo_ids_.clear();
  suggestion_prefix_size_ = segments_.conversion_segment(0).candidates_size();
  state_ = PREDICTION;
  request_type_ = ConversionRequest::PREDICTION;
  segment_index_ = 0;

  // MoveToId() changes only the candidate index.  SUGGESTION deliberately
  // keeps CandidateList::focused_ false, so explicitly mark this exact held
  // list as focused when promoting it to PREDICTION.
  candidate_list_.set_focused(true);
  candidate_list_visible_ = true;

  // Only shown rows seed the next search. Keep the original segment intact
  // so that held IDs and their learning attributes remain valid.
  for (auto it = echo_ids_.rbegin(); it != echo_ids_.rend(); ++it) {
    previous_suggestions_.erase_candidate(*it);
  }

  UpdateSelectedCandidateIndex();
  replacement_.reset();
  SegmentFocus(GetCandidateIndexForConverter(segment_index_));
  return true;
}

void EngineConverter::CandidateNext(const composer::Composer& composer,
                                    const commands::Context& context) {
  DCHECK(CheckState(PREDICTION | CONVERSION));
  ResetResult();

  if (!MaybeExpandPrediction(composer, context)) return;
  // A kind of characters picked by F6 to F10 is in the hidden entry, the
  // last: the next candidate is the first of the list, as after the last.
  if (candidate_list_.focused_candidate().HasSubcandidateList()) {
    candidate_list_.MoveNextOnThisLevel();
  } else {
    candidate_list_.MoveNext();
  }
  candidate_list_visible_ = true;
  FocusSelectedCandidate();
}

void EngineConverter::CandidateNextPage() {
  DCHECK(CheckState(PREDICTION | CONVERSION));
  ResetResult();

  candidate_list_.MoveNextPage();
  candidate_list_visible_ = true;
  FocusSelectedCandidate();
}

void EngineConverter::CandidatePrev() {
  DCHECK(CheckState(PREDICTION | CONVERSION));
  ResetResult();

  // As CandidateNext(): from the hidden entry, the last candidate shown.
  if (candidate_list_.focused_candidate().HasSubcandidateList()) {
    candidate_list_.MovePrevOnThisLevel();
  } else {
    candidate_list_.MovePrev();
  }
  candidate_list_visible_ = true;
  FocusSelectedCandidate();
}

void EngineConverter::CandidatePrevPage() {
  DCHECK(CheckState(PREDICTION | CONVERSION));
  ResetResult();

  candidate_list_.MovePrevPage();
  candidate_list_visible_ = true;
  FocusSelectedCandidate();
}

bool EngineConverter::CandidateMoveToId(const int id,
                                        const composer::Composer& composer,
                                        bool explicit_selection) {
  if (IsOmittedSuggestion(id)) return false;
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));

  if (CheckState(SUGGESTION)) {
    // The candidate ID belongs to the displayed suggestion list, not to a
    // regenerated prediction list. Preserve the exact selected candidate and
    // its provenance across Session's later CONVERSION-state commit.
    // Invalid/stale IDs fail closed instead of being reinterpreted.
    return FocusSuggestionCandidateWithoutPrediction(id);
  }
  DCHECK(CheckState(PREDICTION | CONVERSION));

  if (!candidate_list_.MoveToId(id)) return false;
  ResetResult();
  candidate_list_visible_ = false;
  FocusSelectedCandidate(explicit_selection);
  return true;
}

void EngineConverter::CandidateMoveToPageIndex(const size_t index) {
  DCHECK(CheckState(PREDICTION | CONVERSION));
  ResetResult();

  if (!candidate_list_.MoveToPageIndex(index)) return;
  candidate_list_visible_ = false;
  FocusSelectedCandidate();
}

bool EngineConverter::CandidateMoveToShortcut(const char shortcut) {
  DCHECK(CheckState(PREDICTION | CONVERSION));

  if (!candidate_list_visible_) {
    MOZC_VLOG(1) << "Candidate list is not displayed.";
    return false;
  }

  const absl::string_view shortcuts(GetCandidateShortcuts(selection_shortcut_));
  if (shortcuts.empty()) {
    MOZC_VLOG(1) << "No shortcuts";
    return false;
  }

  // Check if the input character is in the shortcut.
  // TODO(komatsu): Support non ASCII characters such as Unicode and
  // special keys.
  const absl::string_view::size_type index = shortcuts.find(shortcut);
  if (index == absl::string_view::npos) {
    MOZC_VLOG(1) << "shortcut is not a member of shortcuts.";
    return false;
  }

  if (!candidate_list_.MoveToPageIndex(index)) {
    MOZC_VLOG(1) << "shortcut is out of the range.";
    return false;
  }
  ResetResult();
  FocusSelectedCandidate(/*explicit_selection=*/true);
  return true;
}

void EngineConverter::SetCandidateListVisible(bool visible) {
  candidate_list_visible_ = visible;
}

void EngineConverter::PopOutput(const composer::Composer& composer,
                                commands::Output* output) {
  FillOutput(composer, output);
  updated_command_ = converter::Candidate::DEFAULT_COMMAND;
  ResetResult();
}

namespace {
// The config of |output| has only the setting |command| changes, "off"
// included: SessionHandler merges it into the current settings.
void MaybeFillConfig(converter::Candidate::Command command,
                     commands::Output* output) {
  if (command == converter::Candidate::DEFAULT_COMMAND) {
    return;
  }

  switch (command) {
    case converter::Candidate::ENABLE_INCOGNITO_MODE:
      output->mutable_config()->set_incognito_mode(true);
      break;
    case converter::Candidate::DISABLE_INCOGNITO_MODE:
      output->mutable_config()->set_incognito_mode(false);
      break;
    case converter::Candidate::ENABLE_PRESENTATION_MODE:
      output->mutable_config()->set_presentation_mode(true);
      break;
    case converter::Candidate::DISABLE_PRESENTATION_MODE:
      output->mutable_config()->set_presentation_mode(false);
      break;
    case converter::Candidate::ENABLE_LIVE_CONVERSION:
      output->mutable_config()->set_use_live_conversion(true);
      break;
    case converter::Candidate::DISABLE_LIVE_CONVERSION:
      output->mutable_config()->set_use_live_conversion(false);
      break;
    default:
      LOG(WARNING) << "Unknown command: " << command;
      break;
  }
}
}  // namespace

void EngineConverter::FillPreedit(const composer::Composer& composer,
                                  commands::Preedit* preedit) const {
  output::FillPreedit(composer, preedit);
}

bool EngineConverter::CanUseCandidatePins() const {
  return CheckState(CONVERSION) &&
         request_type_ == ConversionRequest::CONVERSION &&
         segments_.conversion_segments_size() == 1 &&
         !ConversionRequest::IsIncognitoMode(*config_, *request_);
}

bool EngineConverter::CanPinCandidate(int candidate_id,
                                      absl::string_view reading,
                                      absl::string_view value) const {
  // This predicate is shared by the renderer annotation and the Session
  // write guard. Do not persist an entry the converter cannot promote.
  if (!CanUseCandidatePins() || segment_index_ != 0 ||
      !candidate_list_visible_ || candidate_id < 0 ||
      IsOmittedSuggestion(candidate_id)) {
    return false;
  }
  const Segment& segment = segments_.conversion_segment(0);
  if (segment.key() != reading || !segment.is_valid_index(candidate_id)) {
    return false;
  }
  const converter::Candidate& candidate = segment.candidate(candidate_id);
  if (!MatchesPin(candidate, reading, value)) {
    return false;
  }
  // A valid segment ID need not be present in the currently displayed list
  // (e.g. de-duplicated or not yet appended candidates).
  for (size_t i = 0; i < candidate_list_.size(); ++i) {
    const Candidate& visible = candidate_list_.candidate(i);
    if (!visible.HasSubcandidateList() && visible.id() == candidate_id) {
      return true;
    }
  }
  return false;
}

bool EngineConverter::PromotePinnedCandidate(int candidate_id,
                                             absl::string_view reading,
                                             absl::string_view value) {
  // Preserve the exact candidate identity: two entries may have the same
  // surface with different attributes. Never fall back to a value-only match.
  if (!CanPinCandidate(candidate_id, reading, value)) return false;
  Segment* segment = segments_.mutable_conversion_segment(0);
  if (candidate_id != 0) segment->move_candidate(candidate_id, 0);
  PlaceKanaCandidates(segments_.conversion_segments());
  // Recreate integer IDs and highlight the newly pinned top row. No second
  // converter invocation, history update, or Zenz inference is necessary.
  UpdateCandidateList();
  if (!candidate_list_.MoveToId(0)) return false;
  UpdateSelectedCandidateIndex();
  RememberLiveChoice(0);
  replacement_.reset();
  ResetResult();
  return true;
}

bool EngineConverter::GetConversionSegmentKeys(
    std::vector<std::string>* segment_keys) const {
  if (segment_keys == nullptr) {
    return false;
  }

  segment_keys->clear();
  if (!CheckState(CONVERSION) || segments_.conversion_segments_size() == 0) {
    return false;
  }

  segment_keys->reserve(segments_.conversion_segments_size());
  for (const Segment& segment : segments_.conversion_segments()) {
    if (segment.key().empty()) {
      segment_keys->clear();
      return false;
    }
    segment_keys->push_back(std::string(segment.key()));
  }

  return !segment_keys->empty();
}

std::string EngineConverter::GetSelectedPredictionKey() const {
  if (!CheckState(PREDICTION) || segments_.conversion_segments_size() == 0) {
    return "";
  }
  return GetSelectedCandidate(0).key;
}

bool EngineConverter::GetSelectedSegments(
    std::vector<ConversionForCheck::Segment>* segments) const {
  if (segments == nullptr) {
    return false;
  }
  segments->clear();
  if (!CheckState(CONVERSION) || segments_.conversion_segments_size() == 0) {
    return false;
  }
  for (size_t i = 0; i < segments_.conversion_segments_size();
       i += GetSegmentSpan(i)) {
    const converter::Candidate& candidate = GetSelectedCandidate(i);
    ConversionForCheck::Segment segment;
    const size_t end =
        std::min(i + GetSegmentSpan(i), segments_.conversion_segments_size());
    for (size_t k = i; k < end; ++k) {
      segment.key.append(segments_.conversion_segment(k).key());
    }
    segment.value = candidate.value;
    segment.content_key = candidate.content_key;
    segment.content_value = candidate.content_value;
    segment.reading = candidate.key;
    segments->push_back(std::move(segment));
  }
  return !segments->empty();
}

namespace {

// The reading a word is of: the corrected one, where it corrects the input.
std::string RetryReading(const converter::Candidate& candidate,
                         absl::string_view key) {
  if (!candidate.corrected_reading.empty()) return candidate.corrected_reading;
  return std::string(candidate.key.empty() ? key
                                           : absl::string_view(candidate.key));
}

// Words only: not a command (its commit changes a setting), nor what is not
// learned (dates, times, calculations, the outside dictionaries' answers).
bool IsRetryWord(const converter::Candidate& candidate) {
  using converter::Attribute;
  return !(candidate.attributes &
           (Attribute::COMMAND_CANDIDATE | Attribute::NO_LEARNING |
            Attribute::PARTIALLY_KEY_CONSUMED)) &&
         !(candidate.ranking_constraints &
           converter::RankingConstraint::NO_TOP);
}

// Whether the end of the word shown is missing: the name 続 (つづく) for the
// verb 続く. Both have the same reading, but a letter of the text is lost.
bool IsCutShort(const converter::Candidate& candidate,
                absl::string_view shown) {
  absl::string_view word = candidate.value;
  const absl::string_view particle = candidate.functional_value();
  if (absl::EndsWith(word, particle) && absl::EndsWith(shown, particle)) {
    word.remove_suffix(particle.size());
    shown.remove_suffix(particle.size());
  }
  return word.size() < shown.size() && absl::StartsWith(shown, word);
}

// 教派 has the reading of 今日は with the particle in the word: it cuts the
// text in another way. One that still shows the particle at its end (位師を)
// keeps it, and where 教派 is shown, 今日は brings the particle back.
bool KeepsTheParticle(const converter::Candidate& candidate,
                      const converter::Candidate& shown) {
  return shown.functional_key().empty() ||
         candidate.functional_key() == shown.functional_key() ||
         (absl::EndsWith(candidate.value, shown.functional_value()) &&
          absl::EndsWith(shown.value, candidate.functional_value()));
}

// The list a user looks through; words further down are not proposed.
constexpr size_t kMaxRetryCandidates = 24;

}  // namespace

bool EngineConverter::IsFixedForRetry(size_t index) const {
  const converter::Candidate& shown = GetSelectedCandidate(index);
  // A command is only ever chosen, and has no record.
  if (shown.attributes & converter::Attribute::COMMAND_CANDIDATE) return true;
  const ReadingRange reading =
      ReadingFor(index, shown.effective_converted_segment_count());
  return std::any_of(
      live_edits_.begin(), live_edits_.end(), [&](const LiveEdit& edit) {
        return edit.choice &&
               edit.choice->origin != LiveChoice::Origin::kRetry &&
               edit.reading == reading &&
               edit.choice->candidate.value == shown.value;
      });
}

std::vector<RetrySegment> EngineConverter::GetRetrySegments() const {
  std::vector<RetrySegment> result;
  if (!CheckState(CONVERSION)) return result;
  const size_t size = segments_.conversion_segments_size();
  result.resize(size);
  size_t next = 0;
  bool fixed = false;
  for (size_t i = 0; i < size; ++i) {
    const Segment& segment = segments_.conversion_segment(i);
    if (segment.candidates_size() == 0) return {};
    const converter::Candidate& shown = GetSelectedCandidate(i);
    const bool head = i == next;
    if (head) {
      next = i + shown.effective_converted_segment_count();
      fixed = IsFixedForRetry(i);
    }
    RetrySegment& retry = result[i];
    retry.key = std::string(segment.key());
    retry.value = shown.value;
    retry.cost = shown.cost;
    retry.span = shown.effective_converted_segment_count();
    retry.fixed = fixed;
    retry.focused = i == segment_index_;
    if (!head) continue;
    retry.reading = RetryReading(shown, ReadingFor(i, retry.span).key);
    if (fixed) continue;
    for (size_t j = 0;
         j < std::min(segment.candidates_size(), kMaxRetryCandidates); ++j) {
      const converter::Candidate& candidate = segment.candidate(j);
      const size_t span = candidate.effective_converted_segment_count();
      if (span > size - i || !IsRetryWord(candidate)) continue;
      const std::string key = ReadingFor(i, span).key;
      if (RetryReading(candidate, key) !=
          (span == retry.span ? retry.reading : key)) {
        continue;
      }
      if (span == retry.span && (IsCutShort(candidate, shown.value) ||
                                 !KeepsTheParticle(candidate, shown))) {
        continue;
      }
      retry.alternatives.push_back(
          {candidate.value, candidate.cost, span,
           (candidate.attributes &
            (converter::Attribute::USER_DICTIONARY |
             converter::Attribute::USER_SEGMENT_HISTORY_REWRITER)) != 0});
    }
  }
  return result;
}

std::unique_ptr<converter::ReadingSearch> EngineConverter::SearchReadings(
    const composer::Composer& composer,
    const commands::Context& context) const {
  // The keys have no meaning known here in another mode or table. Asked of
  // this config: the one of a request may come without the table.
  if (!CheckState(CONVERSION) ||
      composer.GetInputMode() != transliteration::HIRAGANA ||
      config_->preedit_method() != config::Config::ROMAN ||
      !config_->custom_roman_table().empty() ||
      !config_->roman_table_preset_id().empty()) {
    return nullptr;
  }
  return converter_->SearchReadings(
      MakeConversionRequest(composer, context, conversion_preferences_,
                            /*without_side_effects=*/true),
      ShownSegments(), LockedForRetry());
}

std::vector<converter::ParticleChange> EngineConverter::FindParticleChanges(
    const composer::Composer& composer, const commands::Context& context,
    const absl::FunctionRef<bool()> goes_on) const {
  if (!CheckState(CONVERSION)) return {};
  return converter_->FindParticleChanges(
      MakeConversionRequest(composer, context, conversion_preferences_,
                            /*without_side_effects=*/true),
      ShownSegments(), LockedForRetry(), goes_on);
}

Segments EngineConverter::ShownSegments() const {
  Segments shown;
  for (const Segment& segment : segments_.history_segments()) {
    *shown.add_segment() = segment;
  }
  for (size_t i = 0; i < segments_.conversion_segments_size(); ++i) {
    const Segment& segment = segments_.conversion_segment(i);
    Segment* const copy = shown.add_segment();
    copy->set_key(segment.key());
    copy->set_segment_type(segment.segment_type());
    if (segment.candidates_size() > 0) {
      *copy->add_candidate() = GetSelectedCandidate(i);
    }
  }
  return shown;
}

std::vector<bool> EngineConverter::LockedForRetry() const {
  const size_t size = segments_.conversion_segments_size();
  std::vector<bool> locked(size);
  for (size_t i = 0; i < size;) {
    if (segments_.conversion_segment(i).candidates_size() == 0) {
      locked[i++] = true;
      continue;
    }
    const converter::Candidate& shown = GetSelectedCandidate(i);
    const size_t span =
        std::max<size_t>(1, shown.effective_converted_segment_count());
    const ReadingRange reading = ReadingFor(i, span);
    const bool stays =
        IsFixedForRetry(i) ||
        (shown.attributes & converter::Attribute::USER_DICTIONARY) != 0 ||
        std::any_of(
            live_edits_.begin(), live_edits_.end(), [&](const LiveEdit& edit) {
              return edit.manual_boundary && edit.reading.begin < reading.end &&
                     reading.begin < edit.reading.end;
            });
    for (const size_t end = std::min(size, i + span); i < end; ++i) {
      locked[i] = stays;
    }
  }
  return locked;
}

bool EngineConverter::ConvertKeepingEdits(
    const composer::Composer& composer, const commands::Context& context,
    const ConversionPreferences& preferences, const bool keep_retried) {
  if (!keep_retried) {
    // The length the user set stays.
    for (LiveEdit& edit : live_edits_) {
      if (edit.choice && edit.choice->origin == LiveChoice::Origin::kRetry) {
        edit.choice.reset();
      }
    }
    std::erase_if(live_edits_, [](const LiveEdit& edit) {
      return !edit.choice && !edit.manual_boundary;
    });
  }
  // A conversion restores the edits as live conversion does.
  const bool live_conversion = std::exchange(live_conversion_, true);
  const bool converted = Convert(composer, context, preferences);
  live_conversion_ = live_conversion;
  return converted;
}

void EngineConverter::RestoreRetryFocus(size_t reading_offset) {
  if (!CheckState(CONVERSION)) return;
  // A correction can change the boundaries, and one displayed word can
  // span several segments. Never put the list on a hidden segment.
  const size_t size = segments_.conversion_segments_size();
  size_t end = 0;
  for (size_t i = 0; i < size;) {
    const size_t next =
        std::min(size, i + std::max<size_t>(1, GetSegmentSpan(i)));
    for (size_t j = i; j < next; ++j) {
      end += segments_.conversion_segment(j).key().size();
    }
    if (reading_offset < end || next == size) {
      if (segment_index_ != i) SegmentFocusInternal(i);
      return;
    }
    i = next;
  }
}

bool EngineConverter::ReplaceForRetry(
    absl::Span<const RetryReplacement> changes) {
  if (!CheckState(CONVERSION)) return false;
  // From the end, so that the first one is focused.
  for (auto change = changes.rbegin(); change != changes.rend(); ++change) {
    if (!SelectForRetry(*change)) return false;
  }
  candidate_list_visible_ = false;
  return !changes.empty();
}

bool EngineConverter::SelectForRetry(const RetryReplacement& change) {
  if (change.segment >= segments_.conversion_segments_size()) return false;
  SegmentFocusInternal(change.segment);
  const auto selected = [&] {
    const converter::Candidate& candidate =
        GetSelectedCandidate(change.segment);
    return candidate.value == change.value &&
           candidate.effective_converted_segment_count() == change.span;
  };
  const Segment& segment = segments_.conversion_segment(change.segment);
  for (size_t i = 0; i < segment.candidates_size(); ++i) {
    const converter::Candidate& candidate = segment.candidate(i);
    if (candidate.value != change.value ||
        candidate.effective_converted_segment_count() != change.span ||
        !IsRetryWord(candidate)) {
      continue;
    }
    return SelectIdForRetry(i) && selected();
  }
  return false;
}

bool EngineConverter::SelectIdForRetry(const size_t id) {
  const converter::Candidate wanted =
      segments_.conversion_segment(segment_index_).candidate(id);
  // The list has one row for candidates of the same spelling.
  const auto selected = [&] {
    const converter::Candidate& shown = GetSelectedCandidate(segment_index_);
    return SameCandidateScope(shown, wanted) &&
           shown.reading_correction == wanted.reading_correction &&
           shown.corrected_reading == wanted.corrected_reading;
  };
  if (!candidate_list_.MoveToId(static_cast<int>(id)) || !selected()) {
    return false;
  }
  ResetResult();
  FocusSelectedCandidate();
  const ReadingRange reading =
      ReadingFor(segment_index_, wanted.effective_converted_segment_count());
  for (LiveEdit& edit : live_edits_) {
    if (edit.choice && edit.reading == reading) {
      edit.choice->origin = LiveChoice::Origin::kRetry;
    }
  }
  return selected();
}

bool EngineConverter::ReplaceReadingForRetry(const RetryReadingChange& change) {
  if (!CheckState(CONVERSION) || change.span == 0 ||
      change.segment + change.span > segments_.conversion_segments_size() ||
      change.reading.empty() || change.value.empty() ||
      change.reading == change.source ||
      ReadingFor(change.segment, change.span).key != change.source) {
    return false;
  }
  const std::vector<bool> locked = LockedForRetry();
  size_t end = 0;
  bool begins = false;
  for (size_t i = 0; i < change.segment + change.span; i = end) {
    // Words shown are replaced as a whole.
    if (i == change.segment) begins = true;
    if (i >= change.segment && locked[i]) return false;
    end = i + std::max<size_t>(1, GetSegmentSpan(i));
  }
  if (!begins || end != change.segment + change.span) return false;

  SegmentFocusInternal(change.segment);
  Segment* const segment = segments_.mutable_conversion_segment(change.segment);
  // The first row stays what the conversion of the reading typed was.
  size_t id = 1;
  bool listed = false;
  for (size_t i = 0; i < segment->candidates_size() && !listed; ++i) {
    const converter::Candidate& candidate = segment->candidate(i);
    if (candidate.value != change.value ||
        candidate.effective_converted_segment_count() != change.span) {
      continue;
    }
    // A word of the reading typed is not another reading's.
    if (!candidate.ReadsAsAnother() ||
        candidate.corrected_reading != change.reading) {
      return false;
    }
    id = i;
    listed = true;
  }
  converter::Candidate corrected;
  if (listed) {
    corrected = segment->candidate(id);
  } else {
    const converter::Candidate& first = segment->candidate(0);
    corrected.key = change.source;
    corrected.content_key = corrected.key;
    corrected.value = change.value;
    corrected.content_value = corrected.value;
    corrected.lid = first.lid;
    corrected.rid =
        segments_.conversion_segment(change.segment + change.span - 1)
            .candidate(0)
            .rid;
    corrected.cost = first.cost;
    corrected.wcost = first.wcost;
    corrected.converted_segment_count = change.span;
  }
  // Nothing of it is learned, whichever way the row came.
  corrected.reading_correction =
      converter::Candidate::ReadingCorrection::kRetried;
  corrected.typing_correction_origin.reset();
  corrected.corrected_reading = change.reading;
  if (!change.particle) {
    corrected.prefix = "→ ";
    corrected.description = absl::StrCat("<打ち間違え: ", change.reading, ">");
  }
  corrected.attributes |= converter::Attribute::TYPING_CORRECTION |
                          converter::Attribute::NO_LEARNING;
  if (listed) {
    *segment->mutable_candidate(id) = std::move(corrected);
  } else {
    *segment->insert_candidate(id) = std::move(corrected);
  }
  UpdateCandidateList();
  candidate_list_visible_ = false;
  return SelectIdForRetry(id);
}

bool EngineConverter::ShowsRetriedReadingAtEnd() const {
  if (!CheckState(CONVERSION)) return false;
  const size_t size = segments_.conversion_segments_size();
  size_t last = 0;
  for (size_t i = 0; i < size; i += std::max<size_t>(1, GetSegmentSpan(i))) {
    if (segments_.conversion_segment(i).candidates_size() == 0) return false;
    last = i;
  }
  return size > 0 && GetSelectedCandidate(last).HasRetriedReading();
}

bool EngineConverter::RestoreTypedReadings() {
  if (!CheckState(CONVERSION)) return false;
  bool restored = false;
  for (size_t i = segments_.conversion_segments_size(); i-- > 0;) {
    const Segment& segment = segments_.conversion_segment(i);
    if (segment.candidates_size() == 0) return false;
    if (!GetSelectedCandidate(i).ReadsAsAnother() || IsFixedForRetry(i)) {
      continue;
    }
    // Under a word over several segments, a later one is not shown.
    size_t head = 0;
    while (head < i) head += std::max<size_t>(1, GetSegmentSpan(head));
    if (head != i) continue;
    for (size_t j = 0; j < segment.candidates_size(); ++j) {
      const converter::Candidate& candidate = segment.candidate(j);
      if (candidate.effective_converted_segment_count() != 1 ||
          !candidate.corrected_reading.empty() || !IsRetryWord(candidate)) {
        continue;
      }
      SegmentFocusInternal(i);
      if (!SelectForRetry({i, candidate.value, 1})) return false;
      restored = true;
      break;
    }
  }
  candidate_list_visible_ = false;
  return restored;
}

bool EngineConverter::GetSelectedProperNounSpans(
    std::vector<converter::ProperNounSpan>* spans) const {
  if (spans == nullptr) {
    return false;
  }
  spans->clear();
  if (!CheckState(CONVERSION) || segments_.conversion_segments_size() == 0) {
    return false;
  }

  size_t key_offset = 0;
  size_t value_offset = 0;
  for (size_t i = 0; i < segments_.conversion_segments_size();
       i += GetSegmentSpan(i)) {
    const converter::Candidate& candidate = GetSelectedCandidate(i);
    if (candidate.key.empty() || candidate.value.empty()) {
      spans->clear();
      return false;
    }
    for (const converter::ProperNounSpan& span : candidate.proper_noun_spans) {
      // Rewriters can change a candidate after N-best generation.  Stale
      // lexical metadata must never become a protection instruction.
      if (span.key.empty() || span.value.empty() ||
          span.key_offset > candidate.key.size() ||
          span.value_offset > candidate.value.size() ||
          candidate.key.compare(span.key_offset, span.key.size(), span.key) != 0 ||
          candidate.value.compare(span.value_offset, span.value.size(),
                                  span.value) != 0) {
        continue;
      }
      converter::ProperNounSpan selected = span;
      selected.key_offset += key_offset;
      selected.value_offset += value_offset;
      spans->push_back(std::move(selected));
    }
    key_offset += candidate.key.size();
    value_offset += candidate.value.size();
  }
  return !spans->empty();
}

bool EngineConverter::GetSelectedUserDictionarySpans(
    std::vector<converter::UserDictionarySpan>* spans) const {
  if (spans == nullptr) {
    return false;
  }
  spans->clear();
  if (!CheckState(CONVERSION) || segments_.conversion_segments_size() == 0) {
    return false;
  }

  size_t key_offset = 0;
  size_t value_offset = 0;
  for (size_t i = 0; i < segments_.conversion_segments_size();
       i += GetSegmentSpan(i)) {
    const converter::Candidate& candidate = GetSelectedCandidate(i);
    if (candidate.key.empty() || candidate.value.empty()) {
      spans->clear();
      return false;
    }
    if (candidate.attributes & converter::Attribute::USER_DICTIONARY) {
      for (const converter::UserDictionarySpan& span :
           candidate.user_dictionary_spans) {
        // Rewriters can invalidate offsets. Verify both strings at the
        // original offsets; never relocate a stale span by substring search.
        if (span.key.empty() || span.value.empty() ||
            span.key_offset > candidate.key.size() ||
            span.value_offset > candidate.value.size() ||
            candidate.key.compare(span.key_offset, span.key.size(),
                                  span.key) != 0 ||
            candidate.value.compare(span.value_offset, span.value.size(),
                                    span.value) != 0) {
          continue;
        }
        converter::UserDictionarySpan selected = span;
        selected.key_offset += key_offset;
        selected.value_offset += value_offset;
        spans->push_back(std::move(selected));
      }
    }
    key_offset += candidate.key.size();
    value_offset += candidate.value.size();
  }
  return !spans->empty();
}

void EngineConverter::FillOutput(const composer::Composer& composer,
                                 commands::Output* output) const {
  if (!output) {
    LOG(ERROR) << "output is nullptr.";
    return;
  }
  if (result_.has_value()) {
    FillResult(output->mutable_result());
  }
  if (CheckState(COMPOSITION)) {
    if (!composer.Empty()) {
      output::FillPreedit(composer, output->mutable_preedit());
    }
  }

  MaybeFillConfig(updated_command_, output);

  if (!IsActive()) {
    return;
  }

  // Composition on Suggestion
  if (CheckState(SUGGESTION)) {
    // When the suggestion comes from zero query suggestion, the
    // composer is empty.  In that case, preedit is not rendered.
    if (!composer.Empty()) {
      output::FillPreedit(composer, output->mutable_preedit());
    }
  } else if (CheckState(PREDICTION | CONVERSION)) {
    // Conversion on Prediction or Conversion
    FillConversion(output->mutable_preedit());
  }
  if (retired_prediction_) return;

  // Candidate list
  if (CheckState(SUGGESTION | PREDICTION | CONVERSION) &&
      candidate_list_visible_) {
    FillCandidateWindow(output->mutable_candidate_window());
  }

  // All candidate words
  if (CheckState(SUGGESTION | PREDICTION | CONVERSION)) {
    FillAllCandidateWords(output->mutable_all_candidate_words());
    // The bounds check must happen before mutable_incognito_candidate_words()
    // so that the field is not materialized (and hence
    // has_incognito_candidate_words() stays false) when the incognito
    // prediction produced no segments.
    if (request_->fill_incognito_candidate_words() &&
        segment_index_ < incognito_segments_.conversion_segments_size()) {
      FillIncognitoCandidateWords(output->mutable_incognito_candidate_words());
    }
  }

  // For debug. Removed candidate words through the conversion process.
  if (CheckState(SUGGESTION | PREDICTION | CONVERSION)) {
    output::FillRemovedCandidates(
        segments_.conversion_segment(segment_index_),
        output->mutable_removed_candidate_words_for_debug());
  }
}

std::unique_ptr<EngineConverterInterface>
EngineConverter::CloneForSuggestion() const {
  if (!CheckState(CONVERSION)) {
    return EngineConverterInterface::CloneForSuggestion();
  }
  // Cancel clears all current candidates. Copy only what survives it,
  // including the same learning lifetime and undo identifier.
  std::unique_ptr<EngineConverter> copy(
      new EngineConverter(learning_context_, request_, config_));
  copy->live_conversion_ = live_conversion_;
  copy->client_revision_ = client_revision_;
  copy->conversion_preferences_ = conversion_preferences_;
  copy->request_type_ = request_type_;
  copy->selection_shortcut_ = selection_shortcut_;
  copy->use_cascading_window_ = use_cascading_window_;
  copy->updated_command_ = updated_command_;
  copy->segments_.set_max_history_segments_size(
      segments_.max_history_segments_size());
  copy->segments_.set_revert_id(segments_.revert_id());
  for (const auto& part : segments_.history_segments()) {
    *copy->segments_.add_segment() = part;
  }
  return copy;
}

EngineConverter* EngineConverter::Clone() const {
  EngineConverter* engine_converter =
      new EngineConverter(learning_context_, request_, config_);
  *engine_converter = *this;

  if (engine_converter->CheckState(SUGGESTION | PREDICTION | CONVERSION)) {
    // UpdateCandidateList() is not simple setter and it uses some members.
    engine_converter->UpdateCandidateList();
    engine_converter->candidate_list_.MoveToId(candidate_list_.focused_id());
    engine_converter->SetCandidateListVisible(candidate_list_visible_);
  }

  return engine_converter;
}

void EngineConverter::ResetResult() { result_.Clear(); }

void EngineConverter::ResetState(bool keep_live_edits) {
  replacement_.reset();
  if (!keep_live_edits || !live_conversion_) {
    live_edits_.clear();
  }
  suggestion_prefix_size_ = 0;
  echo_ids_.clear();
  retired_prediction_ = false;
  state_ = COMPOSITION;
  segment_index_ = 0;
  previous_suggestions_.clear();
  candidate_list_visible_ = false;
  candidate_list_.Clear();
  selected_candidate_indices_.clear();
  promotions_.clear();
  incognito_segments_.Clear();
}

void EngineConverter::FocusSelectedCandidate(bool explicit_selection) {
  UpdateSelectedCandidateIndex();
  // A click or keyboard selection of the first correction is explicit even
  // when it shares the top spelling of the ordinary dictionary candidate.
  const int id = GetCandidateIndexForConverter(segment_index_);
  if (id == 0) {
    auto* candidate = segments_.mutable_conversion_segment(segment_index_)
                          ->mutable_candidate(0);
    if (candidate->HasTypingCorrectionReading()) {
      candidate->attributes |= converter::Attribute::RERANKED;
    }
  }
  replacement_.reset();
  const bool confirmed_surface =
      explicit_selection && id == 0 && CheckState(CONVERSION) &&
      request_type_ == ConversionRequest::CONVERSION &&
      conversion_preferences_.use_history && suggestion_prefix_size_ == 0 &&
      segments_.conversion_segments_size() == 1 &&
      segments_.conversion_segment(0).candidate(0).automatic_surface;
  if ((id > 0 || confirmed_surface) && CheckState(CONVERSION) &&
      !ConversionRequest::IsIncognitoMode(*config_, *request_)) {
    replacement_ = segments_.SingleChoiceAt(id);
  }
  SegmentFocus(id);
}

void EngineConverter::SegmentFocus(int id) {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  struct VisibleNumber {
    size_t index;
    std::string key;
    std::string value;
    std::string digits;
  };
  std::vector<VisibleNumber> before;
  if (CheckState(CONVERSION)) {
    const auto& selected =
        segments_.conversion_segment(segment_index_).candidate(id);
    // Let the focus rewriter decide whether the source can affect numbers;
    // its representation alone is not evidence of a linked width change.
    if (!(selected.attributes & converter::Attribute::COMMAND_CANDIDATE)) {
      for (size_t i =
               segment_index_ + selected.effective_converted_segment_count();
           i < segments_.conversion_segments_size();) {
        const auto& segment = segments_.conversion_segment(i);
        if (segment.candidates_size() == 0) break;
        const auto& candidate = segment.candidate(0);
        const size_t span = candidate.effective_converted_segment_count();
        if (span == 1 &&
            !(candidate.attributes & converter::Attribute::COMMAND_CANDIDATE)) {
          if (auto digits = DecimalDigits(candidate.value)) {
            before.push_back({i, std::string(segment.key()), candidate.value,
                              std::move(*digits)});
          }
        }
        i += span;
      }
    }
  }
  RememberLiveChoice(id);
  if (!converter_->FocusSegmentValue(&segments_, segment_index_, id)) {
    LOG(ERROR) << "FocusSegmentValue failed";
  }
  // The lower rewriter can change an already selected neighbor. Record only
  // a width change that actually happened to the same digits and coverage.
  // In particular, a same-spelling multi-segment result is not this edit.
  if (before.empty()) return;
  size_t next_visible = segment_index_ + GetSegmentSpan(segment_index_);
  for (const VisibleNumber& number : before) {
    while (next_visible < number.index &&
           next_visible < segments_.conversion_segments_size()) {
      const Segment& segment = segments_.conversion_segment(next_visible);
      if (segment.candidates_size() == 0) return;
      next_visible += segment.candidate(0).effective_converted_segment_count();
    }
    if (next_visible != number.index ||
        next_visible >= segments_.conversion_segments_size()) {
      continue;
    }
    Segment* segment = segments_.mutable_conversion_segment(next_visible);
    if (segment->key() != number.key || segment->candidates_size() == 0)
      continue;
    auto* candidate = segment->mutable_candidate(0);
    if (candidate->value == number.value ||
        candidate->effective_converted_segment_count() != 1 ||
        (candidate->attributes & converter::Attribute::COMMAND_CANDIDATE) ||
        (candidate->ranking_constraints &
         converter::RankingConstraint::NO_TOP) ||
        DecimalDigits(candidate->value) != number.digits) {
      continue;
    }
    // A formerly explicit spelling can become the automatic answer again.
    // This promotion did not supply the signal of an explicit rerank.
    candidate->attributes &= ~converter::Attribute::RERANKED;
    RememberLiveEdit(
        number.index, /*span=*/1,
        LiveChoice{*candidate, LiveChoice::Origin::kLinkedNumberWidth});
  }
}

void EngineConverter::SegmentFix() {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  const int id = GetCandidateIndexForConverter(segment_index_);
  Promotion promotion;
  if (id != 0) {
    const auto& selected = GetSelectedCandidate(segment_index_);
    promotion = {id, selected.value,
                 selected.effective_converted_segment_count()};
  }
  if (!converter_->CommitSegmentValue(&segments_, segment_index_, id)) {
    LOG(WARNING) << "CommitSegmentValue failed";
    return;
  }
  if (id != 0) {
    promotions_.resize(segments_.conversion_segments_size());
    promotions_[segment_index_] = std::move(promotion);
  }
  // CommitSegmentValue moves the selected candidate to candidate(0),
  // so reset the selected index for this segment to 0.
  if (segment_index_ < selected_candidate_indices_.size()) {
    selected_candidate_indices_[segment_index_] = 0;
  }
}

void EngineConverter::RestoreSegmentFocus(size_t index) {
  segment_index_ = index;
  RespectFocusBoundary(segments_, index);
  int id = 0;
  if (index < promotions_.size()) {
    const Promotion saved = std::exchange(promotions_[index], {});
    Segment* segment = segments_.mutable_conversion_segment(index);
    // Choosing a paired bracket or a number elsewhere can change this
    // segment's first candidate. Keep that change if it superseded the choice.
    if (saved.id != 0 && segment->is_valid_index(saved.id) &&
        segment->candidates_size() > 1 &&
        segment->candidate(0).value == saved.value &&
        segment->candidate(0).effective_converted_segment_count() ==
            saved.segment_count) {
      id = saved.id;
      if (id < 0) {
        // A transliteration was copied to the front, not moved out of its
        // separate list.
        segment->pop_front_candidate();
      } else {
        segment->move_candidate(0, id);
      }
    }
  }
  if (id == 0) {
    // A linked choice can push kana off the first page. Leave restored
    // candidate orders and other segments' temporary promotions alone.
    PlaceKanaCandidates(segments_.conversion_segments().subrange(index, 1));
  }
  UpdateCandidateList();
  if (id != 0 && candidate_list_.MoveToId(id)) {
    UpdateSelectedCandidateIndex();
  }
}

void EngineConverter::GetPreedit(const size_t index, const size_t size,
                                 std::string* preedit) const {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  DCHECK(index + size <= segments_.conversion_segments_size());
  DCHECK(preedit);

  preedit->clear();
  if (CheckState(CONVERSION)) {
    const size_t end = index + size;
    for (size_t i = index; i < end; i += GetSegmentSpan(i)) {
      const Segment& segment = segments_.conversion_segment(i);
      const converter::Candidate& candidate = GetSelectedCandidate(i);
      if (candidate.effective_converted_segment_count() > 1 &&
          !candidate.key.empty()) {
        preedit->append(candidate.key);
      } else {
        preedit->append(segment.key());
      }
    }
  } else {
    DCHECK(CheckState(SUGGESTION | PREDICTION));
    // In suggestion or prediction modes, each key may have
    // different keys, so content_key is used although it is
    // possibly dropped the conjugational word (ex. the content_key
    // of "はしる" is "はし").
    for (size_t i = index; i < size; ++i) {
      preedit->append(GetSelectedCandidate(i).content_key);
    }
  }
}

void EngineConverter::GetConversion(const size_t index, const size_t size,
                                    std::string* conversion) const {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  DCHECK(index + size <= segments_.conversion_segments_size());
  DCHECK(conversion);

  conversion->clear();
  const size_t end = index + size;
  for (size_t i = index; i < end; i += GetSegmentSpan(i)) {
    conversion->append(GetSelectedCandidateValue(i));
  }
}

void EngineConverter::UpdateResultTokens(const size_t index,
                                         const size_t size) {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  DCHECK(index + size <= segments_.conversion_segments_size());

  auto add_tokens = [this](absl::string_view content_key,
                           absl::string_view content_value,
                           absl::string_view functional_key,
                           absl::string_view functional_value) {
    commands::ResultToken* token1 = result_.add_tokens();
    token1->set_key(content_key);
    token1->set_value(content_value);
    if (!functional_key.empty() || !functional_value.empty()) {
      commands::ResultToken* token2 = result_.add_tokens();
      token2->set_key(functional_key);
      token2->set_value(functional_value);
    }
  };

  const size_t end = index + size;
  for (size_t i = index; i < end; i += GetSegmentSpan(i)) {
    const int cand_idx = GetCandidateIndexForConverter(i);
    const converter::Candidate& candidate =
        segments_.conversion_segment(i).candidate(cand_idx);
    const int first_token_idx = result_.tokens_size();

    for (const auto& it : candidate.inner_segments()) {
      add_tokens(it.GetContentKey(), it.GetContentValue(),
                 it.GetFunctionalKey(), it.GetFunctionalValue());
    }
    // Set lid and rid to the first and last tokens respectively.
    // Other lids and rids are filled with the default POS (i.e. -1 as unknown).
    const int last_token_idx = result_.tokens_size() - 1;
    DCHECK_GE(last_token_idx, first_token_idx);
    result_.mutable_tokens(first_token_idx)->set_lid(candidate.lid);
    result_.mutable_tokens(last_token_idx)->set_rid(candidate.rid);
  }
}

size_t EngineConverter::GetConsumedPreeditSize(const size_t index,
                                               const size_t size) const {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  DCHECK(index + size <= segments_.conversion_segments_size());

  if (CheckState(SUGGESTION | PREDICTION)) {
    DCHECK_EQ(1, size);
    const Segment& segment = segments_.conversion_segment(0);
    const int id = GetCandidateIndexForConverter(0);
    const converter::Candidate& candidate = segment.candidate(id);
    return (candidate.attributes & converter::Attribute::PARTIALLY_KEY_CONSUMED)
               ? candidate.consumed_key_size
               : kConsumedAllCharacters;
  }

  DCHECK(CheckState(CONVERSION));
  // If the selected candidate on the first segment covers all conversion
  // segments, all characters are considered consumed.
  if (IsFullSentenceCandidateSelected()) {
    return kConsumedAllCharacters;
  }
  size_t result = 0;
  for (size_t i = index; i < size; ++i) {
    const int id = GetCandidateIndexForConverter(i);
    const converter::Candidate& candidate =
        segments_.conversion_segment(i).candidate(id);
    DCHECK(
        !(candidate.attributes & converter::Attribute::PARTIALLY_KEY_CONSUMED));
    result += segments_.conversion_segment(i).key_len();
  }
  return result;
}

std::optional<converter::Candidate::Command> EngineConverter::GetSelectedCommand(
    size_t index, size_t size) const {
  const size_t end = index + size;
  for (size_t i = index; i < end; i += GetSegmentSpan(i)) {
    const converter::Candidate& candidate = GetSelectedCandidate(i);
    if (candidate.attributes & converter::Attribute::COMMAND_CANDIDATE) {
      return candidate.command;
    }
  }
  return std::nullopt;
}

bool EngineConverter::MaybePerformCommandCandidate(const size_t index,
                                                   const size_t size) {
  const auto command = GetSelectedCommand(index, size);
  if (!command.has_value()) {
    return false;
  }
  // A command cancels the conversion after executing its action.
  switch (*command) {
    case converter::Candidate::DEFAULT_COMMAND:
      break;
    case converter::Candidate::ENABLE_INCOGNITO_MODE:
    case converter::Candidate::DISABLE_INCOGNITO_MODE:
    case converter::Candidate::ENABLE_PRESENTATION_MODE:
    case converter::Candidate::DISABLE_PRESENTATION_MODE:
    case converter::Candidate::ENABLE_LIVE_CONVERSION:
    case converter::Candidate::DISABLE_LIVE_CONVERSION:
      updated_command_ = *command;
      break;
    default:
      LOG(WARNING) << "Unknown command: " << *command;
      break;
  }
  return true;
}

bool EngineConverter::UpdateResult(size_t index, size_t size,
                                   size_t* consumed_key_size) {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));

  // If command candidate is performed, result is not updated and
  // returns false.
  if (MaybePerformCommandCandidate(index, size)) {
    return false;
  }

  std::string preedit, conversion;
  GetPreedit(index, size, &preedit);
  GetConversion(index, size, &conversion);
  if (consumed_key_size) {
    *consumed_key_size = GetConsumedPreeditSize(index, size);
  }
  output::FillConversionResult(preedit, conversion, &result_);
  output::FillCursorOffsetResult(CalculateCursorOffset(conversion), &result_);
  UpdateResultTokens(index, size);
  return true;
}

namespace {
// Convert transliteration::TransliterationType to id used in the
// converter.  The id number are negative values, and 0 of
// transliteration::TransliterationType is bound for -1 of the id.
int GetT13nId(const transliteration::TransliterationType type) {
  return -(type + 1);
}
}  // namespace

void EngineConverter::AppendCandidateList() {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));

  // Meta candidates are added iff |candidate_list_| is empty.
  // This is because if |candidate_list_| is not empty we cannot decide
  // where to add meta candidates, especially use_cascading_window flag
  // is true (If there are two or more sub candidate lists, and existent
  // meta candidates are not located in the same list (distributed over
  // some lists), the most appropriate location to be added new meta candidates
  // cannot be decided).
  const bool add_meta_candidates = (candidate_list_.size() == 0);

  DCHECK_LT(segment_index_, segments_.conversion_segments_size());
  const Segment& segment = segments_.conversion_segment(segment_index_);

  // A whole-word alternative must remain separately selectable across a
  // manual boundary, including one restored during live typing. Ordinary
  // lists still group by spelling so corrections keep their usual order.
  const bool distinguish_spans =
      CheckState(CONVERSION) &&
      (segments_.resized() ||
       (live_conversion_ && std::any_of(live_edits_.begin(), live_edits_.end(),
                                        [](const LiveEdit& edit) {
                                          return edit.manual_boundary;
                                        })));
  for (size_t i = candidate_list_.next_available_id();
       i < segment.candidates_size(); ++i) {
    // Keep original IDs even when the first or a middle row is omitted.
    // The only-echo list stays addressable by Tab, not by passive actions.
    if (!OnlyRepeatedPreedit() && IsOmittedSuggestion(i)) {
      continue;
    }
    const converter::Candidate& c = segment.candidate(i);
    candidate_list_.AddCandidate(
        i, c.value, distinguish_spans ? c.effective_converted_segment_count() : 1);
    // if candidate has spelling correction attribute,
    // always display the candidate to let user know the
    // miss spelled candidate.
    if (i < 10 && (segment.candidate(i).attributes &
                   converter::Attribute::SPELLING_CORRECTION)) {
      candidate_list_visible_ = true;
    }
  }

  const bool focused =
      (request_type_ != ConversionRequest::SUGGESTION &&
       request_type_ != ConversionRequest::PARTIAL_SUGGESTION &&
       request_type_ != ConversionRequest::PARTIAL_PREDICTION);
  candidate_list_.set_focused(focused);

  if (segment.meta_candidates_size() == 0) {
    // For suggestion mode, it is natural that T13N is not initialized.
    if (CheckState(SUGGESTION)) {
      return;
    }
    // For other modes, records |segment| just in case.
    MOZC_VLOG(1) << "T13N is not initialized: " << segment.key();
    return;
  }

  if (!add_meta_candidates) {
    return;
  }

  // Set transliteration candidates
  CandidateList* transliterations;
  if (use_cascading_window_) {
    // Kept in a hidden entry, last, for the keys that pick a kind (F6 to
    // F10): the list shows one row of candidates, where hiragana and
    // katakana are already, and the next and the previous candidate walk
    // only those.
    transliterations = candidate_list_.AddSubCandidateList();
    transliterations->set_rotate(false);
    transliterations->set_focused(true);
    transliterations->set_hidden(true);
  } else {
    transliterations = &candidate_list_;
  }

  // Add transliterations.
  for (size_t i = 0; i < transliteration::NUM_T13N_TYPES; ++i) {
    const transliteration::TransliterationType type =
        transliteration::TransliterationTypeArray[i];
    const absl::string_view value = segment.meta_candidate(i).value;
    Attributes attributes = GetT13nAttributes(type);
    // The kana transliterations of letters and digits are those characters
    // in the width the preedit uses: with half-width alphanumerics, the
    // katakana of "m" is "m". Such a candidate is not full width, and it is
    // merged with the half-width ASCII one of the same value; marked full
    // width, it would be taken for "ｍ" by F9.
    if ((attributes & FULL_WIDTH) && !(attributes & ASCII) &&
        Util::GetFormType(value) == Util::HALF_WIDTH) {
      attributes = (attributes & ~FULL_WIDTH) | HALF_WIDTH;
    }
    transliterations->AddCandidateWithAttributes(GetT13nId(type), value,
                                                 attributes);
  }
}

void EngineConverter::UpdateCandidateList() {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  candidate_list_.Clear();
  AppendCandidateList();
}

int EngineConverter::GetCandidateIndexForConverter(
    const size_t segment_index) const {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  // If segment_index does not point to the focused segment, the value
  // should be always zero.
  if (segment_index != segment_index_) {
    return 0;
  }
  return candidate_list_.focused_id();
}

std::string EngineConverter::GetSelectedCandidateValue(
    const size_t segment_index) const {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  const int id = GetCandidateIndexForConverter(segment_index);
  const converter::Candidate& candidate =
      segments_.conversion_segment(segment_index).candidate(id);
  if (candidate.attributes & converter::Attribute::COMMAND_CANDIDATE) {
    // Return an empty string, however this path should not be reached.
    return "";
  }
  return candidate.value;
}

const converter::Candidate& EngineConverter::GetSelectedCandidate(
    const size_t segment_index) const {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  const int id = GetCandidateIndexForConverter(segment_index);
  return segments_.conversion_segment(segment_index).candidate(id);
}

size_t EngineConverter::GetSegmentSpan(const size_t segment_index) const {
  return GetSelectedCandidate(segment_index).effective_converted_segment_count();
}

bool EngineConverter::IsFullSentenceCandidateSelected() const {
  if (segment_index_ != 0) {
    return false;
  }
  return GetSelectedCandidate(0).effective_converted_segment_count() >=
         segments_.conversion_segments_size();
}

void EngineConverter::FillConversion(commands::Preedit* preedit) const {
  DCHECK(CheckState(PREDICTION | CONVERSION));
  output::FillConversion(segments_, segment_index_,
                         candidate_list_.focused_id(), preedit);
}

void EngineConverter::FillResult(commands::Result* result) const {
  *result = result_;
}

void EngineConverter::FillCandidateWindow(
    commands::CandidateWindow* candidate_window) const {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  if (!candidate_list_visible_) {
    return;
  }

  // The position to display the candidate window.
  size_t position = 0;
  std::string conversion;
  for (size_t i = 0; i < segment_index_; i += GetSegmentSpan(i)) {
    position += Util::CharsLen(GetSelectedCandidate(i).value);
  }

  // Temporarily added to see if this condition is really satisfied in the
  // real world or not.
#ifdef CHANNEL_DEV
  CHECK_LT(0, segments_.conversion_segments_size());
#endif  // CHANNEL_DEV
  if (segment_index_ >= segments_.conversion_segments_size()) {
    LOG(WARNING) << "Invalid segment_index_: " << segment_index_
                 << ", segments_size: " << segments_.conversion_segments_size();
    return;
  }

  const Segment& segment = segments_.conversion_segment(segment_index_);
  output::FillCandidateWindow(segment, candidate_list_, position,
                              candidate_window,
                              AllowsLastCandidateSuppression());
  // The renderer owns only presentation. The server annotates which visible
  // candidate matches the persisted pin for the exact single-segment reading.
  if (CanUseCandidatePins()) {
    candidate_window->set_pin_reading(std::string(segment.key()));
    const auto pinned = PinnedCandidateStore::Instance().Lookup(segment.key());
    for (auto& c : *candidate_window->mutable_candidate()) {
      if (!c.has_id()) continue;
      c.set_pin_eligible(CanPinCandidate(c.id(), segment.key(), c.value()));
      if (pinned.has_value()) c.set_pinned(c.value() == *pinned);
    }
  }

  // Shortcut keys
  if (CheckState(PREDICTION | CONVERSION)) {
    output::FillShortcuts(GetCandidateShortcuts(selection_shortcut_),
                          candidate_window);
  }

  // Store category
  switch (request_type_) {
    case ConversionRequest::CONVERSION:
      candidate_window->set_category(commands::CONVERSION);
      break;
    case ConversionRequest::PREDICTION:
      candidate_window->set_category(commands::PREDICTION);
      break;
    case ConversionRequest::SUGGESTION:
      candidate_window->set_category(commands::SUGGESTION);
      break;
    case ConversionRequest::PARTIAL_PREDICTION:
      // Not PREDICTION because we do not want to get focused candidate.
      candidate_window->set_category(commands::SUGGESTION);
      break;
    case ConversionRequest::PARTIAL_SUGGESTION:
      candidate_window->set_category(commands::SUGGESTION);
      break;
    default:
      LOG(WARNING) << "Unknown request type: " << request_type_;
      candidate_window->set_category(commands::CONVERSION);
      break;
  }

  if (candidate_window->has_usages()) {
    candidate_window->mutable_usages()->set_category(commands::USAGE);
  }
  if (candidate_window->has_sub_candidate_window()) {
    // TODO(komatsu): Subcandidate is not always for transliterations.
    // The category of the sub candidate window should be checked.
    candidate_window->mutable_sub_candidate_window()->set_category(
        commands::TRANSLITERATION);
  }

  // Store display type
  candidate_window->set_display_type(commands::MAIN);
  if (candidate_window->has_usages()) {
    candidate_window->mutable_usages()->set_display_type(commands::CASCADE);
  }
  if (candidate_window->has_sub_candidate_window()) {
    // TODO(komatsu): Sub candidate window is not always for transliterations.
    // The category of the sub candidate window should be checked.
    candidate_window->mutable_sub_candidate_window()->set_display_type(
        commands::CASCADE);
  }

  // Store footer.
  output::FillFooter(candidate_window->category(), candidate_window);
}

void EngineConverter::FillAllCandidateWords(
    commands::CandidateList* candidates) const {
  DCHECK(CheckState(SUGGESTION | PREDICTION | CONVERSION));
  commands::Category category;
  switch (request_type_) {
    case ConversionRequest::CONVERSION:
      category = commands::CONVERSION;
      break;
    case ConversionRequest::PREDICTION:
      category = commands::PREDICTION;
      break;
    case ConversionRequest::SUGGESTION:
      category = commands::SUGGESTION;
      break;
    case ConversionRequest::PARTIAL_PREDICTION:
      // Not PREDICTION because we do not want to get focused candidate.
      category = commands::SUGGESTION;
      break;
    case ConversionRequest::PARTIAL_SUGGESTION:
      category = commands::SUGGESTION;
      break;
    default:
      LOG(WARNING) << "Unknown request type: " << request_type_;
      category = commands::CONVERSION;
      break;
  }

  if (segment_index_ >= segments_.conversion_segments_size()) {
    LOG(WARNING) << "Invalid segment_index_: " << segment_index_
                 << ", segments_size: " << segments_.conversion_segments_size();
    return;
  }
  const Segment& segment = segments_.conversion_segment(segment_index_);
  output::FillAllCandidateWords(segment, candidate_list_, category, candidates,
                                AllowsLastCandidateSuppression());
}

void EngineConverter::FillIncognitoCandidateWords(
    commands::CandidateList* candidates) const {
  // |incognito_segments_| can be empty when the incognito prediction failed
  // to produce suggestions (e.g. no user history in incognito mode).  The
  // caller (FillOutput) checks the size before materializing the output field,
  // so this precondition is guaranteed to hold here.
  DCHECK_LT(segment_index_, incognito_segments_.conversion_segments_size());
  const Segment& segment =
      incognito_segments_.conversion_segment(segment_index_);
  for (size_t i = 0; i < segment.candidates_size(); ++i) {
    commands::CandidateWord* candidate_word_proto =
        candidates->add_candidates();
    const converter::Candidate cand = segment.candidate(i);

    candidate_word_proto->set_id(i);
    candidate_word_proto->set_index(i);
    candidate_word_proto->set_key(cand.key);
    candidate_word_proto->set_value(cand.value);
  }
}

void EngineConverter::SetRequest(
    std::shared_ptr<const commands::Request> request) {
  DCHECK(request);
  request_ = std::move(request);
  candidate_list_.set_page_size(request_->candidate_page_size());
}

void EngineConverter::SetConfig(std::shared_ptr<const config::Config> config,
                                bool live_conversion) {
  DCHECK(config);
  config_ = std::move(config);
  live_conversion_ = live_conversion;
  if (!live_conversion_ && !CheckState(CONVERSION)) {
    live_edits_.clear();
  }
  updated_command_ = converter::Candidate::DEFAULT_COMMAND;
  selection_shortcut_ = config_->selection_shortcut();
  use_cascading_window_ = config_->use_cascading_window();
}

void EngineConverter::OnStartComposition(const commands::Context& context) {
  live_edits_.clear();
  bool revision_changed = false;
  if (context.has_revision()) {
    revision_changed = (context.revision() != client_revision_);
    client_revision_ = context.revision();
  }

  if (!context.has_preceding_text()) {
    // In this case, reset history segments when the revision is mismatched.
    if (revision_changed) {
      converter_->ResetConversion(&segments_);
    }
    return;
  }

  absl::string_view preceding_text = context.preceding_text();
  // If preceding text is empty, it is OK to reset the history segments by
  // calling ResetConversion.
  if (preceding_text.empty()) {
    converter_->ResetConversion(&segments_);

    return;
  }

  // Hereafter, we keep the existing history segments as long as it is
  // consistent with the preceding text even when revision_changed is true.
  std::string history_text;
  for (const Segment& segment : segments_) {
    if (segment.segment_type() != Segment::HISTORY) {
      break;
    }
    if (segment.candidates_size() == 0) {
      break;
    }
    history_text.append(segment.candidate(0).value);
  }

  if (!history_text.empty()) {
    // Compare |preceding_text| with |history_text| to check if the history
    // segments are still valid or not.
    DCHECK(!preceding_text.empty());
    DCHECK(!history_text.empty());
    if (preceding_text.size() > history_text.size()) {
      if (preceding_text.ends_with(history_text)) {
        // History segments seem to be consistent with preceding text.
        return;
      }
    } else {
      if (history_text.ends_with(preceding_text)) {
        // History segments seem to be consistent with preceding text.
        return;
      }
    }
  }

  // Here we reconstruct history segments from |preceding_text| regardless
  // of revision mismatch. If it fails the history segments is cleared anyway.
  if (!converter_->ReconstructHistory(&segments_, preceding_text)) {
    LOG(WARNING) << "ReconstructHistory failed.";
    DLOG(WARNING) << "preceding_text: " << preceding_text
                  << ", segments: " << segments_.DebugString();

    return;
  }

}

void EngineConverter::UpdateSelectedCandidateIndex() {
  int index;
  const Candidate& focused_candidate = candidate_list_.focused_candidate();
  if (focused_candidate.HasSubcandidateList()) {
    const int t13n_index =
        focused_candidate.subcandidate_list().focused_index();
    index = -1 - t13n_index;
  } else {
    // TODO(hsumita): Use id instead of focused index.
    index = candidate_list_.focused_index();
  }
  selected_candidate_indices_[segment_index_] = index;
}

void EngineConverter::InitializeSelectedCandidateIndices() {
  replacement_.reset();
  promotions_.clear();
  selected_candidate_indices_.clear();
  selected_candidate_indices_.resize(segments_.conversion_segments_size());
}

void EngineConverter::UpdateCandidateStats(absl::string_view base_name,
                                           int32_t index) {
  std::string name;
  if (index < 0) {
    name = "TransliterationCandidates";
    index = -1 - index;
  } else {
    absl::StrAppend(&name, base_name, "Candidates");
  }

  if (index <= 9) {
    absl::StrAppend(&name, index);
  } else {
    name += "GE10";
  }
}

void EngineConverter::CommitSegmentsSize(
    EngineConverterInterface::State commit_state,
    const commands::Context& context) {
  size_t commit_segment_size = 0;
  switch (commit_state) {
    case COMPOSITION:
      commit_segment_size = 0;
      break;
    case SUGGESTION:
    case PREDICTION:
      commit_segment_size = 1;
      break;
    case CONVERSION:
      commit_segment_size = segments_.conversion_segments_size();
      break;
    default:
      LOG(DFATAL) << "Unexpected state: " << commit_state;
  }
  CommitSegmentsSize(commit_segment_size);
}

void EngineConverter::CommitSegmentsSize(size_t commit_segments_size) {
  CHECK_LE(commit_segments_size, selected_candidate_indices_.size());
  const auto it = selected_candidate_indices_.begin();
  selected_candidate_indices_.erase(it, it + commit_segments_size);
}

// Sets request type and update the engine_converter's state
void EngineConverter::SetRequestType(
    ConversionRequest::RequestType request_type,
    ConversionRequest::Options& options) {
  request_type_ = request_type;
  options.request_type = request_type;
  options.include_conversion_results =
      port::IsMacos() && !request_->mixed_conversion() &&
      (request_type == ConversionRequest::SUGGESTION ||
       request_type == ConversionRequest::PREDICTION);
}

}  // namespace engine
}  // namespace mozc
