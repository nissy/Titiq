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

#include "rewriter/collocation_rewriter.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/status/statusor.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "base/bits.h"
#include "base/util.h"
#include "base/vlog.h"
#include "converter/attribute.h"
#include "converter/candidate.h"
#include "converter/segments.h"
#include "dictionary/dictionary_interface.h"
#include "dictionary/dictionary_token.h"
#include "dictionary/pos_matcher.h"
#include "request/conversion_request.h"
#include "rewriter/collocation_util.h"
#include "rewriter/rewriter_interface.h"
#include "storage/existence_filter.h"

namespace mozc {
namespace collocation_rewriter_internal {

using ::mozc::storage::ExistenceFilter;

absl::StatusOr<CollocationFilter> CollocationFilter::Create(
    absl::string_view data) {
  absl::StatusOr<ExistenceFilter> filter =
      ExistenceFilter::Read(MakeAlignedConstSpan<uint32_t>(data));
  if (!filter.ok()) {
    return filter.status();
  }
  return CollocationFilter(*std::move(filter));
}

bool CollocationFilter::Exists(const absl::string_view left,
                               const absl::string_view right) const {
  if (left.empty() || right.empty()) {
    return false;
  }
  return filter_.Exists({left, right});
}

absl::StatusOr<SuppressionFilter> SuppressionFilter::Create(
    absl::string_view data) {
  absl::StatusOr<ExistenceFilter> filter =
      ExistenceFilter::Read(MakeAlignedConstSpan<uint32_t>(data));
  if (!filter.ok()) {
    return filter.status();
  }
  return SuppressionFilter(*std::move(filter));
}

bool SuppressionFilter::Exists(const converter::Candidate& cand) const {
  // TODO(noriyukit): We should share key generation rule with
  // gen_collocation_suppression_data_main.cc.
  return filter_.Exists({cand.content_value, "\t", cand.content_key});
}

}  // namespace collocation_rewriter_internal

namespace {

using ::mozc::collocation_rewriter_internal::CollocationFilter;
using ::mozc::collocation_rewriter_internal::SuppressionFilter;

constexpr size_t kCandidateSize = 12;
constexpr int kMaxCostDiff = 3453;  // -500*log(1/1000)

// For collocation, we use two segments.
enum SegmentLookupType {
  LEFT,
  RIGHT,
};

// returns true if the given string contains number including Kanji.
bool ContainsNumber(const absl::string_view str) {
  for (ConstChar32Iterator iter(str); !iter.Done(); iter.Next()) {
    if (CollocationUtil::IsNumber(iter.Get())) {
      return true;
    }
  }
  return false;
}

// Returns true if value matches the pattern XXXPPPYYY, where XXX is a Kanji
// sequence, PPP is the given pattern, and YYY is a sequence containing at least
// one Kanji character. In the value matches the pattern, XXX and YYY are
// substituted to |first_content| and |second|, respectively. Returns false if
// the value isn't of the form XXXPPPYYY.
bool ParseCompound(const absl::string_view value,
                   const absl::string_view pattern,
                   absl::string_view* first_content,
                   absl::string_view* second) {
  DCHECK(!value.empty());
  DCHECK(!pattern.empty());

  // Find the |first_content| candidate and check if it consists of Kanji only.
  absl::string_view::const_iterator pattern_begin =
      std::find(value.begin(), value.end(), pattern[0]);
  if (pattern_begin == value.end()) {
    return false;
  }
  *first_content = absl::string_view(
      value.data(), std::distance(value.begin(), pattern_begin));
  if (!Util::IsScriptType(*first_content, Util::KANJI)) {
    return false;
  }

  // Check if the middle part matches |pattern|.
  const absl::string_view remaining_value =
      absl::ClippedSubstr(value, first_content->size());
  if (!remaining_value.starts_with(pattern)) {
    return false;
  }

  // Check if the last substring is eligible for |second|.
  *second = absl::ClippedSubstr(remaining_value, pattern.size());
  if (second->empty() || !Util::ContainsScriptType(*second, Util::KANJI)) {
    return false;
  }

  // Just verify that |value| = |first_content| + |pattern| + |second|.
  DCHECK_EQ(value, std::string(*first_content) + std::string(pattern) +
                       std::string(*second));
  return true;
}

// Handles compound such as "本を読む"(one segment)
// we want to rewrite using it as if it was "<本|を><読む>"
// so that we can use collocation data like "厚い本"
void ResolveCompoundSegment(const absl::string_view top_value,
                            const absl::string_view value,
                            const SegmentLookupType type,
                            std::vector<std::string>* output) {
  // see "http://ja.wikipedia.org/wiki/助詞"
  // "の" is excluded because it is not good for collocation.
  static constexpr std::array<absl::string_view, 8> kParticles = {
      "が", "を", "に", "へ", "と", "から", "より", "で"};

  for (absl::string_view particle : kParticles) {
    absl::string_view first_content, second;
    if (!ParseCompound(top_value, particle, &first_content, &second)) {
      continue;
    }
    if (ParseCompound(value, particle, &first_content, &second)) {
      if (type == LEFT) {
        output->emplace_back(second.data(), second.size());
        output->emplace_back(absl::StrCat(first_content, particle));
      } else {
        output->emplace_back(first_content.data(), first_content.size());
      }
      return;
    }
  }
}

// Generates strings for looking up collocation target for |cand|.
// Returns true if |cand| is valid for collocation look up.
// strings in |output| will be normalized for look up method.
bool GenerateLookupTokens(const converter::Candidate& cand,
                          const converter::Candidate& top_cand,
                          SegmentLookupType type,
                          std::vector<std::string>* output) {
  absl::string_view content = cand.content_value;
  absl::string_view value = cand.value;
  absl::string_view top_content = top_cand.content_value;
  absl::string_view top_value = top_cand.value;

  const size_t top_content_len = Util::CharsLen(top_content);
  const size_t content_len = Util::CharsLen(content);
  const bool should_remove_number = (type == LEFT);

  auto push_back_normalized_string = [&](absl::string_view str) {
    output->resize(output->size() + 1);
    CollocationUtil::GetNormalizedScript(str, should_remove_number,
                                         &output->back());
  };

  if (type == RIGHT && value != top_value && top_content_len >= 2 &&
      content_len == 1) {
    return false;
  }

  if (type == LEFT) {
    push_back_normalized_string(value);
  } else {
    output->push_back(std::string(content));
    // "舞って" workaround
    // V+"て" is often treated as one compound.
    static constexpr absl::string_view pattern = "て";
    if (content.starts_with(pattern)) {
      push_back_normalized_string(
          Util::Utf8SubString(content, 0, content_len - 1));
    }
  }

  // we don't rewrite NUMBER to others and vice versa
  if (ContainsNumber(value) != ContainsNumber(top_value)) {
    return false;
  }

  const absl::string_view top_aux_value =
      Util::Utf8SubString(top_value, top_content_len, std::string::npos);
  const size_t top_aux_value_len = Util::CharsLen(top_aux_value);
  const Util::ScriptType top_value_script_type = Util::GetScriptType(top_value);

  // we don't rewrite KATAKANA segment
  // for example, we don't rewrite "コーヒー飲みます" to "珈琲飲みます"
  if (type == LEFT && top_aux_value_len == 0 && top_value != value &&
      top_value_script_type == Util::KATAKANA) {
    return false;
  }

  // special cases
  if (top_content_len == 1) {
    const char32_t codepoint = Util::Utf8ToCodepoint(top_content);
    switch (codepoint) {
      case 0x304a:  // "お"
      case 0x5fa1:  // "御"
      case 0x3054:  // "ご"
        return true;
      default:
        break;
    }
  }

  const absl::string_view aux_value =
      Util::Utf8SubString(value, content_len, std::string::npos);

  {
    // Remove number in normalization for the left segment.
    std::string aux_normalized, top_aux_normalized;
    CollocationUtil::GetNormalizedScript(aux_value, should_remove_number,
                                         &aux_normalized);
    CollocationUtil::GetNormalizedScript(top_aux_value, should_remove_number,
                                         &top_aux_normalized);
    if (!aux_normalized.empty() &&
        !Util::IsScriptType(aux_normalized, Util::HIRAGANA)) {
      if (type == RIGHT) {
        return false;
      }
      if (aux_normalized != top_aux_normalized) {
        return false;
      }
    }
  }

  ResolveCompoundSegment(top_value, value, type, output);

  const size_t aux_value_len = Util::CharsLen(aux_value);
  const size_t value_len = Util::CharsLen(value);

  // "<XXいる|>" can be rewrote to "<YY|いる>" and vice versa
  {
    static constexpr absl::string_view kSuffix = "いる";
    if (top_aux_value_len == 0 && aux_value_len == 2 &&
        top_value.ends_with(kSuffix) && aux_value.ends_with(kSuffix)) {
      if (type == RIGHT) {
        // "YYいる" in addition to "YY"
        push_back_normalized_string(value);
      }
      return true;
    }
    if (aux_value_len == 0 && top_aux_value_len == 2 &&
        value.ends_with(kSuffix) && top_aux_value.ends_with(kSuffix)) {
      if (type == RIGHT) {
        // "YY" in addition to "YYいる"
        push_back_normalized_string(
            Util::Utf8SubString(value, 0, value_len - 2));
      }
      return true;
    }
  }

  // "<XXせる|>" can be rewrote to "<YY|せる>" and vice versa
  {
    static constexpr absl::string_view kSuffix = "せる";
    if (top_aux_value_len == 0 && aux_value_len == 2 &&
        top_value.ends_with(kSuffix) && aux_value.ends_with(kSuffix)) {
      if (type == RIGHT) {
        // "YYせる" in addition to "YY"
        push_back_normalized_string(value);
      }
      return true;
    }
    if (aux_value_len == 0 && top_aux_value_len == 2 &&
        value.ends_with(kSuffix) && top_aux_value.ends_with(kSuffix)) {
      if (type == RIGHT) {
        // "YY" in addition to "YYせる"
        push_back_normalized_string(
            Util::Utf8SubString(value, 0, value_len - 2));
      }
      return true;
    }
  }

  const Util::ScriptType content_script_type = Util::GetScriptType(content);

  // Keep the original content token and also look up the kanji noun
  // when both readings attach the same form of する. Preserve the
  // existing <XXし|た> rule and the separate <XXする> -> XXす lookup.
  for (const absl::string_view ending : {"し", "する"}) {
    if (!content.ends_with(ending) || !top_content.ends_with(ending) ||
        aux_value != top_aux_value)
      continue;
    const bool past = ending == "し" && aux_value == "た";
    const auto stem = content.substr(0, content.size() - ending.size());
    const auto top_stem =
        top_content.substr(0, top_content.size() - ending.size());
    if (type == RIGHT && !stem.empty() &&
        Util::IsScriptType(stem, Util::KANJI) &&
        (past ||
         (aux_value.empty() && cand.content_key == top_cand.content_key &&
          cand.content_key.ends_with(ending) && !top_stem.empty() &&
          Util::IsScriptType(top_stem, Util::KANJI)))) {
      push_back_normalized_string(stem);
    }
    if (past) return true;
    break;
  }

  // "<XX|する>" can be rewrote using "<XXす|る>" and "<XX|する>"
  // in "<XX|する>", XX must be single script type
  {
    static constexpr absl::string_view kSuffix = "する";
    if (aux_value_len == 2 && aux_value.ends_with(kSuffix)) {
      if (content_script_type != Util::KATAKANA &&
          content_script_type != Util::HIRAGANA &&
          content_script_type != Util::KANJI &&
          content_script_type != Util::ALPHABET) {
        return false;
      }
      if (type == RIGHT) {
        // "YYす" in addition to "YY"
        push_back_normalized_string(
            Util::Utf8SubString(value, 0, value_len - 1));
      }
      return true;
    }
  }

  // "<XXる>" can be rewrote using "<XX|る>"
  // "まとめる", "衰える"
  {
    static constexpr absl::string_view kSuffix = "る";
    if (aux_value_len == 0 && value.ends_with(kSuffix)) {
      if (type == RIGHT) {
        // "YY" in addition to "YYる"
        push_back_normalized_string(
            Util::Utf8SubString(value, 0, value_len - 1));
      }
      return true;
    }
  }

  // "<XXす>" can be rewrote using "XXする"
  {
    static constexpr absl::string_view kSuffix = "す";
    if (value.ends_with(kSuffix) &&
        Util::IsScriptType(Util::Utf8SubString(value, 0, value_len - 1),
                           Util::KANJI)) {
      if (type == RIGHT) {
        static constexpr absl::string_view kRu = "る";
        // "YYする" in addition to "YY"
        push_back_normalized_string(absl::StrCat(value, kRu));
      }
      return true;
    }
  }

  const int aux_len = value_len - content_len;
  const int top_aux_len = Util::CharsLen(top_value) - top_content_len;
  if (aux_len != top_aux_len) {
    return false;
  }

  const Util::ScriptType top_content_script_type =
      Util::GetScriptType(top_content);

  // we don't rewrite HIRAGANA to KATAKANA
  if (top_content_script_type == Util::HIRAGANA &&
      content_script_type == Util::KATAKANA) {
    return false;
  }

  // we don't rewrite second KATAKANA
  // for example, we don't rewrite "このコーヒー" to "この珈琲"
  if (type == RIGHT && top_content_script_type == Util::KATAKANA &&
      value != top_value) {
    return false;
  }

  if (top_content_len == 1 && top_content_script_type == Util::HIRAGANA) {
    return false;
  }

  // suppress "<身|ています>" etc.
  if (top_content_len == 1 && content_len == 1 && top_aux_value_len >= 2 &&
      aux_value_len >= 2 && top_content_script_type == Util::KANJI &&
      content_script_type == Util::KANJI && top_content != content) {
    return false;
  }

  return true;
}

// Just a wrapper of IsNaturalContent for debug.
bool VerifyNaturalContent(const converter::Candidate& cand,
                          const converter::Candidate& top_cand,
                          SegmentLookupType type) {
  std::vector<std::string> nexts;
  return GenerateLookupTokens(cand, top_cand, RIGHT, &nexts);
}

inline bool IsKeyUnknown(const Segment& seg) {
  return Util::IsScriptType(seg.key(), Util::UNKNOWN_SCRIPT);
}

// A user word may occupy just part of a compound, with no attribute
// on the whole candidate. Never displace it or promote it by association.
bool CanChangeRank(const Segment& segment, const converter::Candidate& row) {
  using converter::Attribute;
  constexpr uint32_t excluded =
      Attribute::USER_DICTIONARY | Attribute::USER_SEGMENT_HISTORY_REWRITER |
      Attribute::USER_HISTORY_PREDICTION | Attribute::RERANKED |
      Attribute::NO_MODIFICATION | Attribute::COMMAND_CANDIDATE |
      Attribute::SPELLING_CORRECTION | Attribute::TYPING_CORRECTION |
      Attribute::TYPING_COMPLETION | Attribute::PARTIALLY_KEY_CONSUMED;
  return segment.segment_type() == Segment::FREE && row.key == segment.key() &&
         !row.value.empty() && row.effective_converted_segment_count() == 1 &&
         row.user_dictionary_spans.empty() && !(row.attributes & excluded) &&
         !(row.ranking_constraints & converter::RankingConstraint::NO_TOP);
}

// The middle spelling is ambiguous without both neighboring words.
using WordList = absl::Span<const absl::string_view>;
struct ThreeSegmentRule {
  absl::string_view reading;
  WordList alternatives;
  absl::string_view preferred;
  WordList left;
  WordList right;
};

constexpr absl::string_view kPeople[] = {"男性",     "女性", "会社員", "公務員",
                                         "自営業者", "医師", "教員"};
constexpr absl::string_view kHomeFeatures[] = {
    "玄関", "ドア", "扉",   "窓",   "屋根", "庭",   "敷地", "門",
    "塀",   "居間", "寝室", "台所", "車庫", "物置", "倉庫", "土蔵"};
constexpr absl::string_view kForms[] = {"型の", "形の"};
constexpr ThreeSegmentRule kThreeSegmentRules[] = {
    {"かたの", kForms, "方の", kPeople, kHomeFeatures},
};

absl::string_view SupportedByNeighbors(const std::array<Segment*, 3>& parts) {
  const auto contains = [](WordList words, absl::string_view value) {
    return std::find(words.begin(), words.end(), value) != words.end();
  };
  const auto& middle = parts[1]->candidate(0);
  absl::string_view choice;
  for (const auto& rule : kThreeSegmentRules) {
    if (middle.key != rule.reading ||
        !contains(rule.alternatives, middle.value))
      continue;
    // The left segment may include a preceding genitive particle.
    absl::string_view left = parts[0]->candidate(0).value;
    if (left.starts_with("の")) left.remove_prefix(sizeof("の") - 1);
    const auto& right = parts[2]->candidate(0);
    if (!contains(rule.left, left) ||
        !right.value.starts_with(right.content_value) ||
        !contains(rule.right, right.content_value))
      continue;
    if (!choice.empty() && choice != rule.preferred) return {};
    choice = rule.preferred;
  }
  return choice;
}

}  // namespace

bool CollocationRewriter::RewriteCollocation(Segments* segments) const {
  // Return false if at least one segment is fixed or at least one segment
  // contains no candidates.
  for (const Segment& seg : segments->conversion_segments()) {
    if (seg.segment_type() == Segment::FIXED_VALUE ||
        seg.candidates_size() == 0) {
      return false;
    }
  }

  std::vector<bool> segs_changed(segments->segments_size(), false);
  bool changed = false;

  for (size_t i = segments->history_segments_size();
       i < segments->segments_size(); ++i) {
    bool rewrote_next = false;

    if (IsKeyUnknown(segments->segment(i))) {
      continue;
    }

    if (i + 1 < segments->segments_size()) {
      Segment* left = segments->mutable_segment(i);
      Segment* right = segments->mutable_segment(i + 1);
      const auto* before_left = &left->candidate(0);
      const auto* before_right = &right->candidate(0);
      if (RewriteUsingNextSegment(right, left)) {
        // move_candidate reorders candidate pointers, preserving identity.
        auto* a = left->mutable_candidate(0);
        auto* b = right->mutable_candidate(0);
        if (a != before_left || b != before_right) {
          const size_t id = converter::Candidate::CollocationId(*a, *b);
          if (a != before_left) a->collocation_id = id;
          if (b != before_right) b->collocation_id = id;
        }
        changed = true;
        rewrote_next = true;
        segs_changed[i] = true;
        segs_changed[i + 1] = true;
      }
    }

    if (!segs_changed[i] && !rewrote_next && i > 0 &&
        RewriteFromPrevSegment(segments->segment(i - 1).candidate(0),
                               segments->mutable_segment(i))) {
      changed = true;
      segs_changed[i - 1] = true;
      segs_changed[i] = true;
    }

    const converter::Candidate& cand = segments->segment(i).candidate(0);
    if (i >= 2 &&
        // Cross over only adverbs
        // Segment is adverb if;
        //  1) lid and rid is adverb.
        //  2) or rid is adverb suffix.
        ((pos_matcher_.IsAdverb(segments->segment(i - 1).candidate(0).lid) &&
          pos_matcher_.IsAdverb(segments->segment(i - 1).candidate(0).rid)) ||
         pos_matcher_.IsAdverbSegmentSuffix(
             segments->segment(i - 1).candidate(0).rid)) &&
        (cand.content_value != cand.value ||
         cand.value != "・")) {  // "・" workaround
      if (!segs_changed[i - 2] && !segs_changed[i] &&
          RewriteUsingNextSegment(segments->mutable_segment(i),
                                  segments->mutable_segment(i - 2))) {
        changed = true;
        segs_changed[i] = true;
        segs_changed[i - 2] = true;
      } else if (!segs_changed[i] &&
                 RewriteFromPrevSegment(segments->segment(i - 2).candidate(0),
                                        segments->mutable_segment(i))) {
        changed = true;
        segs_changed[i] = true;
        segs_changed[i - 2] = true;
      }
    }
  }

  return changed;
}

bool PostHistoryCollocationRewriter::RewriteAfterText(
    const ConversionRequest& request, Segment* segment) const {
  using converter::Attribute;
  const auto& context = request.context();
  const auto& config = request.config();
  const absl::string_view left = context.preceding_text();
  // Use only the generic field. An explicitly empty or different extended
  // answer can signal a boundary. Never retrieve history to fill a gap.
  if (left.empty() || left.size() > 32 || request.incognito_mode() ||
      context.is_private_input() ||
      context.input_field_type() != commands::Context::NORMAL ||
      request.composer().GetInputFieldType() != commands::Context::NORMAL ||
      !request.composer().source_text().empty() ||
      !request.composer().GetHandwritingCompositions().empty() ||
      !config.use_zenz_live_correction() || config.presentation_mode() ||
      (context.has_zenz_preceding_text() &&
       context.zenz_preceding_text() != left) ||
      segment->candidates_size() < 2 || segment->key() != request.key() ||
      !Util::IsScriptType(segment->key(), Util::HIRAGANA))
    return false;
  const size_t key_length = Util::CharsLen(segment->key());
  if (key_length > 8 ||
      key_length <
          std::max<uint32_t>(2, config.zenz_live_correction_min_key_length()))
    return false;
  const size_t length = Util::CharsLen(left);
  if (length < 2 || length > 8 ||
      length > config.zenz_live_correction_left_context_length())
    return false;
  for (ConstChar32Iterator it(left); !it.Done(); it.Next()) {
    const auto script = Util::GetScriptType(it.Get());
    if (script != Util::KANJI && script != Util::HIRAGANA &&
        script != Util::KATAKANA)
      return false;
  }
  const auto eligible = [&](const converter::Candidate& row) {
    return CanChangeRank(*segment, row) && !row.collocation_id &&
           !(row.attributes &
             (Attribute::CONTEXT_SENSITIVE | Attribute::POST_CORRECTION)) &&
           row.reading_correction ==
               converter::Candidate::ReadingCorrection::kNone &&
           row.corrected_reading.empty() && !row.typing_correction_origin &&
           !row.typing_correction_scope && row.proper_noun_spans.empty() &&
           !pos_matcher_.IsUniqueNoun(row.lid) &&
           !pos_matcher_.IsUniqueNoun(row.rid) && row.lid != first_name_id_ &&
           row.lid != last_name_id_ && row.content_value == row.value &&
           row.content_key == row.key && Util::CharsLen(row.value) == 2 &&
           Util::IsScriptType(row.value, Util::KANJI) &&
           !suppression_filter_.Exists(row);
  };
  const auto& top = segment->candidate(0);
  if (!eligible(top)) return false;
  const size_t limit = std::min(segment->candidates_size(), kCandidateSize);
  size_t winner = limit;
  for (size_t j = 0; j < limit; ++j) {
    const auto& row = segment->candidate(j);
    if (row.segment_history_match) return false;
    if (static_cast<int64_t>(row.cost) - top.cost > kMaxCostDiff ||
        !eligible(row))
      continue;
    size_t first = 0;
    while (segment->candidate(first).value != row.value) ++first;
    if (first != j || !dictionary_.HasValue(absl::StrCat(left, row.value)))
      continue;
    if (winner != limit) return false;
    winner = j;
  }
  if (winner == limit || winner == 0) return false;
  // This is only a suggestion. The original head must remain available
  // for user rejection, undo, and failure of the model check.
  auto* selected = segment->mutable_candidate(winner);
  selected->preceding_compound_id = converter::Candidate::PrecedingCompoundId(
      left, selected->key, top.value, selected->value);
  return true;
}

std::unique_ptr<PostHistoryCollocationRewriter>
PostHistoryCollocationRewriter::Create(
    const dictionary::DictionaryInterface& dictionary,
    const dictionary::PosMatcher& pos_matcher, absl::string_view data) {
  auto filter = SuppressionFilter::Create(data);
  if (!filter.ok()) {
    LOG(ERROR) << filter.status();
    return nullptr;
  }
  return std::make_unique<PostHistoryCollocationRewriter>(
      dictionary, pos_matcher, std::move(*filter));
}

bool PostHistoryCollocationRewriter::Rewrite(const ConversionRequest& request,
                                             Segments* segments) const {
  using converter::Attribute;
  if (segments->resized() ||
      request.request_type() != ConversionRequest::CONVERSION ||
      request.options().used_in_predictor_realtime_conversion ||
      DisableLaegacyRewriterInMixedConversion(request, kDisableCollocation) ||
      DisableLegacyRewriter(request, kDisableCollocation))
    return false;
  if (segments->conversion_segments_size() == 1)
    return RewriteAfterText(request, segments->mutable_conversion_segment(0));
  if (segments->conversion_segments_size() < 3) return false;
  for (const Segment& seg : segments->conversion_segments()) {
    if (seg.segment_type() == Segment::FIXED_VALUE || !seg.candidates_size())
      return false;
  }
  bool changed = false;
  const auto eligible = [&](const Segment& segment,
                            const converter::Candidate& row) {
    return CanChangeRank(segment, row) && !row.ReadsAsAnother() &&
           !row.segment_history_match && row.proper_noun_spans.empty() &&
           !(row.attributes & Attribute::CONTEXT_SENSITIVE) &&
           !row.collocation_id && row.lid != first_name_id_ &&
           row.lid != last_name_id_ && !suppression_filter_.Exists(row);
  };
  for (size_t i = segments->history_segments_size();
       i + 2 < segments->segments_size(); ++i) {
    const std::array<Segment*, 3> parts = {segments->mutable_segment(i),
                                           segments->mutable_segment(i + 1),
                                           segments->mutable_segment(i + 2)};
    const auto choice = SupportedByNeighbors(parts);
    if (choice.empty() ||
        !std::all_of(parts.begin(), parts.end(), [&](const Segment* part) {
          return eligible(*part, part->candidate(0));
        }))
      continue;
    Segment* target = parts[1];
    const auto& top = target->candidate(0);
    const size_t limit = std::min(kCandidateSize, target->candidates_size());
    for (size_t j = 1; j < limit; ++j) {
      const auto& row = target->candidate(j);
      // A scored preference can remain below the head after history sorting.
      if (row.segment_history_match) break;
      if (row.value != choice) continue;
      // Do not bypass a protected first occurrence of the same spelling.
      // Both neighbors support this reading. Allow for both transitions,
      // while keeping the ordinary bound on the context-free word cost.
      if (static_cast<int64_t>(row.cost) - top.cost > 2 * kMaxCostDiff ||
          static_cast<int64_t>(row.wcost) - top.wcost > kMaxCostDiff ||
          !eligible(*target, row))
        break;
      // History marked the old default. Keep the display and commit paths
      // in sync with the new head, without marking it as learned.
      for (auto* candidate : target->candidates()) {
        candidate->attributes &= ~Attribute::BEST_CANDIDATE;
      }
      target->move_candidate(j, 0);
      auto* winner = target->mutable_candidate(0);
      winner->attributes |=
          Attribute::CONTEXT_SENSITIVE | Attribute::BEST_CANDIDATE;
      winner->collocation_id = converter::Candidate::CollocationId(
          parts[0]->candidate(0), parts[1]->candidate(0),
          parts[2]->candidate(0));
      i += 2;  // Keep matching windows disjoint.
      changed = true;
      break;
    }
  }
  return changed;
}

std::unique_ptr<CollocationRewriter> CollocationRewriter::Create(
    const dictionary::DictionaryInterface& dictionary,
    dictionary::PosMatcher pos_matcher, absl::string_view collocation_data,
    absl::string_view collocation_suppression_data) {
  absl::StatusOr<CollocationFilter> collocation_filter =
      CollocationFilter::Create(collocation_data);
  if (!collocation_filter.ok()) {
    LOG(ERROR) << collocation_filter.status();
    return nullptr;
  }

  absl::StatusOr<SuppressionFilter> suppression_filter =
      SuppressionFilter::Create(collocation_suppression_data);
  if (!suppression_filter.ok()) {
    LOG(ERROR) << suppression_filter.status();
    return nullptr;
  }

  return std::make_unique<CollocationRewriter>(
      dictionary, std::move(pos_matcher), *std::move(collocation_filter),
      *std::move(suppression_filter));
}

bool CollocationRewriter::Rewrite(const ConversionRequest& request,
                                  Segments* segments) const {
  for (Segment& segment : segments->conversion_segments()) {
    for (auto* row : segment.candidates()) {
      row->collocation_id = 0;
      row->preceding_compound_id = 0;
    }
  }
  if (DisableLaegacyRewriterInMixedConversion(request, kDisableCollocation) ||
      DisableLegacyRewriter(request, kDisableCollocation)) {
    return false;
  }

  const bool automatic =
      request.request_type() == ConversionRequest::CONVERSION &&
      !request.options().used_in_predictor_realtime_conversion;
  if (RewriteCollocation(segments)) return true;
  return automatic && RewriteWholePhrase(request, segments);
}

// A single dictionary entry can corroborate the spelling of two adjacent
// segments without merging them. Abstain if another spelling competes.
std::string CollocationRewriter::FindCompound(const ConversionRequest& request,
                                              const Segments& segments) const {
  if (segments.conversion_segments_size() != 2) return {};
  const auto& left = segments.conversion_segment(0).candidate(0);
  const auto& right = segments.conversion_segment(1).candidate(0);
  if (left.key != left.content_key || right.key != right.content_key ||
      !pos_matcher_.IsWeakCompoundNounSuffix(left.lid) ||
      pos_matcher_.IsUniqueNoun(right.lid) ||
      !(pos_matcher_.IsGeneralNoun(left.lid) ||
        pos_matcher_.IsGeneralNoun(right.lid))) {
    return {};
  }
  const std::string key = absl::StrCat(left.key, right.key);
  if (!Util::IsScriptType(key, Util::HIRAGANA)) return {};
  std::string value;
  bool ambiguous = false;
  dictionary::InlineCallback cb;
  cb.OnToken([&](absl::string_view, absl::string_view,
                 const dictionary::Token& token) {
    using enum dictionary::DictionaryInterface::Callback::ResultType;
    if (token.key != key) return TRAVERSE_CONTINUE;
    if (token.attributes != dictionary::Token::NONE || token.lid != token.rid ||
        pos_matcher_.IsUniqueNoun(token.lid) ||
        pos_matcher_.IsFunctional(token.lid) ||
        !Util::IsScriptType(token.value, Util::KANJI) ||
        ContainsNumber(token.value) ||
        (!value.empty() && value != token.value)) {
      ambiguous = true;
      return TRAVERSE_DONE;
    }
    value = token.value;
    return TRAVERSE_CONTINUE;
  });
  dictionary_.LookupExact(key, request.options(), &cb);
  return ambiguous ? std::string() : value;
}

// A collocation can be decoded as one segment, or the particle can be
// included in the content of one candidate but not another. In those cases
// compare the entire surface without recombining lower-ranked candidates.
bool CollocationRewriter::RewriteWholePhrase(const ConversionRequest& request,
                                             Segments* segments) const {
  const size_t count = segments->conversion_segments_size();
  if (count == 0 || count > 2 || segments->resized()) return false;

  const auto eligible = [&](const Segment& segment,
                            const converter::Candidate& row) {
    return CanChangeRank(segment, row) && !IsName(row) &&
           !suppression_filter_.Exists(row);
  };
  for (const Segment& segment : segments->conversion_segments()) {
    if (segment.candidates_size() == 0 || IsKeyUnknown(segment) ||
        !eligible(segment, segment.candidate(0))) {
      return false;
    }
  }

  const std::string compound = FindCompound(request, *segments);
  const auto matches = [&](size_t changed, const converter::Candidate& row) {
    const absl::string_view value = row.value;
    if (count == 1) return collocation_filter_.Exists(value);
    const auto& top = segments->conversion_segment(changed).candidate(0);
    const absl::string_view left =
        changed == 0 ? value
                     : segments->conversion_segment(0).candidate(0).value;
    const absl::string_view right =
        changed == 1 ? value
                     : segments->conversion_segment(1).candidate(0).value;
    return collocation_filter_.Exists(left, right) ||
           (!compound.empty() &&
            (value == top.value ||
             (pos_matcher_.IsGeneralNoun(row.lid) && row.lid == top.lid &&
              row.rid == top.rid && row.content_key == row.key)) &&
            compound == absl::StrCat(left, right));
  };
  if (matches(0, segments->conversion_segment(0).candidate(0))) {
    return false;
  }

  Segment* target = nullptr;
  size_t winner = 0;
  for (size_t i = 0; i < count; ++i) {
    Segment* segment = segments->mutable_conversion_segment(i);
    const auto& top = segment->candidate(0);
    if (Util::GetScriptType(top.value) == Util::KATAKANA) continue;
    const size_t limit = std::min(segment->candidates_size(), kCandidateSize);
    for (size_t j = 1; j < limit; ++j) {
      const auto& row = segment->candidate(j);
      if (row.cost > top.cost + kMaxCostDiff || row.value == top.value ||
          !eligible(*segment, row) ||
          ContainsNumber(top.value) != ContainsNumber(row.value) ||
          !matches(i, row)) {
        continue;
      }
      // A phrase written entirely in hiragana also matches the raw reading.
      // It is insufficient evidence to displace e.g. 霧がない in weather prose.
      if (Util::IsScriptType(row.value, Util::HIRAGANA) &&
          (count == 1 ||
           Util::IsScriptType(
               segments->conversion_segment(1 - i).candidate(0).value,
               Util::HIRAGANA))) {
        continue;
      }
      // Do not arbitrate between different matching expressions.
      if (target != nullptr) {
        if (target != segment || target->candidate(winner).value != row.value) {
          return false;
        }
        continue;
      }
      target = segment;
      winner = j;
    }
  }
  if (!target) return false;
  target->move_candidate(winner, 0);
  target->mutable_candidate(0)->attributes |=
      converter::Attribute::CONTEXT_SENSITIVE;
  return true;
}

bool CollocationRewriter::IsName(const converter::Candidate& cand) const {
  const bool ret = (cand.lid == last_name_id_ || cand.lid == first_name_id_);
  if (ret) {
    MOZC_VLOG(3) << cand.value << " is name sagment";
  }
  return ret;
}

bool CollocationRewriter::RewriteFromPrevSegment(
    const converter::Candidate& prev_cand, Segment* seg) const {
  if (!CanChangeRank(*seg, seg->candidate(0))) return false;
  std::string prev;
  CollocationUtil::GetNormalizedScript(prev_cand.value, true, &prev);

  const size_t i_max = std::min(seg->candidates_size(), kCandidateSize);

  // Reuse |curs| in the loop as this method is performance critical.
  std::vector<std::string> curs;
  for (size_t i = 0; i < i_max; ++i) {
    if (seg->candidate(i).cost > seg->candidate(0).cost + kMaxCostDiff) {
      continue;
    }
    if ((i != 0 && !CanChangeRank(*seg, seg->candidate(i))) ||
        IsName(seg->candidate(i))) {
      continue;
    }
    if (suppression_filter_.Exists(seg->candidate(i))) {
      continue;
    }
    curs.clear();
    if (!GenerateLookupTokens(seg->candidate(i), seg->candidate(0), RIGHT,
                              &curs)) {
      continue;
    }

    for (absl::string_view cur : curs) {
      if (collocation_filter_.Exists(prev, cur)) {
        if (i != 0) {
          MOZC_VLOG(3) << prev << cur << " " << seg->candidate(0).value << "->"
                       << seg->candidate(i).value;
        }
        seg->move_candidate(i, 0);
        seg->mutable_candidate(0)->attributes |=
            converter::Attribute::CONTEXT_SENSITIVE;
        return true;
      }
    }
  }
  return false;
}

bool CollocationRewriter::RewriteUsingNextSegment(Segment* next_seg,
                                                  Segment* seg) const {
  // A protected winner may still supply context for the other side.
  // Do not move it or mark it as a new context-sensitive selection.
  const bool left = CanChangeRank(*seg, seg->candidate(0));
  const bool right = CanChangeRank(*next_seg, next_seg->candidate(0));
  if (!left && !right) return false;
  const size_t i_max =
      left ? std::min(seg->candidates_size(), kCandidateSize) : 1;
  const size_t j_max =
      right ? std::min(next_seg->candidates_size(), kCandidateSize) : 1;

  // Cache the results for the next segment
  std::vector<int> next_seg_ok(j_max);  // Avoiding std::vector<bool>
  std::vector<std::vector<std::string>> nexts(j_max);
  for (size_t j = 0; j < j_max; ++j) {
    next_seg_ok[j] = 0;

    if ((j != 0 && !CanChangeRank(*next_seg, next_seg->candidate(j))) ||
        IsName(next_seg->candidate(j))) {
      continue;
    }
    if (suppression_filter_.Exists(next_seg->candidate(j))) {
      continue;
    }
    if (!GenerateLookupTokens(next_seg->candidate(j), next_seg->candidate(0),
                              RIGHT, &nexts[j])) {
      continue;
    }

    next_seg_ok[j] = 1;
  }

  // Reuse |curs| in the loop as this method is performance critical.
  std::vector<std::string> curs;
  for (size_t i = 0; i < i_max; ++i) {
    if (seg->candidate(i).cost > seg->candidate(0).cost + kMaxCostDiff) {
      continue;
    }
    if ((i != 0 && !CanChangeRank(*seg, seg->candidate(i))) ||
        IsName(seg->candidate(i))) {
      continue;
    }
    if (suppression_filter_.Exists(seg->candidate(i))) {
      continue;
    }
    curs.clear();
    if (!GenerateLookupTokens(seg->candidate(i), seg->candidate(0), LEFT,
                              &curs)) {
      continue;
    }

    for (absl::string_view cur : curs) {
      for (size_t j = 0; j < j_max; ++j) {
        if (next_seg->candidate(j).cost >
            next_seg->candidate(0).cost + kMaxCostDiff) {
          continue;
        }
        if (!next_seg_ok[j]) {
          continue;
        }

        for (absl::string_view next : nexts[j]) {
          if (collocation_filter_.Exists(cur, next)) {
            DCHECK(VerifyNaturalContent(next_seg->candidate(j),
                                        next_seg->candidate(0), RIGHT))
                << "IsNaturalContent() should not fail here.";
            if (left) {
              seg->move_candidate(i, 0);
              seg->mutable_candidate(0)->attributes |=
                  converter::Attribute::CONTEXT_SENSITIVE;
            }
            if (right) {
              next_seg->move_candidate(j, 0);
              next_seg->mutable_candidate(0)->attributes |=
                  converter::Attribute::CONTEXT_SENSITIVE;
            }
            return true;
          }
        }
      }
    }
  }
  return false;
}

}  // namespace mozc
