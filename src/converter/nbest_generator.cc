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

#include "converter/nbest_generator.h"

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <iterator>
#include <string>
#include <utility>
#include <vector>

#include "absl/base/nullability.h"
#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/strings/ascii.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "base/vlog.h"
#include "converter/attribute.h"
#include "converter/caching_connector.h"
#include "converter/candidate.h"
#include "converter/candidate_filter.h"
#include "converter/connector.h"
#include "converter/inner_segment.h"
#include "converter/lattice.h"
#include "converter/node.h"
#include "converter/segmenter.h"
#include "converter/segments.h"
#include "dictionary/dictionary_interface.h"
#include "dictionary/pos_matcher.h"
#include "prediction/suggestion_filter.h"
#include "request/options.h"


namespace mozc {
namespace {

using ::mozc::converter::Attribute;
using ::mozc::converter::Candidate;
using ::mozc::converter::CandidateFilter;
using ::mozc::converter::RankingConstraint;
using ::mozc::dictionary::PosMatcher;
using ::mozc::dictionary::UserDictionaryInterface;

constexpr int kArenaChunkSize = 512;
constexpr int kWeakConnectedPenalty = 3453;  // log prob of 1/1000
constexpr int kCostDiff = 3453;  // log prob of 1/1000

bool StartsWithAlphabetKey(const Node& node) {
  return !node.key.empty() && absl::ascii_isalpha(node.key.front());
}

bool EndsWithAlphabetKey(const Node& node) {
  return !node.key.empty() && absl::ascii_isalpha(node.key.back());
}

bool IsBetweenAlphabetKeys(const Node& left, const Node& right) {
  return EndsWithAlphabetKey(left) && StartsWithAlphabetKey(right);
}

}  // namespace

template <typename TConnector>
const typename NBestGenerator<TConnector>::QueueElement* absl_nonnull
NBestGenerator<TConnector>::CreateNewElement(
    const Node* absl_nonnull node, const QueueElement* absl_nullable next,
    int32_t fx, int32_t gx, int32_t structure_gx, int32_t w_gx) {
  QueueElement* absl_nonnull elm = arena_.Alloc();
  elm->node = node;
  elm->next = next;
  elm->fx = fx;
  elm->gx = gx;
  elm->structure_gx = structure_gx;
  elm->w_gx = w_gx;
  return elm;
}

template <typename TConnector>
void NBestGenerator<TConnector>::Agenda::Push(
    const typename NBestGenerator<TConnector>::QueueElement* absl_nonnull
        element) {
  priority_queue_.push_back(element);
  std::push_heap(priority_queue_.begin(), priority_queue_.end(),
                 QueueElement::Comparator);
}

template <typename TConnector>
void NBestGenerator<TConnector>::Agenda::Pop() {
  DCHECK(!priority_queue_.empty());
  std::pop_heap(priority_queue_.begin(), priority_queue_.end(),
                QueueElement::Comparator);
  priority_queue_.pop_back();
}

template <typename TConnector>
NBestGenerator<TConnector>::NBestGenerator(
    const UserDictionaryInterface& user_dictionary, const Segmenter& segmenter,
    TConnector& connector, const PosMatcher& pos_matcher,
    const Lattice& lattice, const SuggestionFilter& suggestion_filter)
    : user_dictionary_(user_dictionary),
      segmenter_(segmenter),
      connector_(connector),
      pos_matcher_(pos_matcher),
      lattice_(lattice),
      arena_(kArenaChunkSize),
      filter_(user_dictionary_, pos_matcher, suggestion_filter) {
  if (!lattice_.has_lattice()) {
    LOG(ERROR) << "lattice is not available";
    return;
  }
  agenda_.Reserve(kArenaChunkSize);
}

template <typename TConnector>
void NBestGenerator<TConnector>::Reset(const Node& begin_node,
                                       const Node& end_node,
                                       const Options options) {
  agenda_.Clear();
  for (auto& entry : connections_) entry.right = nullptr;
  arena_.Clear();
  top_nodes_.clear();
  path_nodes_.clear();
  surname_position_.reset();
  surnames_.clear();
  filter_.Reset();
  viterbi_result_checked_ = false;
  options_ = options;

  begin_node_ = &begin_node;
  end_node_ = &end_node;

  for (const Node* node : lattice_.begin_nodes(end_node_->begin_pos)) {
    if (node == end_node_ ||
        (node->lid != end_node_->lid &&
         // node->cost can be smaller than end_node_->cost
         std::abs(node->cost - end_node_->cost) <= kCostDiff &&
         node->prev != end_node_->prev)) {
      // Push "EOS" nodes.
      // Note:
      // node->cost contains nodes' word cost.
      // The word cost part will be adjusted as marginalized cost in Next().
      agenda_.Push(CreateNewElement(node, nullptr, node->cost, 0, 0, 0));
    }
  }
}

template <typename TConnector>
void NBestGenerator<TConnector>::MakeCandidate(
    Candidate& candidate, int32_t cost, int32_t structure_cost, int32_t wcost,
    absl::Span<const Node* const absl_nonnull> nodes) {
  BuildCandidateFields(candidate, cost, structure_cost, wcost, nodes);
  FillProperNounSpans(candidate, nodes);
}

template <typename TConnector>
void NBestGenerator<TConnector>::BuildCandidateFields(
    Candidate& candidate, int32_t cost, int32_t structure_cost, int32_t wcost,
    absl::Span<const Node* const absl_nonnull> nodes) const {
  DCHECK(!nodes.empty());

  candidate.Clear();
  candidate.lid = nodes.front()->lid;
  candidate.rid = nodes.back()->rid;
  candidate.cost = cost;
  candidate.structure_cost = structure_cost;
  candidate.wcost = wcost;

  bool is_functional = false;
  for (size_t i = 0; i < nodes.size(); ++i) {
    const Node* absl_nonnull node = nodes[i];
    if (!is_functional && !pos_matcher_.IsFunctional(node->lid)) {
      absl::StrAppend(&candidate.content_key, node->key);
      absl::StrAppend(&candidate.content_value, node->value);
    } else {
      is_functional = true;
    }
    absl::StrAppend(&candidate.key, node->key);
    absl::StrAppend(&candidate.value, node->value);

    if (node->constrained_prev != nullptr ||
        (node->next != nullptr && node->next->constrained_prev == node)) {
      // If result has constrained_node, set CONTEXT_SENSITIVE.
      // If a node has constrained node, the node is generated by
      //  a) compound node and resegmented via personal name resegmentation
      //  b) compound-based reranking.
      candidate.attributes |= Attribute::CONTEXT_SENSITIVE;
    }
    if (node->attributes & Node::SPELLING_CORRECTION) {
      candidate.attributes |= Attribute::SPELLING_CORRECTION;
    }
    if (node->attributes & Node::NO_VARIANTS_EXPANSION) {
      candidate.attributes |= Attribute::NO_VARIANTS_EXPANSION;
    }
    if (node->attributes & Node::USER_DICTIONARY) {
      candidate.attributes |= Attribute::USER_DICTIONARY;
      if (node->node_type == Node::NOR_NODE && !node->key.empty() &&
          !node->value.empty()) {
        candidate.user_dictionary_spans.push_back({
            .key_offset = candidate.key.size() - node->key.size(),
            .value_offset = candidate.value.size() - node->value.size(),
            .key = node->key,
            .value = node->value,
            .lid = node->lid,
            .rid = node->rid,
        });
      }
    }
    if (node->attributes & Node::EMOTICON) {
      candidate.ranking_constraints |= RankingConstraint::NO_TOP;
    }
    if (node->attributes & Node::SUFFIX_DICTIONARY) {
      candidate.attributes |= Attribute::SUFFIX_DICTIONARY;
    }
    if (node->attributes & Node::KEY_EXPANDED) {
      candidate.attributes |= Attribute::KEY_EXPANDED_IN_DICTIONARY;
    }
  }

  if (candidate.content_key.empty() || candidate.content_value.empty()) {
    candidate.content_key = candidate.key;
    candidate.content_value = candidate.value;
  }

  candidate.inner_segment_boundary.clear();
  // For realtime conversion.
  if (options_.candidate_mode & CandidateMode::FILL_INNER_SEGMENT_INFO) {
    FillInnerSegmentInfo(nodes, candidate);
  }
}

template <typename TConnector>
absl::Span<const Node* const> NBestGenerator<TConnector>::SurnamesAt(
    uint16_t position) {
  // Paths through the same position share the lexical alternatives until
  // Reset. Keep lattice order and duplicates. Surface matching, ambiguity
  // and the matching-path limit still apply independently to each candidate.
  if (surname_position_ != position) {
    surname_position_ = position;
    surnames_.clear();
    for (const Node* node : lattice_.begin_nodes(position)) {
      if (node->node_type == Node::NOR_NODE &&
          !(node->attributes &
            (Node::USER_DICTIONARY | Node::SPELLING_CORRECTION)) &&
          pos_matcher_.IsLastName(node->lid) &&
          pos_matcher_.IsLastName(node->rid) && !node->key.empty() &&
          !node->value.empty() && node->end_pos > position &&
          node->end_pos < lattice_.key().size()) {
        surnames_.push_back(node);
      }
    }
  }
  return surnames_;
}

template <typename TConnector>
void NBestGenerator<TConnector>::FillProperNounSpans(
    Candidate& candidate, absl::Span<const Node* const absl_nonnull> nodes) {
  // Keep selected-path evidence for both single- and multi-segment
  // conversion modes. Zenz may inspect either, so a realtime-only flag would
  // silently lose protection on ordinary multi-segment conversion paths.
  {
    // These endings explicitly extend a selected proper name into a place or
    // organization expression. This is not a general-purpose suffix parser.
    constexpr std::pair<absl::string_view, absl::string_view> kNameEndings[] = {
        {"けん", "県"}, {"と", "都"}, {"ふ", "府"}, {"どう", "道"},
        {"し", "市"}, {"く", "区"}, {"ちょう", "町"},
        {"むら", "村"}, {"ぐん", "郡"}, {"しょうじ", "商事"},
    };
    // Recognize a place-name node whose RID is a typed regional suffix.
    // Do not change the existing kNameEndings concatenation policy.
    size_t key_offset = 0;
    size_t value_offset = 0;
    bool expression_open = false;
    for (size_t i = 0; i < nodes.size(); ++i) {
      const Node* node = nodes[i];
      // SYSTEM_DICTIONARY is currently unused on Node.  Consequently the
      // evidence here is a normal lexical path with proper-noun POS, *not*
      // a cryptographic guarantee of system-dictionary origin.
      const bool eligible_node =
          node->node_type == Node::NOR_NODE &&
          !(node->attributes & (Node::USER_DICTIONARY |
                                 Node::SPELLING_CORRECTION)) &&
          !node->key.empty() && !node->value.empty();
      // LID and RID encode connection characteristics, not two independent
      // semantic labels. A geographic RID must agree with the actual ending.
      // The generic regional suffix (without a specific type) is deliberately
      // excluded: a matching character string is not sufficient evidence.
      bool geographic_compound = false;
      if (eligible_node &&
          pos_matcher_.IsGeographicProperNoun(node->lid) &&
          pos_matcher_.IsGeographicSuffix(node->rid)) {
        const absl::string_view key(node->key);
        const absl::string_view value(node->value);
        geographic_compound =
            (pos_matcher_.IsGeographicWardSuffix(node->rid) &&
             key.ends_with("く") && value.ends_with("区")) ||
            (pos_matcher_.IsGeographicCitySuffix(node->rid) &&
             key.ends_with("し") && value.ends_with("市")) ||
            (pos_matcher_.IsGeographicPrefectureFuSuffix(node->rid) &&
             key.ends_with("ふ") && value.ends_with("府")) ||
            (pos_matcher_.IsGeographicVillageSuffix(node->rid) &&
             (key.ends_with("むら") || key.ends_with("そん")) &&
             value.ends_with("村")) ||
            (pos_matcher_.IsGeographicTownSuffix(node->rid) &&
             (key.ends_with("ちょう") || key.ends_with("まち")) &&
             value.ends_with("町")) ||
            (pos_matcher_.IsGeographicPrefectureKenSuffix(node->rid) &&
             key.ends_with("けん") && value.ends_with("県")) ||
            (pos_matcher_.IsGeographicCountySuffix(node->rid) &&
             key.ends_with("ぐん") && value.ends_with("郡")) ||
            (pos_matcher_.IsGeographicStationSuffix(node->rid) &&
             key.ends_with("えき") && value.ends_with("駅"));
      }
      const bool is_proper =
          eligible_node &&
          ((pos_matcher_.IsUniqueNoun(node->lid) &&
            pos_matcher_.IsUniqueNoun(node->rid)) ||
           geographic_compound);
      const bool is_geographic_node =
          is_proper && pos_matcher_.IsGeographicProperNoun(node->lid) &&
          (pos_matcher_.IsGeographicProperNoun(node->rid) ||
           geographic_compound);
      bool named_ending = false;
      if (eligible_node && expression_open && !is_proper) {
        for (const auto& ending : kNameEndings) {
          if (absl::string_view(node->key) == ending.first &&
              absl::string_view(node->value) == ending.second) {
            named_ending = true;
            break;
          }
        }
      }
      const bool surname_given_boundary =
          is_proper && expression_open && i != 0 &&
          pos_matcher_.IsLastName(nodes[i - 1]->rid) &&
          pos_matcher_.IsFirstName(node->lid);
      const bool continues_proper =
          is_proper && expression_open && i != 0 &&
          (surname_given_boundary ||
           !segmenter_.IsBoundary(*nodes[i - 1], *node, false));
      // A designated name ending may cross an ordinary segmenter boundary;
      // adjacency on the selected node path is what establishes the compound.
      if (named_ending || continues_proper) {
        converter::ProperNounSpan& span = candidate.proper_noun_spans.back();
        span.key.append(node->key);
        span.value.append(node->value);
        span.token_readings.push_back(node->key);
        // Geographic suffixes extend a geographic expression, but 商事 and
        // other proper-name types make it a mixed/non-geographic expression.
        span.is_geographic_name =
            span.is_geographic_name &&
            (is_geographic_node || (named_ending && node->value != "商事"));
        // Only assert a full name when the span began at the surname,
        // not if a preceding unrelated proper noun was merged into it.
        if (surname_given_boundary &&
            span.key_offset == key_offset - nodes[i - 1]->key.size() &&
            span.value_offset ==
                value_offset - nodes[i - 1]->value.size()) {
          span.verified_personal_full_name = true;
        }
      } else if (is_proper) {
        converter::ProperNounSpan span;
        span.key_offset = key_offset;
        span.value_offset = value_offset;
        span.key = node->key;
        span.value = node->value;
        span.token_readings.push_back(node->key);
        span.is_geographic_name = is_geographic_node;
        // A single surname-to-given-name dictionary token is a
        // full-name candidate even when its reading is ambiguous.
        span.verified_personal_full_name =
            pos_matcher_.IsLastName(node->lid) &&
            pos_matcher_.IsFirstName(node->rid);
        candidate.proper_noun_spans.push_back(std::move(span));
      }
      expression_open = is_proper || named_ending;
      key_offset += node->key.size();
      value_offset += node->value.size();
    }
  }

  // Recover a verified surname+given-name from an alternative lexical path,
  // even when the SELECTED path appends particles or other text to the name.
  // Only the exact surname+given-name surface is protected, never the suffix.
  // A general-noun selected node supplies an anchor; it is not itself proof
  // of a name.  All name evidence is drawn from the same conversion lattice.
  size_t selected_key_offset = 0;
  size_t selected_value_offset = 0;
  for (const Node* selected : nodes) {
    const bool eligible_selected =
        selected->node_type == Node::NOR_NODE &&
        !(selected->attributes &
          (Node::USER_DICTIONARY | Node::SPELLING_CORRECTION)) &&
        pos_matcher_.IsGeneralNoun(selected->lid) &&
        pos_matcher_.IsGeneralNoun(selected->rid) &&
        !selected->key.empty() && !selected->value.empty() &&
        selected->key.size() >= 3 && selected->key.size() <= 72 &&
        selected->value.size() >= 3 && selected->value.size() <= 36 &&
        selected->begin_pos < selected->end_pos &&
        selected_key_offset <= candidate.key.size() &&
        selected_value_offset <= candidate.value.size();
    if (eligible_selected) {
      const absl::string_view key_tail(candidate.key.data() +
                                           selected_key_offset,
                                       candidate.key.size() -
                                           selected_key_offset);
      const absl::string_view value_tail(candidate.value.data() +
                                             selected_value_offset,
                                         candidate.value.size() -
                                             selected_value_offset);
      bool found = false;
      bool ambiguous = false;
      std::string surname_key, surname_value;
      std::string given_key, given_value;
      // Bound the number of genuinely matching surname+given paths, not the
      // unrelated lexical alternatives in the lattice.  A raw node budget
      // caused name protection to vary with following particles because
      // extra words changed the number of unrelated given-position nodes.
      // If there are too many matches, fail closed (no name protection).
      constexpr size_t kMaxMatchingNamePaths = 64;
      size_t matching_name_paths = 0;
      for (const Node* surname : SurnamesAt(selected->begin_pos)) {
        if (!key_tail.starts_with(surname->key) ||
            !value_tail.starts_with(surname->value)) {
          continue;
        }
        for (const Node* given : lattice_.begin_nodes(surname->end_pos)) {
          if (given->node_type != Node::NOR_NODE ||
              (given->attributes &
               (Node::USER_DICTIONARY | Node::SPELLING_CORRECTION)) ||
              !pos_matcher_.IsFirstName(given->lid) ||
              !pos_matcher_.IsFirstName(given->rid) ||
              given->key.empty() || given->value.empty() ||
              given->end_pos <= surname->end_pos ||
              !key_tail.substr(surname->key.size()).starts_with(given->key) ||
              !value_tail.substr(surname->value.size()).starts_with(given->value)) {
            continue;
          }
          const size_t name_key_size =
              surname->key.size() + given->key.size();
          const size_t name_value_size =
              surname->value.size() + given->value.size();
          if (name_key_size < 9 || name_key_size > 72 ||
              name_value_size < 9 || name_value_size > 36) {
            continue;
          }

          // If the name ends INSIDE a selected general-noun node, require
          // independent evidence for the immediately following functional
          // morpheme. Otherwise a random noun prefix could be overprotected.
          if (given->end_pos < selected->end_pos) {
            bool validated_suffix_boundary = false;
            for (const Node* suffix : lattice_.begin_nodes(given->end_pos)) {
              if (suffix->node_type != Node::NOR_NODE ||
                  (suffix->attributes &
                   (Node::USER_DICTIONARY | Node::SPELLING_CORRECTION)) ||
                  !pos_matcher_.IsFunctional(suffix->lid) ||
                  suffix->key.empty() || suffix->value.empty() ||
                  !key_tail.substr(name_key_size).starts_with(suffix->key) ||
                  !value_tail.substr(name_value_size).starts_with(suffix->value)) {
                continue;
              }
              validated_suffix_boundary = true;
              break;
            }
            if (!validated_suffix_boundary) continue;
          }
          if (++matching_name_paths > kMaxMatchingNamePaths) {
            ambiguous = true;
            break;
          }
          if (found &&
              (surname_key != surname->key ||
               surname_value != surname->value ||
               given_key != given->key ||
               given_value != given->value)) {
            ambiguous = true;
            break;
          }
          found = true;
          surname_key = surname->key;
          surname_value = surname->value;
          given_key = given->key;
          given_value = given->value;
        }
        if (ambiguous) break;
      }
      if (found && !ambiguous) {
        const size_t name_key_size =
            surname_key.size() + given_key.size();
        bool overlaps_existing = false;
        for (const converter::ProperNounSpan& existing :
             candidate.proper_noun_spans) {
          if (existing.key_offset < selected_key_offset + name_key_size &&
              selected_key_offset < existing.key_offset + existing.key.size()) {
            overlaps_existing = true;
            break;
          }
        }
        if (!overlaps_existing) {
          converter::ProperNounSpan span;
          span.key_offset = selected_key_offset;
          span.value_offset = selected_value_offset;
          span.key = surname_key + given_key;
          span.value = surname_value + given_value;
          span.token_readings = {surname_key, given_key};
          span.verified_personal_full_name = true;
          candidate.proper_noun_spans.push_back(std::move(span));
        }
      }
    }
    selected_key_offset += selected->key.size();
    selected_value_offset += selected->value.size();
  }
}

template <typename TConnector>
void NBestGenerator<TConnector>::FillInnerSegmentInfo(
    absl::Span<const Node* absl_nonnull const> nodes,
    Candidate& candidate) const {
  size_t key_len = nodes[0]->key.size(), value_len = nodes[0]->value.size();
  size_t content_key_len = key_len, content_value_len = value_len;
  bool is_content_boundary = false;
  if (pos_matcher_.IsFunctional(nodes[0]->rid)) {
    is_content_boundary = true;
    content_key_len = 0;
    content_value_len = 0;
  }

  converter::InnerSegmentBoundaryBuilder builder;

  for (size_t i = 1; i < nodes.size(); ++i) {
    const Node* absl_nonnull lnode = nodes[i - 1];
    const Node* absl_nonnull rnode = nodes[i];
    constexpr bool kMultipleSegments = false;
    if (segmenter_.IsBoundary(*lnode, *rnode, kMultipleSegments)) {
      // Keep the consistency with the above logic for candidate.content_*.
      if (content_key_len == 0 || content_value_len == 0) {
        content_key_len = key_len;
        content_value_len = value_len;
      }
      builder.Add(key_len, value_len, content_key_len, content_value_len);
      key_len = 0;
      value_len = 0;
      content_key_len = 0;
      content_value_len = 0;
      is_content_boundary = false;
    }
    key_len += rnode->key.size();
    value_len += rnode->value.size();
    if (is_content_boundary) {
      continue;
    }
    // Set boundary only after content nouns or pronouns.  For example,
    // "走った" is formed as
    //     "走っ" (content word) + "た" (functional).
    // Since the content word is incomplete, we don't want to learn "走っ".
    if ((pos_matcher_.IsContentNoun(lnode->rid) ||
         pos_matcher_.IsPronoun(lnode->rid)) &&
        pos_matcher_.IsFunctional(rnode->lid)) {
      is_content_boundary = true;
    } else {
      content_key_len += rnode->key.size();
      content_value_len += rnode->value.size();
    }
  }

  // Keep the consistency with the above logic for candidate.content_*.
  if (content_key_len == 0 || content_value_len == 0) {
    content_key_len = key_len;
    content_value_len = value_len;
  }

  builder.Add(key_len, value_len, content_key_len, content_value_len);
  candidate.inner_segment_boundary =
      builder.Build(candidate.key, candidate.value);
}

template <typename TConnector>
CandidateFilter::ResultType
NBestGenerator<TConnector>::MakeCandidateFromElement(
    const ConversionOptions& options, absl::string_view original_key,
    const typename NBestGenerator<TConnector>::QueueElement& element,
    Candidate& candidate) {
  // Reuse the temporary path between queue entries. The filter retains
  // the top candidate, never the alternative path.
  auto& nodes = path_nodes_;
  nodes.clear();

  if (element.next == nullptr) {
    return CandidateFilter::BAD_CANDIDATE;
  }
  if (options_.candidate_mode &
      CandidateMode::BUILD_FROM_ONLY_FIRST_INNER_SEGMENT) {
    const QueueElement* absl_nonnull elm = element.next;
    for (; elm->next != nullptr; elm = elm->next) {
      nodes.push_back(elm->node);
      if (IsBetweenAlphabetKeys(*elm->node, *elm->next->node)) {
        return CandidateFilter::BAD_CANDIDATE;
      }
      if (segmenter_.IsBoundary(*elm->node, *elm->next->node, false)) {
        break;
      }
    }
    DCHECK_NE(elm, nullptr);

    // Does not contain the transition cost to the right
    const int cost = element.gx - elm->gx;
    const int structure_cost = element.structure_gx - elm->structure_gx;
    const int wcost = element.w_gx - elm->w_gx;
    BuildCandidateFields(candidate, cost, structure_cost, wcost, nodes);
  } else {
    for (const QueueElement* absl_nonnull elm = element.next;
         elm->next != nullptr; elm = elm->next) {
      nodes.push_back(elm->node);
    }

    DCHECK(!nodes.empty());
    DCHECK(!top_nodes_.empty());

    BuildCandidateFields(candidate, element.gx, element.structure_gx,
                         element.w_gx, nodes);
  }

  // Filtering depends on the lexical fields and nodes, not name evidence.
  // Rejected paths need no name search unless exposed as debug candidates.
  const auto result = filter_.FilterCandidate(options, original_key, &candidate,
                                              top_nodes_, nodes);
#ifndef MOZC_CANDIDATE_DEBUG
  if (result != CandidateFilter::GOOD_CANDIDATE) return result;
#endif
  FillProperNounSpans(candidate, nodes);
  return result;
}

// Set candidates.
template <typename TConnector>
void NBestGenerator<TConnector>::SetCandidates(const ConversionOptions& options,
                                               absl::string_view original_key,
                                               const size_t expand_size,
                                               Segment& segment) {
  DCHECK(begin_node_);
  DCHECK(end_node_);

  if (!lattice_.has_lattice()) {
    LOG(ERROR) << "Must create lattice in advance";
    return;
  }

  while (segment.candidates_size() < expand_size) {
    Candidate* candidate = segment.push_back_candidate();
    DCHECK(candidate);

    // if Next() returns false, no more entries are generated.
    if (!Next(options, original_key, *candidate)) {
      segment.pop_back_candidate();
      break;
    }
  }
#ifdef MOZC_CANDIDATE_DEBUG
  // Append moved bad_candidates_ to segment.removed_candidates_for_debug_.
  segment.removed_candidates_for_debug_.insert(
      segment.removed_candidates_for_debug_.end(),
      std::make_move_iterator(bad_candidates_.begin()),
      std::make_move_iterator(bad_candidates_.end()));
  bad_candidates_.clear();
#endif  // MOZC_CANDIDATE_DEBUG
}

template <typename TConnector>
void NBestGenerator<TConnector>::Expand(const QueueElement& top) {
  const Node& right = *top.node;
  const bool left_edge = right.begin_pos == begin_node_->end_pos;
  const bool right_edge = right.begin_pos == end_node_->begin_pos;
  DCHECK(!(left_edge && right_edge));
  const bool edge = left_edge || right_edge;
  const int word = right_edge ? 0 : right.wcost;
  const int adjustment = right_edge ? right.cost - end_node_->cost : word;
  const auto push = [&](const Connection& link) {
    const int gx = link.cost + adjustment + link.penalty + top.gx;
    const int structure = (edge ? 0 : link.cost) + link.penalty / 2;
    agenda_.Push(CreateNewElement(link.left, &top, link.left->cost + gx, gx,
                                  top.structure_gx + structure,
                                  top.w_gx + word + structure));
  };

  // Until Reset the position fixes the left nodes and their order. The
  // only other right-side inputs to BoundaryCheck and GetTransitionCost
  // are node type, lid, predecessor constraint and an initial ASCII letter.
  auto& entry =
      connections_[(right.begin_pos + right.lid) % connections_.size()];
  const Node* cached = entry.right;
  if (cached && cached->begin_pos == right.begin_pos &&
      cached->lid == right.lid && cached->node_type == right.node_type &&
      cached->constrained_prev == right.constrained_prev &&
      StartsWithAlphabetKey(*cached) == StartsWithAlphabetKey(right)) {
    for (size_t i = 0; i < entry.size; ++i) push(entry.links[i]);
    return;
  }
  entry.right = &right;
  entry.size = 0;
  // Consecutive homophones often have identical grammar. Within this
  // expansion the right node and edge are fixed. Share only the boundary
  // and transition, never the left node, its path cost or its adjustment.
  const bool check_alphabet = !edge && StartsWithAlphabetKey(right);
  const Node* previous = nullptr;
  BoundaryCheckResult boundary = INVALID;
  int transition = 0;
  for (const Node* left : lattice_.end_nodes(right.begin_pos)) {
    // Skip nodes overlapping the start of this segment.
    if (left->begin_pos < begin_node_->end_pos &&
        begin_node_->end_pos < left->end_pos)
      continue;
    const int delta = left_edge ? left->cost - begin_node_->cost : 0;
    if (left_edge && (delta > kCostDiff ||
                      (left != begin_node_ && left->rid == begin_node_->rid)))
      continue;
    if (!previous || previous->rid != left->rid ||
        previous->node_type != left->node_type ||
        ((previous->attributes ^ left->attributes) &
         Node::STARTS_WITH_PARTICLE) ||
        (check_alphabet &&
         EndsWithAlphabetKey(*previous) != EndsWithAlphabetKey(*left)) ||
        right.constrained_prev == left || right.constrained_prev == previous) {
      previous = left;
      boundary = BoundaryCheck(*left, right, edge);
      if (boundary != INVALID) transition = GetTransitionCost(*left, right);
    }
    if (boundary == INVALID) continue;
    const Connection link{
        left, transition + delta,
        boundary == VALID_WEAK_CONNECTED ? kWeakConnectedPenalty : 0};
    if (left_edge) {
      // Compare fx without the common right.wcost + top.gx, preserving
      // the first minimum. Only that connection enters the agenda.
      const auto score = [](const Connection& c) {
        return static_cast<int64_t>(c.left->cost) + c.cost + c.penalty;
      };
      if (!entry.size || score(link) < score(entry.links[0])) {
        entry.links[0] = link;
        entry.size = 1;
      }
    } else {
      // Never truncate the search. A list too large to cache is streamed
      // in full and cannot be reused on a subsequent expansion.
      push(link);
      if (entry.size < entry.links.size())
        entry.links[entry.size++] = link;
      else
        entry.right = nullptr;
    }
  }
  if (left_edge && entry.size) push(entry.links[0]);
}

template <typename TConnector>
bool NBestGenerator<TConnector>::Next(const ConversionOptions& options,
                                      absl::string_view original_key,
                                      Candidate& candidate) {
  // |cost| and |structure_cost| are calculated as follows:
  //
  // Example:
  // |left_node| => |node1| => |node2| => |node3| => |right_node|.
  // |node1| .. |node3| consists of a candidate.
  //
  // cost = (left_node->cost - begin_node_->cost) +
  //        trans(left_node, node1) + node1->wcost +
  //        trans(node1,     node2) + node2->wcost +
  //        trans(node2,     node3) + node3->wcost +
  //        trans(node3, rigt_node) +
  //        (right_node->cost - end_node_->cost)
  // structure_cost = trans(node1, node2) + trans(node2, node3);
  // wcost = node1->wcost +
  //        trans(node1,     node2) + node2->wcost +
  //        trans(node2,     node3) + node3->wcost
  //
  // Here (left_node->cost - begin_node_->cost) and
  //      (right_node->cost - end_node->cost) act as an approximation
  // of marginalized costs of the candidate |node1| .. |node3|.
  // "marginalized cost" means that how likely the left_node or right_node
  // are selected by taking the all paths encoded in the lattice.
  // These approximated costs are exactly 0 when taking Viterbi-best
  // path.

  // Insert Viterbi best result here to make sure that
  // the top result is Viterbi best result.
  if (!viterbi_result_checked_) {
    viterbi_result_checked_ = true;
    // Use CandidateFilter so that filter is initialized with the
    // Viterbi-best path.
    switch (InsertTopResult(options, original_key, candidate)) {
      case CandidateFilter::GOOD_CANDIDATE:
        return true;
      case CandidateFilter::STOP_ENUMERATION:
        return false;
        // Viterbi best result was tried to be inserted but reverted.
      case CandidateFilter::BAD_CANDIDATE:
#ifdef MOZC_CANDIDATE_DEBUG
        bad_candidates_.push_back(candidate);
        break;
#endif  // MOZC_CANDIDATE_DEBUG
      default:
        // do nothing
        break;
    }
  }

  const int KMaxTrial = 500;
  int num_trials = 0;

  while (!agenda_.IsEmpty()) {
    const QueueElement* absl_nonnull top = agenda_.Top();
    agenda_.Pop();
    const Node* absl_nonnull rnode = top->node;

    if (num_trials++ > KMaxTrial) {  // too many trials
      MOZC_VLOG(2) << "too many trials: " << num_trials;
      return false;
    }

    // reached to the goal.
    if (rnode->end_pos == begin_node_->end_pos) {
      const CandidateFilter::ResultType filter_result =
          MakeCandidateFromElement(options, original_key, *top, candidate);

      switch (filter_result) {
        case CandidateFilter::GOOD_CANDIDATE:
          return true;
        case CandidateFilter::STOP_ENUMERATION:
          return false;
        case CandidateFilter::BAD_CANDIDATE:
#ifdef MOZC_CANDIDATE_DEBUG
          bad_candidates_.push_back(candidate);
          break;
#endif  // MOZC_CANDIDATE_DEBUG
        default:
          break;
          // do nothing
      }
      continue;
    }

    DCHECK_NE(rnode->end_pos, begin_node_->end_pos);

    Expand(*top);
  }

  return false;
}

template <typename TConnector>
typename NBestGenerator<TConnector>::BoundaryCheckResult
NBestGenerator<TConnector>::BoundaryCheck(const Node& lnode, const Node& rnode,
                                          bool is_edge) const {
  // Special case, no boundary check
  if (rnode.node_type == Node::CON_NODE || lnode.node_type == Node::CON_NODE) {
    return VALID;
  }

  // We don't want to connect alphabet keys within a segment.
  // If "eupho" is not in the dictionary, "eupho" as an as-is fallback is
  // expected rather than "EUpho" (EU + pho).
  if (!is_edge && IsBetweenAlphabetKeys(lnode, rnode)) {
    return INVALID;
  }

  switch (options_.boundary_mode) {
    case STRICT:
      return NBestGenerator::CheckStrict(lnode, rnode, is_edge);
    case ONLY_MID:
      return NBestGenerator::CheckOnlyMid(lnode, rnode, is_edge);
    case ONLY_EDGE:
      return NBestGenerator::CheckOnlyEdge(lnode, rnode, is_edge);
    default:
      LOG(ERROR) << "Invalid check mode";
  }
  return INVALID;
}

template <typename TConnector>
typename NBestGenerator<TConnector>::BoundaryCheckResult
NBestGenerator<TConnector>::CheckOnlyMid(const Node& lnode, const Node& rnode,
                                         bool is_edge) const {
  // is_boundary is true if there is a grammar-based boundary
  // between lnode and rnode
  const bool is_boundary = (lnode.node_type == Node::HIS_NODE ||
                            segmenter_.IsBoundary(lnode, rnode, false));
  if (!is_edge && is_boundary) {
    // There is a boundary within the segment.
    return INVALID;
  }

  if (is_edge && !is_boundary) {
    // Here is not the boundary gramatically, but segmented by
    // other reason.
    return VALID_WEAK_CONNECTED;
  }

  return VALID;
}

template <typename TConnector>
typename NBestGenerator<TConnector>::BoundaryCheckResult
NBestGenerator<TConnector>::CheckOnlyEdge(const Node& lnode, const Node& rnode,
                                          bool is_edge) const {
  // is_boundary is true if there is a grammar-based boundary
  // between lnode and rnode
  const bool is_boundary = (lnode.node_type == Node::HIS_NODE ||
                            segmenter_.IsBoundary(lnode, rnode, true));
  if (is_edge != is_boundary) {
    // on the edge, have a boundary.
    // not on the edge, not the case.
    return INVALID;
  } else {
    return VALID;
  }
}

template <typename TConnector>
typename NBestGenerator<TConnector>::BoundaryCheckResult
NBestGenerator<TConnector>::CheckStrict(const Node& lnode, const Node& rnode,
                                        bool is_edge) const {
  // is_boundary is true if there is a grammar-based boundary
  // between lnode and rnode
  const bool is_boundary = (lnode.node_type == Node::HIS_NODE ||
                            segmenter_.IsBoundary(lnode, rnode, false));

  if (is_edge != is_boundary) {
    // on the edge, have a boundary.
    // not on the edge, not the case.
    return INVALID;
  } else {
    return VALID;
  }
}

template <typename TConnector>
bool NBestGenerator<TConnector>::MakeCandidateFromBestPath(
    Candidate& candidate) {
  top_nodes_.clear();
  int total_wcost = 0;
  DCHECK(begin_node_);
  DCHECK(end_node_);
  for (const Node* node = begin_node_->next; node != end_node_;
       node = node->next) {
    if (node != begin_node_->next) {
      if (IsBetweenAlphabetKeys(*top_nodes_.back(), *node)) {
        return false;
      }
      total_wcost += node->wcost;
    }
    top_nodes_.push_back(node);
  }
  DCHECK(!top_nodes_.empty());

  // |cost| includes transition cost to left and right segments
  const int cost = (end_node_->cost - end_node_->wcost) - begin_node_->cost;
  // |structure_cost|: transition cost between nodes in segments
  const int structure_cost =
      end_node_->prev->cost - begin_node_->next->cost - total_wcost;
  // |wcost|: nodes cost without transition costs
  const int wcost = end_node_->prev->cost - begin_node_->next->cost +
                    begin_node_->next->wcost;

  MakeCandidate(candidate, cost, structure_cost, wcost, top_nodes_);
  return true;
}

template <typename TConnector>
void NBestGenerator<TConnector>::MakePrefixCandidateFromBestPath(
    Candidate& candidate) {
  top_nodes_.clear();
  int total_extra_wcost = 0;  // wcost sum excepting the first node
  DCHECK(begin_node_);
  DCHECK(end_node_);
  const Node* prev_node = begin_node_;
  for (const Node* node = begin_node_->next; node != end_node_;
       node = node->next) {
    if (prev_node != begin_node_ &&
        segmenter_.IsBoundary(*prev_node, *node, false)) {
      break;
    }
    top_nodes_.push_back(node);
    if (node != begin_node_->next) {
      total_extra_wcost += node->wcost;
    }
    prev_node = node;
  }
  DCHECK(!top_nodes_.empty());

  // Prefix candidate's |cost| does not include the transition cost
  // to right segments / nodes.
  const int cost = top_nodes_.back()->cost;

  const int structure_cost =
      top_nodes_.back()->cost - begin_node_->next->cost - total_extra_wcost;

  // |wcost|: nodes cost without transition costs
  const int wcost = top_nodes_.back()->cost - begin_node_->next->cost +
                    begin_node_->next->wcost;

  MakeCandidate(candidate, cost, structure_cost, wcost, top_nodes_);
}

template <typename TConnector>
int NBestGenerator<TConnector>::InsertTopResult(
    const ConversionOptions& options, absl::string_view original_key,
    Candidate& candidate) {
  if (options_.candidate_mode &
      CandidateMode::BUILD_FROM_ONLY_FIRST_INNER_SEGMENT) {
    MakePrefixCandidateFromBestPath(candidate);
  } else {
    if (!MakeCandidateFromBestPath(candidate)) {
      return CandidateFilter::STOP_ENUMERATION;
    }
  }
  if (options.request_type == RequestType::SUGGESTION) {
    candidate.attributes |= Attribute::REALTIME_CONVERSION;
  }

  const int result = filter_.FilterCandidate(options, original_key, &candidate,
                                             top_nodes_, top_nodes_);
  return result;
}

template <typename TConnector>
int NBestGenerator<TConnector>::GetTransitionCost(const Node& lnode,
                                                  const Node& rnode) {
  constexpr int kInvalidPenaltyCost = 100000;
  if (rnode.constrained_prev != nullptr && &lnode != rnode.constrained_prev) {
    return kInvalidPenaltyCost;
  }
  connector_.ResetCacheIfNecessary(rnode.lid);
  return connector_.GetTransitionCost(lnode.rid, rnode.lid);
}

template class NBestGenerator<CachingConnector<true>>;
template class NBestGenerator<CachingConnector<false>>;
}  // namespace mozc
