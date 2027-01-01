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

#include "converter/immutable_converter.h"

#include <algorithm>
#include <array>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <memory>
#include <optional>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "absl/algorithm/container.h"
#include "absl/base/nullability.h"
#include "absl/container/flat_hash_set.h"
#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/strings/strip.h"
#include "absl/types/span.h"
#include "base/container/trie.h"
#include "base/japanese_util.h"
#include "base/number_util.h"
#include "base/strings/unicode.h"
#include "base/util.h"
#include "base/vlog.h"
#include "converter/attribute.h"
#include "converter/caching_connector.h"
#include "converter/candidate.h"
#include "converter/connector.h"
#include "converter/key_corrector.h"
#include "converter/lattice.h"
#include "converter/nbest_generator.h"
#include "converter/node.h"
#include "converter/node_allocator.h"
#include "converter/node_list_builder.h"
#include "converter/segmenter.h"
#include "converter/segments.h"
#include "dictionary/dictionary_interface.h"
#include "dictionary/dictionary_token.h"
#include "dictionary/pos_group.h"
#include "dictionary/pos_matcher.h"
#include "engine/modules.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "request/options.h"

namespace mozc {
namespace {

using ::mozc::converter::Attribute;
using ::mozc::converter::Candidate;
using ::mozc::dictionary::DictionaryInterface;
using ::mozc::dictionary::Token;

constexpr size_t kMaxSegmentsSize = 256;
constexpr size_t kMaxCharLength = 1024;
constexpr size_t kMaxCharLengthForReverseConversion = 600;  // 200 chars in UTF8
constexpr int kMaxCost = 32767;
constexpr int kMinCost = -32767;
constexpr int kDefaultNumberCost = 3000;
constexpr int kMaxNodesSize = 8192;

class KeyCorrectedNodeListBuilder : public BaseNodeListBuilder {
 public:
  KeyCorrectedNodeListBuilder(size_t pos, absl::string_view original_lookup_key,
                              const KeyCorrector& key_corrector,
                              NodeAllocator* allocator)
      : BaseNodeListBuilder(allocator, kMaxNodesSize),
        pos_(pos),
        original_lookup_key_(original_lookup_key),
        key_corrector_(key_corrector) {}

  ResultType OnToken(absl::string_view key, absl::string_view actual_key,
                     Token token) override {
    const size_t offset =
        key_corrector_.GetOriginalOffset(pos_, token.key.size());
    if (!KeyCorrector::IsValidPosition(offset) || offset == 0) {
      return TRAVERSE_NEXT_KEY;
    }
    Node* node = NewNodeFromToken(std::move(token));
    node->key.assign(original_lookup_key_.data() + pos_, offset);
    node->wcost += KeyCorrector::GetCorrectedCostPenalty(node->key);
    AppendToResult(node);
    return TRAVERSE_CONTINUE;
  }

 private:
  const size_t pos_;
  const absl::string_view original_lookup_key_;
  const KeyCorrector& key_corrector_;
};

void InsertCorrectedNodes(size_t pos, absl::string_view key,
                          const ConversionOptions& options,
                          const KeyCorrector* key_corrector,  // nullable
                          const DictionaryInterface& dictionary,
                          Lattice* lattice) {
  if (key_corrector == nullptr) {
    return;
  }
  absl::string_view prefix = key_corrector->GetCorrectedPrefix(pos);
  if (prefix.empty()) {
    return;
  }
  KeyCorrectedNodeListBuilder builder(pos, key, *key_corrector,
                                      lattice->node_allocator());
  // Typing correction must not reinterpret a corrected numeric fragment as
  // a ZIP code; the alias is only allowed at genuine lattice key boundaries.
  ConversionOptions corrected_options = options;
  corrected_options.enable_hyphenless_zipcode_alias = false;
  dictionary.LookupPrefix(prefix, corrected_options, &builder);
  lattice->Insert(pos, builder.result_view());
}

bool IsNumber(const char c) { return c >= '0' && c <= '9'; }

bool ContainsWhiteSpacesOnly(const absl::string_view s) {
  for (ConstChar32Iterator iter(s); !iter.Done(); iter.Next()) {
    switch (iter.Get()) {
      case 0x09:    // TAB
      case 0x20:    // Half-width space
      case 0x3000:  // Full-width space
        break;
      default:
        return false;
    }
  }
  return true;
}

// <number, suffix>
std::pair<absl::string_view, absl::string_view> DecomposeNumberAndSuffix(
    absl::string_view input) {
  absl::string_view suffix = input;
  while (!suffix.empty() && IsNumber(suffix.front())) {
    suffix.remove_prefix(1);
  }
  return std::make_pair(input.substr(0, input.size() - suffix.size()), suffix);
}

// <prefix, number>
std::pair<absl::string_view, absl::string_view> DecomposePrefixAndNumber(
    absl::string_view input) {
  absl::string_view prefix = input;
  while (!prefix.empty() && IsNumber(prefix.back())) {
    prefix.remove_suffix(1);
  }
  return std::make_pair(prefix, input.substr(prefix.size()));
}

void NormalizeHistorySegments(Segments* segments) {
  for (Segment& segment : segments->history_segments()) {
    if (segment.candidates_size() == 0) {
      continue;
    }

    Candidate* c = segment.mutable_candidate(0);
    const size_t original_key_size = c->key.size();
    const size_t original_value_size = c->value.size();
    const size_t original_content_key_size = c->content_key.size();
    const size_t original_content_value_size = c->content_value.size();
    absl::string_view history_key =
        (c->key.size() > segment.key().size()) ? c->key : segment.key();
    const std::string value = c->value;
    const std::string content_value = c->content_value;
    const std::string content_key = c->content_key;
    std::string key =
        japanese_util::FullWidthAsciiToHalfWidthAscii(history_key);
    c->value = japanese_util::FullWidthAsciiToHalfWidthAscii(value);
    c->content_value =
        japanese_util::FullWidthAsciiToHalfWidthAscii(content_value);
    c->content_key = japanese_util::FullWidthAsciiToHalfWidthAscii(content_key);
    c->key = key;
    segment.set_key(key);

    // Ad-hoc rewrite for Numbers
    // Since number candidate is generative, i.e., any number can be
    // written by users, we normalize the value here. normalzied number
    // is used for the ranking tweaking based on history
    if (key.size() > 1 && key == c->value && key == c->content_value &&
        key == c->key && key == c->content_key &&
        Util::GetScriptType(key) == Util::NUMBER && IsNumber(key.back())) {
      key = key.back();  // use the last digit only
      segment.set_key(key);
      c->value = key;
      c->content_value = key;
      c->content_key = key;
    }
    if (c->key.size() != original_key_size ||
        c->value.size() != original_value_size ||
        c->content_key.size() != original_content_key_size ||
        c->content_value.size() != original_content_value_size) {
      c->inner_segment_boundary.clear();
    }
  }
}

// Returns the vector of the inner segment's key.
std::vector<absl::string_view> GetBoundaryInfo(const Candidate& c) {
  std::vector<absl::string_view> ret;
  for (const auto& iter : c.inner_segments()) {
    ret.emplace_back(iter.GetKey());
  }
  return ret;
}

// Input is a list of FIRST_INNER_SEGMENT candidate, which is the first segment
// of each n-best path.
// Basic idea is that we can filter a candidate when we already added the
// candidate with the same key and there is a cost gap
//
// Example:
//   segment key: "わたしのなまえは"
//   candidates: {{"わたしの", "私の"}, {"わたしの", "渡しの"}, {"わたし",
//   "渡し"}}
// Here,"渡しの" will be filtered if there is a cost gap from "私の"
class FirstInnerSegmentCandidateChecker {
 public:
  explicit FirstInnerSegmentCandidateChecker(const Segment& target_segment,
                                             int cost_max_diff)
      : target_segment_(target_segment), cost_max_diff_(cost_max_diff) {}

  bool IsGoodCandidate(const Candidate& c) {
    if (c.key.size() != target_segment_.key().size() &&
        IsPrefixAdded(c.value)) {
      // Filter a candidate if its prefix is already added unless it is the
      // single segment candidate.
      return false;
    }

    if (min_cost_.has_value() && c.cost - *min_cost_ > cost_max_diff_) {
      return false;
    }

    return true;
  }

  void AddEntry(const Candidate& c) {
    constexpr bool kPlaceholderValue = true;
    trie_.AddEntry(c.value, kPlaceholderValue);

    if (Util::ContainsScriptType(c.value, Util::KANJI)) {
      // Do not use non-kanji entry's cost. Sometimes it is too small.
      if (!min_cost_.has_value()) {
        min_cost_ = c.cost;
      } else {
        *min_cost_ = std::min(*min_cost_, c.cost);
      }
    }
  }

 private:
  // Returns true if the prefix of value has already added
  bool IsPrefixAdded(absl::string_view value) const {
    bool data;
    size_t key_length;
    return trie_.LongestMatch(value, &data, &key_length);
  }

  const Segment& target_segment_;
  int cost_max_diff_;
  std::optional<int> min_cost_;
  Trie<bool> trie_;
};

bool IsOneKanaOneKanjiNode(const dictionary::PosMatcher& pos_matcher,
                           const Node& node) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }

  if ((node.attributes & Node::USER_DICTIONARY) != 0) {
    return false;
  }

  if (node.key.empty() || node.value.empty()) {
    return false;
  }

  if (node.key == node.value) {
    return false;
  }

  if (Util::GetScriptType(node.key) != Util::HIRAGANA) {
    return false;
  }

  if (Util::CharsLen(node.key) != 1) {
    return false;
  }

  if (Util::CharsLen(node.value) != 1) {
    return false;
  }

  if (!Util::ContainsScriptType(node.value, Util::KANJI)) {
    return false;
  }

  // Do not suppress proper nouns such as names.
  if (pos_matcher.IsUniqueNoun(node.lid) ||
      pos_matcher.IsUniqueNoun(node.rid)) {
    return false;
  }

  return true;
}

bool IsKanaFunctionalNode(const dictionary::PosMatcher& pos_matcher,
                          const Node& node) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }

  if (node.key.empty()) {
    return false;
  }

  if (node.key != node.value) {
    return false;
  }

  if (Util::GetScriptType(node.key) != Util::HIRAGANA) {
    return false;
  }

  return pos_matcher.IsFunctional(node.lid) ||
         pos_matcher.IsFunctional(node.rid);
}

bool HasSameSpanKanaFunctionalNode(const dictionary::PosMatcher& pos_matcher,
                                   const Lattice& lattice,
                                   const Node& target) {
  for (const Node* node : lattice.begin_nodes(target.begin_pos)) {
    if (node == &target) {
      continue;
    }

    if (node->end_pos != target.end_pos) {
      continue;
    }

    if (IsKanaFunctionalNode(pos_matcher, *node)) {
      return true;
    }
  }

  return false;
}

using FunctionalReachability = std::vector<std::vector<bool>>;

FunctionalReachability BuildFunctionalReachability(
    const dictionary::PosMatcher& pos_matcher,
    const Lattice& lattice,
    size_t begin_pos) {
  const size_t key_size = lattice.key().size();

  FunctionalReachability reachable(
      key_size + 1, std::vector<bool>(key_size + 1, false));

  for (size_t i = begin_pos; i <= key_size; ++i) {
    reachable[i][i] = true;
  }

  for (size_t start = begin_pos; start < key_size; ++start) {
    for (size_t pos = start; pos < key_size; ++pos) {
      if (!reachable[start][pos]) {
        continue;
      }

      for (const Node* node : lattice.begin_nodes(pos)) {
        if (node->end_pos > key_size) {
          continue;
        }

        if (node->end_pos == pos) {
          continue;
        }

        if (!IsKanaFunctionalNode(pos_matcher, *node)) {
          continue;
        }

        reachable[start][node->end_pos] = true;
      }
    }
  }

  return reachable;
}

bool StartsWithStringView(absl::string_view text, absl::string_view prefix) {
  return text.size() >= prefix.size() &&
         text.substr(0, prefix.size()) == prefix;
}

bool EndsWithStringView(absl::string_view text, absl::string_view suffix) {
  return text.size() >= suffix.size() &&
         text.substr(text.size() - suffix.size()) == suffix;
}

bool IsPlainDictionaryNode(const Node& n) {
  return n.node_type == Node::NOR_NODE && !n.constrained_prev &&
         n.attributes == 0;
}

// A bare decade can describe an age range. Distinguish its phases
// from a counter followed by a predicate or another counted item.
bool DescribesInterval(const Node& particle,
                       const dictionary::PosMatcher& pos) {
  if (particle.value != "も" || !IsPlainDictionaryNode(particle) ||
      !particle.next ||
      !pos.IsAcceptableParticleAtBeginOfSegment(particle.lid) ||
      particle.key != particle.value)
    return false;
  const Node& phase = *particle.next;
  if (!IsPlainDictionaryNode(phase) || phase.lid != phase.rid ||
      !pos.IsContentNoun(phase.lid) || pos.IsUniqueNoun(phase.lid) ||
      (phase.value != "前半" && phase.value != "半ば" &&
       phase.value != "後半") ||
      !phase.next)
    return false;
  // A time adjunct can modify a separate action (後半に出る).
  // Require a bare phase or a predicative ending, including にして.
  const Node& ending = *phase.next;
  if (ending.node_type == Node::EOS_NODE) return true;
  if (!IsPlainDictionaryNode(ending) || !pos.IsSuffixWord(ending.lid) ||
      ending.key != ending.value)
    return false;
  if (ending.value == "だ" || ending.value == "です") return true;
  // An auxiliary after して (e.g. してほしい) makes this a request
  // to put something in that phase, not an age description.
  const Node* verb = ending.next;
  if (!verb || !verb->next || !verb->next->next ||
      pos.IsFunctional(verb->next->next->lid))
    return false;
  return ending.value == "に" && IsPlainDictionaryNode(*verb) &&
         verb->key == "し" && verb->value == verb->key &&
         pos.IsSuffixWord(verb->lid) && IsPlainDictionaryNode(*verb->next) &&
         verb->next->key == "て" && verb->next->value == verb->next->key &&
         pos.IsSuffixWord(verb->next->lid);
}

// One surface can appear both as a lexical noun and as a number
// with a counter. Require a dictionary analysis with identical bounds.
const Node* CounterReading(const Node& part, const Lattice& lattice,
                           const dictionary::PosMatcher& pos) {
  if (!IsPlainDictionaryNode(part)) return nullptr;
  if (pos.IsCounterSuffixWord(part.rid)) return &part;
  if (!pos.IsGeneralNoun(part.lid) || part.lid != part.rid) return nullptr;
  for (const Node* n : lattice.begin_nodes(part.begin_pos)) {
    if (n->end_pos == part.end_pos && n->key == part.key &&
        n->value == part.value && IsPlainDictionaryNode(*n) &&
        pos.IsKanjiNumber(n->lid) && pos.IsCounterSuffixWord(n->rid))
      return n;
  }
  return nullptr;
}

// Both parses must account for the same kana and the same leading
// digit. Only the final place value can compete with a counter.
bool DecadeAndCounter(const Node& number, const Node& first,
                      const Node& counter, const dictionary::PosMatcher& pos) {
  if (!IsPlainDictionaryNode(number) || !IsPlainDictionaryNode(first) ||
      !IsPlainDictionaryNode(counter) || !pos.IsKanjiNumber(number.lid) ||
      !pos.IsKanjiNumber(number.rid) || !pos.IsCounterSuffixWord(counter.rid) ||
      !(pos.IsNumber(first.lid) || pos.IsKanjiNumber(first.lid)) ||
      number.begin_pos != first.begin_pos ||
      number.end_pos != counter.end_pos ||
      Util::GetScriptType(number.key) != Util::HIRAGANA ||
      Util::CharsLen(number.value) != 2 ||
      !EndsWithStringView(number.value, "十"))
    return false;
  const auto stem = Util::Utf8SubString(number.value, 0, 1);
  if (&first == &counter) {
    return number.key == counter.key && Util::CharsLen(counter.value) == 2 &&
           StartsWithStringView(counter.value, stem);
  }
  return first.end_pos == counter.begin_pos &&
         number.key == absl::StrCat(first.key, counter.key) &&
         Util::CharsLen(counter.value) == 1 &&
         (first.value == stem ||
          first.value == NumberUtil::KanjiNumberToArabicNumber(stem));
}

bool HasRegisteredInterval(const Lattice& lattice, size_t start, size_t end) {
  for (size_t i = start; i < end; ++i)
    for (const Node* part : lattice.begin_nodes(i))
      if (part->attributes & Node::USER_DICTIONARY) return true;
  return false;
}

// A change to the numeral may also consume its unit, e.g. the
// prefix turns a tens place into a counter and strands the final
// syllable. Require the original quantity as a whole dictionary
// entry, and leave competing whole words to ordinary verification.
bool PreservesCountedNumber(const Node& number, const Node& replacement,
                            const Node& tail, const Lattice& lattice,
                            const dictionary::PosMatcher& pos,
                            const dictionary::UserDictionaryInterface& user) {
  const Node& unit = *number.next;
  if (!IsPlainDictionaryNode(unit) || !pos.IsCounterSuffixWord(unit.lid) ||
      unit.lid != unit.rid || !IsPlainDictionaryNode(tail) ||
      unit.begin_pos != tail.begin_pos || unit.value == tail.value ||
      HasRegisteredInterval(lattice, number.begin_pos, tail.end_pos))
    return false;
  // The revised path may join the counter to the next particle as
  // one kana word. Never extend the comparison into a content word.
  if (unit.end_pos != tail.end_pos) {
    const Node* particle = unit.next;
    if (!particle || !IsPlainDictionaryNode(*particle) ||
        !pos.IsAcceptableParticleAtBeginOfSegment(particle->lid) ||
        particle->key != particle->value || particle->end_pos != tail.end_pos ||
        tail.key != tail.value ||
        tail.key != absl::StrCat(unit.key, particle->key))
      return false;
  } else if (unit.key != tail.key) {
    return false;
  }
  const auto key = absl::StrCat(number.key, unit.key);
  const auto quantity = absl::StrCat(number.value, unit.value);
  // The unforced tail need not be the spelling of the competing
  // compound (二重 + 章 vs 二重唱). Check the forced prefix in
  // either numeral script, even when the digit was a separate node.
  const auto digit = Util::Utf8SubString(number.value, 0, 1);
  const auto counter = Util::Utf8SubString(
      replacement.value, replacement.begin_pos == number.begin_pos ? 1 : 0);
  const auto kanji = absl::StrCat(digit, counter);
  const auto arabic =
      absl::StrCat(NumberUtil::KanjiNumberToArabicNumber(digit), counter);
  bool attested = false;
  for (const Node* entry : lattice.begin_nodes(number.begin_pos)) {
    if (entry->end_pos == tail.end_pos && tail.end_pos != unit.end_pos &&
        entry->key == absl::StrCat(number.key, tail.key))
      return false;
    if (entry->key != key || entry->end_pos != unit.end_pos) continue;
    if (StartsWithStringView(entry->value, kanji) ||
        StartsWithStringView(
            japanese_util::FullWidthAsciiToHalfWidthAscii(entry->value),
            arabic))
      return false;
    if (IsPlainDictionaryNode(*entry) && pos.IsKanjiNumber(entry->lid) &&
        pos.IsCounterSuffixWord(entry->rid) && entry->value == quantity)
      attested = true;
  }
  return attested && !user.IsSuppressedEntry(key, quantity);
}

bool IsOrdinaryCalendarNode(const Node& node) {
  return node.node_type == Node::NOR_NODE && !node.constrained_prev &&
         !(node.attributes & (Node::USER_DICTIONARY | Node::KEY_EXPANDED));
}

// Prefer an independent date over a homophonous noun prefix only when a
// whole calendar noun follows, optionally with final punctuation.
bool IsCalendarHead(const Node& day, const Lattice& lattice,
                    const dictionary::PosMatcher& pos) {
  return day.begin_pos == 0 && IsOrdinaryCalendarNode(day) &&
         day.value != "日" && EndsWithStringView(day.value, "日") &&
         pos.IsContentNoun(day.lid) && !pos.IsUniqueNoun(day.lid) &&
         absl::c_any_of(lattice.begin_nodes(0), [&](const Node* head) {
           return head->key == day.key && pos.IsNounPrefix(head->lid) &&
                  IsOrdinaryCalendarNode(*head);
         });
}

bool IsCalendarEvent(const Node& event, const Lattice& lattice,
                     const dictionary::PosMatcher& pos) {
  if (!IsOrdinaryCalendarNode(event) || !pos.IsGeneralNoun(event.lid) ||
      event.lid != event.rid || event.key == "び" ||
      !EndsWithStringView(event.key, "び") ||
      !EndsWithStringView(event.value, "日")) {
    return false;
  }
  // An uncommon calendar spelling (悪日) must not promote an unrelated
  // noun with the same reading (あくび).
  if (absl::c_any_of(lattice.begin_nodes(event.begin_pos),
                     [&](const Node* other) {
                       return other->end_pos == event.end_pos &&
                              other->value != event.value &&
                              ((other->attributes & Node::USER_DICTIONARY) ||
                               (pos.IsContentNoun(other->lid) &&
                                other->wcost < event.wcost));
                     })) {
    return false;
  }
  return event.end_pos == lattice.key().size() ||
         absl::c_any_of(lattice.begin_nodes(event.end_pos),
                        [&](const Node* tail) {
                          return tail->end_pos == lattice.key().size() &&
                                 pos.IsJapanesePunctuations(tail->lid);
                        });
}

void PreferCalendarBoundary(const dictionary::PosMatcher& pos,
                            Lattice* lattice) {
  for (Node* day : lattice->begin_nodes(0)) {
    if (day->end_pos < lattice->key().size() &&
        IsCalendarHead(*day, *lattice, pos) &&
        absl::c_any_of(
            lattice->begin_nodes(day->end_pos),
            [&](const Node* event) {
              return IsCalendarEvent(*event, *lattice, pos);
            })) {
      constexpr int kCalendarBonus = 500;
      day->wcost -= kCalendarBonus;
    }
  }
}

bool HasFunctionalPathInRange(const FunctionalReachability& reachable,
                              size_t begin_pos, size_t end_pos) {
  if (begin_pos >= reachable.size()) {
    return false;
  }

  if (end_pos >= reachable[begin_pos].size()) {
    return false;
  }

  return reachable[begin_pos][end_pos];
}

enum class BoundaryContextForRecomposition {
  kNoHistory,
  kClosedNominal,
  kOpenParticle,
  kPredicateOrFunctional,
  kPunctuation,
  kUnknown,
};

struct FunctionalPrefixEvidence {
  size_t begin_pos = 0;
  size_t end_pos = 0;
  absl::string_view key;
};

bool EndsWithAnyStringView(
    absl::string_view text,
    std::initializer_list<absl::string_view> suffixes) {
  for (absl::string_view suffix : suffixes) {
    if (EndsWithStringView(text, suffix)) {
      return true;
    }
  }
  return false;
}

bool StartsWithAnyStringView(
    absl::string_view text,
    std::initializer_list<absl::string_view> prefixes) {
  for (absl::string_view prefix : prefixes) {
    if (StartsWithStringView(text, prefix)) {
      return true;
    }
  }
  return false;
}

bool EndsWithJapanesePunctuationLike(absl::string_view value) {
  return EndsWithAnyStringView(value, {
      "。", "、", "！", "？", "!", "?", ".", ",", " ", "　",
  });
}

bool EndsWithOpenParticleLike(absl::string_view value) {
  // These endings usually keep an argument/attachment slot open.  In such
  // contexts, content predicates after the boundary can be legitimate:
  //   責任を | になった -> 責任を担った
  return EndsWithAnyStringView(value, {
      "を", "が", "は", "も", "に", "で", "へ", "と", "の",
      "から", "まで", "より", "や",
  });
}

bool IsNominalHistoryNode(const dictionary::PosMatcher& pos_matcher,
                          const Node& node) {
  if (pos_matcher.IsContentNoun(node.lid) ||
      pos_matcher.IsContentNoun(node.rid) ||
      pos_matcher.IsPronoun(node.lid) || pos_matcher.IsPronoun(node.rid) ||
      pos_matcher.IsUniqueNoun(node.lid) ||
      pos_matcher.IsUniqueNoun(node.rid) ||
      pos_matcher.IsGeneralNoun(node.lid) ||
      pos_matcher.IsGeneralNoun(node.rid) ||
      pos_matcher.IsUnknown(node.lid) || pos_matcher.IsUnknown(node.rid)) {
    return true;
  }

  // Surface fallback for user dictionary history, ASCII identifiers, product
  // names, numbers, and other committed noun-like tokens whose POS IDs are not
  // always reliable enough at this boundary.
  return Util::ContainsScriptType(node.value, Util::KANJI) ||
         Util::ContainsScriptType(node.value, Util::KATAKANA) ||
         Util::ContainsScriptType(node.value, Util::ALPHABET) ||
         Util::ContainsScriptType(node.value, Util::NUMBER);
}

BoundaryContextForRecomposition ClassifyBoundaryContextForRecomposition(
    const dictionary::PosMatcher& pos_matcher, const Node& node) {
  if (node.value.empty()) {
    return BoundaryContextForRecomposition::kUnknown;
  }

  if (EndsWithJapanesePunctuationLike(node.value)) {
    return BoundaryContextForRecomposition::kPunctuation;
  }

  if (EndsWithOpenParticleLike(node.value)) {
    return BoundaryContextForRecomposition::kOpenParticle;
  }

  if (IsNominalHistoryNode(pos_matcher, node)) {
    return BoundaryContextForRecomposition::kClosedNominal;
  }

  if (pos_matcher.IsFunctional(node.lid) || pos_matcher.IsFunctional(node.rid)) {
    return BoundaryContextForRecomposition::kPredicateOrFunctional;
  }

  return BoundaryContextForRecomposition::kUnknown;
}

BoundaryContextForRecomposition ClassifyBoundaryContextForRecomposition(
    const dictionary::PosMatcher& pos_matcher, const Lattice& lattice,
    size_t conversion_begin_pos) {
  if (conversion_begin_pos == 0) {
    return BoundaryContextForRecomposition::kNoHistory;
  }

  const Node* fallback = nullptr;
  for (const Node* prev : lattice.end_nodes(conversion_begin_pos)) {
    if (prev == nullptr || prev->end_pos != conversion_begin_pos) {
      continue;
    }
    if (prev->node_type != Node::HIS_NODE || prev->value.empty()) {
      continue;
    }

    // MakeLattice may insert an EOS-like HIS_NODE with rid == 0 at the end of
    // history.  Prefer the concrete history node when available.
    if (prev->rid != 0) {
      return ClassifyBoundaryContextForRecomposition(pos_matcher, *prev);
    }
    if (fallback == nullptr) {
      fallback = prev;
    }
  }

  if (fallback != nullptr) {
    return ClassifyBoundaryContextForRecomposition(pos_matcher, *fallback);
  }

  return BoundaryContextForRecomposition::kUnknown;
}

bool IsSupportedFunctionalPrefixForRecomposition(absl::string_view key) {
  if (key.empty()) {
    return false;
  }

  // A single "と" or "の" is too ambiguous for this generic scorer:
  //   写真 | とった
  //   田 | の字
  // Compound paths such as "とは" can still be used because they carry more
  // functional evidence.
  if (key == "と" || key == "の") {
    return false;
  }

  if (key == "に" || key == "で" || key == "へ" || key == "を" ||
      key == "が" || key == "は" || key == "も") {
    return true;
  }

  if (key.size() > absl::string_view("に").size() &&
      StartsWithAnyStringView(key, {
          "に", "で", "と", "の", "は", "も", "が", "を", "へ",
          "から", "まで", "より",
      })) {
    return true;
  }

  return false;
}

bool IsSupportedWholeFunctionalChainForRecomposition(absl::string_view key) {
  if (key.empty()) {
    return false;
  }

  if (StartsWithStringView(key, "なの") ||
      StartsWithStringView(key, "なん")) {
    return true;
  }

  // Conditional "なら" after a noun-like committed context should remain a
  // functional chain, not be consumed as the proper noun "奈良".
  //
  // Keep this deliberately narrower than a bare "な" prefix:
  //   練習 | なら   -> 練習なら, not 練習奈良
  //   練習 | ならば -> 練習ならば
  //   彼   | ならでは -> 彼ならでは
  return key == "なら" || StartsWithStringView(key, "ならば") ||
         StartsWithStringView(key, "ならでは");
}

bool HasContinuationNodeFrom(const Lattice& lattice, size_t begin_pos,
                             const Node& excluded_node) {
  if (begin_pos >= lattice.key().size()) {
    return false;
  }

  for (const Node* node : lattice.begin_nodes(begin_pos)) {
    if (node == nullptr || node == &excluded_node) {
      continue;
    }
    if (node->node_type != Node::NOR_NODE) {
      continue;
    }
    if (node->end_pos <= node->begin_pos) {
      continue;
    }
    return true;
  }

  return false;
}

std::optional<FunctionalPrefixEvidence> FindFunctionalPrefixEvidence(
    const FunctionalReachability& reachable, const Lattice& lattice,
    size_t conversion_begin_pos, const Node& competing_node) {
  if (competing_node.begin_pos != conversion_begin_pos) {
    return std::nullopt;
  }
  if (competing_node.end_pos > lattice.key().size()) {
    return std::nullopt;
  }

  const absl::string_view competing_key =
      lattice.key().substr(conversion_begin_pos,
                           competing_node.end_pos - conversion_begin_pos);

  // Whole-span functional chain evidence.
  //
  // This covers cases like:
  //   彼 | なのか
  //
  // where the competing content node consumes the whole current span
  // ("なのか" -> "七日") and there is no separate continuation node after
  // the functional chain.
  if (HasFunctionalPathInRange(reachable, conversion_begin_pos,
                               competing_node.end_pos) &&
      IsSupportedWholeFunctionalChainForRecomposition(competing_key)) {
    return FunctionalPrefixEvidence{conversion_begin_pos,
                                    competing_node.end_pos, competing_key};
  }

  // Require at least two reading characters after the functional prefix.  This
  // avoids broad demotion of compact expressions such as 二時 and keeps the
  // scorer focused on phrase-like boundary drift.
  constexpr size_t kMinRemainingChars = 2;

  for (size_t end_pos = conversion_begin_pos + 1;
       end_pos < competing_node.end_pos; ++end_pos) {
    const absl::string_view remaining_key =
        lattice.key().substr(end_pos, competing_node.end_pos - end_pos);
    if (Util::CharsLen(remaining_key) < kMinRemainingChars) {
      continue;
    }
    if (!HasFunctionalPathInRange(reachable, conversion_begin_pos, end_pos)) {
      continue;
    }

    if (!HasContinuationNodeFrom(lattice, end_pos, competing_node)) {
      continue;
    }

    const absl::string_view prefix_key =
        lattice.key().substr(conversion_begin_pos,
                             end_pos - conversion_begin_pos);
    if (!IsSupportedFunctionalPrefixForRecomposition(prefix_key)) {
      continue;
    }

    FunctionalPrefixEvidence evidence;
    evidence.begin_pos = conversion_begin_pos;
    evidence.end_pos = end_pos;
    evidence.key = prefix_key;
    return evidence;
  }

  return std::nullopt;
}

bool IsNaraContentNodeForRecomposition(const Node& node,
                                       size_t conversion_begin_pos) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }

  if ((node.attributes & Node::USER_DICTIONARY) != 0) {
    return false;
  }

  if (node.begin_pos != conversion_begin_pos) {
    return false;
  }

  if (node.key.empty() || node.value.empty() || node.key == node.value) {
    return false;
  }

  if (!StartsWithStringView(node.key, "なら")) {
    return false;
  }

  if (!StartsWithStringView(node.value, "奈良")) {
    return false;
  }

  if (Util::GetScriptType(node.key) != Util::HIRAGANA) {
    return false;
  }

  return true;
}

bool IsPrefixConsumingContentNodeForRecomposition(
    const dictionary::PosMatcher& pos_matcher, const Node& node,
    size_t conversion_begin_pos) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }
  if ((node.attributes & Node::USER_DICTIONARY) != 0) {
    return false;
  }
  if (node.begin_pos != conversion_begin_pos) {
    return false;
  }
  if (node.end_pos <= node.begin_pos) {
    return false;
  }
  if (node.key.empty() || node.value.empty() || node.key == node.value) {
    return false;
  }
  if (Util::GetScriptType(node.key) != Util::HIRAGANA) {
    return false;
  }

  // Functional/kana nodes are the protected side, not the penalty target.
  if (pos_matcher.IsFunctional(node.lid) || pos_matcher.IsFunctional(node.rid)) {
    return false;
  }
  if ((pos_matcher.IsUniqueNoun(node.lid) ||
       pos_matcher.IsUniqueNoun(node.rid)) &&
      !IsNaraContentNodeForRecomposition(node, conversion_begin_pos)) {
    return false;
  }

  return Util::ContainsScriptType(node.value, Util::KANJI) ||
         Util::ContainsScriptType(node.value, Util::KATAKANA) ||
         Util::ContainsScriptType(node.value, Util::NUMBER);
}

bool IsNumericContentNodeForRecomposition(
    const dictionary::PosMatcher& pos_matcher, const Node& node) {
  return pos_matcher.IsNumber(node.lid) ||
         pos_matcher.IsNumber(node.rid) ||
         pos_matcher.IsKanjiNumber(node.lid) ||
         pos_matcher.IsKanjiNumber(node.rid);
}

bool HasKanaFunctionalPredecessor(const dictionary::PosMatcher& pos_matcher,
                                  const Lattice& lattice,
                                  const Node& target,
                                  size_t conversion_begin_pos) {
  if (target.begin_pos <= conversion_begin_pos) {
    return false;
  }

  for (const Node* prev : lattice.end_nodes(target.begin_pos)) {
    if (prev == nullptr) {
      continue;
    }

    if (prev->end_pos != target.begin_pos) {
      continue;
    }

    if (IsKanaFunctionalNode(pos_matcher, *prev)) {
      return true;
    }
  }

  return false;
}

bool HasTeDeTailPredecessor(const dictionary::PosMatcher& pos_matcher,
                            const Lattice& lattice,
                            const Node& target,
                            size_t conversion_begin_pos) {
  if (target.begin_pos <= conversion_begin_pos) {
    return false;
  }

  for (const Node* prev : lattice.end_nodes(target.begin_pos)) {
    if (prev == nullptr) {
      continue;
    }

    if (prev->end_pos != target.begin_pos) {
      continue;
    }

    if (prev->node_type != Node::NOR_NODE) {
      continue;
    }

    if (prev->key.empty()) {
      continue;
    }

    if (Util::GetScriptType(prev->key) != Util::HIRAGANA) {
      continue;
    }

    // Do not reject nodes whose key and value differ.
    //
    // In inputs such as:
    //   じっこうできてたの
    //   あるけてたの
    //   さがしてたの
    //   しつもんしてたの
    //
    // the preceding node can be a predicate-like chunk such as
    // "じっこうできて" -> "実行できて", not an independent kana node "て".
    if (!EndsWithStringView(prev->key, "て") &&
        !EndsWithStringView(prev->key, "で")) {
      continue;
    }

    // Proper nouns ending with て/で are more likely to be lexical content.
    // The "たの" guard is intended for predicate + て/で + た + の.
    if (pos_matcher.IsUniqueNoun(prev->lid) ||
        pos_matcher.IsUniqueNoun(prev->rid)) {
      continue;
    }

    return true;
  }

  return false;
}

bool HasTaNoFunctionalPredecessor(const dictionary::PosMatcher& pos_matcher,
                                  const Lattice& lattice,
                                  const Node& target,
                                  size_t conversion_begin_pos) {
  return HasKanaFunctionalPredecessor(pos_matcher, lattice, target,
                                      conversion_begin_pos) ||
         HasTeDeTailPredecessor(pos_matcher, lattice, target,
                                conversion_begin_pos);
}

// Returns true only when the target content node competes with a known
// functional-kana path such as "に+は" or "た+の".
//
// The important distinction is this:
//
//   Bad target:
//     に は  -> 二 は
//     て た の -> て 他 の
//
//   Not a target:
//     じ を -> 字 を
//     せ が -> 背 が
//     き に -> 気 に
//     で ましたら -> 出 ましたら
//     み も -> 身 も
//
// In Japanese, "content word + functional word" is normal.  Therefore,
// the guard must not fire merely because a one-kana one-kanji node is
// followed by a functional node.
bool HasKnownFunctionalKanaHijackPath(
    const dictionary::PosMatcher& pos_matcher,
    const Lattice& lattice,
    const FunctionalReachability& reachable,
    const Node& node,
    size_t conversion_begin_pos) {
  const absl::string_view full_key = lattice.key();
  if (node.begin_pos >= full_key.size()) {
    return false;
  }

  const absl::string_view rest = full_key.substr(node.begin_pos);

  // Keep this list deliberately small.  These are not "all functional
  // expressions"; they are functional-kana paths that are especially likely
  // to be hijacked by a short one-kanji content word.
  //
  // Add new entries only with both positive and negative regression tests.
  const absl::string_view kHijackPhrases[] = {
      "には",
      "にも",
      "にしか",
      "では",
      "とは",
      "たの",
  };

  for (const absl::string_view phrase : kHijackPhrases) {
    if (!StartsWithStringView(rest, phrase)) {
      continue;
    }

    // The content node must cover the first functional morpheme.
    // Example:
    //   node.key == "に", phrase == "には"
    //   node.key == "た", phrase == "たの"
    if (!StartsWithStringView(phrase, node.key)) {
      continue;
    }

    if (phrase.size() <= node.key.size()) {
      continue;
    }
    if (phrase == "にしか" &&
        !(rest == "にしか" && node.key == "に" &&
          (pos_matcher.IsKanjiNumber(node.lid) ||
           pos_matcher.IsKanjiNumber(node.rid)))) {
      // A longer reading may represent a quantity ("二しかない") or may be
      // reranked using real left context after candidate generation. Do not
      // globally penalize a numeric node before that context is available.
      continue;
    }

    const size_t phrase_end_pos = node.begin_pos + phrase.size();
    if (!HasFunctionalPathInRange(reachable, node.begin_pos, phrase_end_pos)) {
      continue;
    }

    // "たの" is dangerous if applied globally because "田の..." and "他の..."
    // can be legitimate content-word paths.
    //
    // Suppress "た" only when it appears after a functional or predicate-like
    // te/de context, such as:
    //
    //   してたの
    //   実行できてたの
    //   歩けてたの
    //   探してたの
    //   質問してたの
    //
    // The preceding "て" is not always an independent kana-functional node.
    // It can be folded into the previous node as in "実行できて".
    if (node.key == "た" &&
        !HasTaNoFunctionalPredecessor(
            pos_matcher, lattice, node, conversion_begin_pos)) {
      continue;
    }

    return true;
  }

  return false;
}

bool IsKanjiNumberNode(const dictionary::PosMatcher& pos_matcher,
                       const Node& node) {
  return pos_matcher.IsKanjiNumber(node.lid) ||
         pos_matcher.IsKanjiNumber(node.rid);
}

bool IsNumericEvidenceNode(const dictionary::PosMatcher& pos_matcher,
                           const Node& node) {
  if (pos_matcher.IsNumber(node.lid) || pos_matcher.IsNumber(node.rid)) {
    return true;
  }

  if (pos_matcher.IsKanjiNumber(node.lid) ||
      pos_matcher.IsKanjiNumber(node.rid)) {
    return true;
  }

  if (pos_matcher.IsCounterSuffixWord(node.lid) ||
      pos_matcher.IsCounterSuffixWord(node.rid)) {
    return true;
  }

  return false;
}

bool HasNumericEvidenceAfterFunctionalPrefix(
    const dictionary::PosMatcher& pos_matcher,
    const Lattice& lattice,
    const FunctionalReachability& reachable,
    const Node& node) {
  if (!IsKanjiNumberNode(pos_matcher, node)) {
    return false;
  }

  const size_t key_size = lattice.key().size();

  // Look after zero or more functional-kana nodes following this number.
  // Example:
  //   に は ぐうすう
  //   二 は 偶数
  //
  // From node.end_pos, "は" is functional.  After that, "偶数" is numeric
  // evidence, so the penalty should be reduced.
  for (size_t pos = node.end_pos; pos <= key_size; ++pos) {
    if (!reachable[node.end_pos][pos]) {
      continue;
    }

    for (const Node* next : lattice.begin_nodes(pos)) {
      if (next == &node) {
        continue;
      }

      if (IsNumericEvidenceNode(pos_matcher, *next)) {
        return true;
      }
    }
  }

  return false;
}

constexpr int kNumericEvidenceDiscount = 1800;

int GetFunctionalKanaGuardPenalty(
    const dictionary::PosMatcher& pos_matcher,
    const Lattice& lattice,
    const FunctionalReachability& reachable,
    const Node& node) {
  constexpr int kBasePenalty = 3500;
  constexpr int kKanjiNumberDiscount = 700;

  int penalty = kBasePenalty;

  if (IsKanjiNumberNode(pos_matcher, node)) {
    penalty -= kKanjiNumberDiscount;
  }

  if (HasNumericEvidenceAfterFunctionalPrefix(
          pos_matcher, lattice, reachable, node)) {
    penalty -= kNumericEvidenceDiscount;
  }

  return std::max(0, penalty);
}

bool IsShortWholeSpanCandidate(const dictionary::PosMatcher& pos_matcher,
                               const Node& node) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }

  if ((node.attributes & Node::USER_DICTIONARY) != 0) {
    return false;
  }

  if (node.key.empty() || node.value.empty()) {
    return false;
  }

  if (node.key == node.value) {
    return false;
  }

  if (Util::GetScriptType(node.key) != Util::HIRAGANA) {
    return false;
  }

  const size_t key_chars = Util::CharsLen(node.key);
  if (key_chars != 2) {
    return false;
  }

  if (!Util::ContainsScriptType(node.value, Util::KANJI)) {
    return false;
  }

  // Do not use proper nouns as general evidence for suppressing short splits.
  if (pos_matcher.IsUniqueNoun(node.lid) ||
      pos_matcher.IsUniqueNoun(node.rid)) {
    return false;
  }

  return true;
}

bool HasCompetitiveShortWholeSpanCandidate(
    const dictionary::PosMatcher& pos_matcher,
    const Connector& connector,
    const Lattice& lattice,
    const Node& left,
    const Node& right) {
  if (left.end_pos != right.begin_pos) {
    return false;
  }

  const absl::string_view span_key =
      lattice.key().substr(left.begin_pos, right.end_pos - left.begin_pos);

  if (Util::CharsLen(span_key) != 2) {
    return false;
  }

  const int split_cost =
      left.wcost + connector.GetTransitionCost(left.rid, right.lid) +
      right.wcost;

  int best_whole_cost = kMaxCost;

  for (const Node* whole : lattice.begin_nodes(left.begin_pos)) {
    if (whole == &left || whole == &right) {
      continue;
    }

    if (whole->end_pos != right.end_pos) {
      continue;
    }

    if (!IsShortWholeSpanCandidate(pos_matcher, *whole)) {
      continue;
    }

    best_whole_cost = std::min(best_whole_cost, whole->wcost);
  }

  if (best_whole_cost == kMaxCost) {
    return false;
  }

  // 500 * log(100).  This value is already used elsewhere in this file as a
  // reasonable candidate-cost gap, so keep the new guard on the same scale.
  constexpr int kMaxWholeSpanCostGap = 2302;

  return best_whole_cost - split_cost <= kMaxWholeSpanCostGap;
}

int GetShortCompoundSplitPenalty(
    const dictionary::PosMatcher& pos_matcher,
    const Node& node) {
  constexpr int kBasePenalty = 1600;
  constexpr int kNumericDiscount = 700;

  int penalty = kBasePenalty;

  // Kanji numbers and numeric/counter-like words are legitimate in short
  // expressions such as "二時", "五分", "三個".  Penalize them less, but do not
  // completely exempt them; otherwise "に|じ" still wins too easily.
  if (IsKanjiNumberNode(pos_matcher, node) ||
      IsNumericEvidenceNode(pos_matcher, node)) {
    penalty -= kNumericDiscount;
  }

  return std::max(0, penalty);
}

bool StartsWithLiteral(absl::string_view text, absl::string_view prefix) {
  return text.size() >= prefix.size() &&
         text.substr(0, prefix.size()) == prefix;
}

bool EndsWithLiteral(absl::string_view text, absl::string_view suffix) {
  return text.size() >= suffix.size() &&
         text.substr(text.size() - suffix.size()) == suffix;
}

bool HasAnyPrefix(absl::string_view text,
                  std::initializer_list<absl::string_view> prefixes) {
  for (absl::string_view prefix : prefixes) {
    if (StartsWithLiteral(text, prefix)) {
      return true;
    }
  }
  return false;
}

bool HasAnySuffix(absl::string_view text,
                  std::initializer_list<absl::string_view> suffixes) {
  for (absl::string_view suffix : suffixes) {
    if (EndsWithLiteral(text, suffix)) {
      return true;
    }
  }
  return false;
}

bool IsGrammarLikeReading(absl::string_view key) {
  return HasAnySuffix(key, {
      "るな",
      "ない",
      "ます",
      "ました",
      "ません",
      "した",
      "して",
      "してる",
      "してた",
      "たい",
      "のに",
      "ように",
      "には",
      "にも",
      "では",
      "とは",
  });
}

bool IsShortAllKanjiValue(absl::string_view value) {
  if (value.empty()) {
    return false;
  }
  if (Util::CharsLen(value) > 3) {
    return false;
  }
  return Util::GetScriptType(value) == Util::KANJI;
}

bool IsSahenNounLikeId(const dictionary::PosMatcher& pos_matcher,
                       uint16_t id) {
  // In pos_matcher_rule.def, "Unknown" corresponds to 名詞,サ変接続.
  // The name is historical; use this wrapper to express the actual intent.
  return pos_matcher.IsUnknown(id);
}

bool HasSahenNounHistoryPredecessor(
    const dictionary::PosMatcher& pos_matcher,
    const Lattice& lattice,
    size_t conversion_begin_pos) {
  if (conversion_begin_pos == 0) {
    return false;
  }

  for (const Node* prev : lattice.end_nodes(conversion_begin_pos)) {
    if (prev == nullptr) {
      continue;
    }

    if (prev->end_pos != conversion_begin_pos) {
      continue;
    }

    if (prev->node_type != Node::HIS_NODE) {
      continue;
    }

    if (IsSahenNounLikeId(pos_matcher, prev->lid) ||
        IsSahenNounLikeId(pos_matcher, prev->rid)) {
      return true;
    }
  }

  return false;
}

bool IsShitaiContentNounHijackNode(
    const dictionary::PosMatcher& pos_matcher,
    const Node& node) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }

  if (node.key != "したい") {
    return false;
  }

  // Keep the grammatical/kana "したい" candidate intact.
  if (node.value == "したい") {
    return false;
  }

  if (Util::GetScriptType(node.key) != Util::HIRAGANA) {
    return false;
  }

  if (!Util::ContainsScriptType(node.value, Util::KANJI)) {
    return false;
  }

  // Do not suppress proper nouns.
  if (pos_matcher.IsUniqueNoun(node.lid) ||
      pos_matcher.IsUniqueNoun(node.rid)) {
    return false;
  }

  return true;
}

bool HasKanaSurfaceNodeAt(const Lattice& lattice, size_t begin_pos,
                          absl::string_view surface) {
  for (const Node* node : lattice.begin_nodes(begin_pos)) {
    if (node == nullptr) {
      continue;
    }
    if (node->node_type != Node::NOR_NODE) {
      continue;
    }
    if (node->key == surface && node->value == surface) {
      return true;
    }
  }
  return false;
}

bool HasSahenShitaPredicateEvidence(const Lattice& lattice,
                                    size_t conversion_begin_pos) {
  // Prefer the direct kana predicate node:
  //   した -> した
  if (HasKanaSurfaceNodeAt(lattice, conversion_begin_pos, "した")) {
    return true;
  }

  // Some paths may be represented as:
  //   し -> し
  //   た -> た
  for (const Node* node : lattice.begin_nodes(conversion_begin_pos)) {
    if (node == nullptr) {
      continue;
    }
    if (node->node_type != Node::NOR_NODE) {
      continue;
    }
    if (node->key != "し" || node->value != "し") {
      continue;
    }
    if (node->end_pos <= node->begin_pos ||
        node->end_pos >= lattice.key().size()) {
      continue;
    }
    if (HasKanaSurfaceNodeAt(lattice, node->end_pos, "た")) {
      return true;
    }
  }

  return false;
}

bool IsShitaContentHijackNode(
    const dictionary::PosMatcher& pos_matcher, const Node& node,
    size_t conversion_begin_pos) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }

  if ((node.attributes & Node::USER_DICTIONARY) != 0) {
    return false;
  }

  if (node.begin_pos != conversion_begin_pos) {
    return false;
  }

  if (node.key.empty() || node.value.empty() || node.key == node.value) {
    return false;
  }

  if (!StartsWithStringView(node.key, "した")) {
    return false;
  }

  // Target only the "した..." content-hijack family.
  //
  // Examples:
  //   確認 | した     -> 確認下
  //   実行 | したの   -> 実行舌の
  //   修正 | したん   -> 修正シタン
  //   確認 | したのか -> 確認下のか / 確認舌のか
  const bool is_shita_hijack =
      StartsWithStringView(node.value, "下") ||
      StartsWithStringView(node.value, "舌");
  const bool is_shitan_hijack =
      StartsWithStringView(node.key, "したん") &&
      (Util::ContainsScriptType(node.value, Util::KANJI) ||
       Util::ContainsScriptType(node.value, Util::KATAKANA));

  if (!is_shita_hijack && !is_shitan_hijack) {
    return false;
  }

  if (Util::GetScriptType(node.key) != Util::HIRAGANA) {
    return false;
  }

  if (!Util::ContainsScriptType(node.value, Util::KANJI) &&
      !Util::ContainsScriptType(node.value, Util::KATAKANA)) {
    return false;
  }

  // Do not suppress proper nouns.
  if (pos_matcher.IsUniqueNoun(node.lid) ||
      pos_matcher.IsUniqueNoun(node.rid)) {
    return false;
  }

  return true;
}

bool EndsWithAdministrativeUnit(absl::string_view value) {
  return EndsWithLiteral(value, "都") ||
         EndsWithLiteral(value, "道") ||
         EndsWithLiteral(value, "府") ||
         EndsWithLiteral(value, "県") ||
         EndsWithLiteral(value, "市") ||
         EndsWithLiteral(value, "区") ||
         EndsWithLiteral(value, "町") ||
         EndsWithLiteral(value, "村") ||
         EndsWithLiteral(value, "国") ||
         EndsWithLiteral(value, "公") ||
         EndsWithLiteral(value, "私");
}

bool HasAdministrativePredecessor(const Lattice& lattice,
                                  size_t begin_pos) {
  if (begin_pos == 0) {
    return false;
  }

  for (const Node* prev : lattice.end_nodes(begin_pos)) {
    if (prev == nullptr) {
      continue;
    }

    if (prev->end_pos != begin_pos) {
      continue;
    }

    // Handle both:
    //   history context: 山梨県(HIS_NODE) + りつ
    //   continuous input: 山梨県(NOR_NODE) + りつ + 美術館
    if (prev->node_type != Node::HIS_NODE &&
        prev->node_type != Node::NOR_NODE) {
      continue;
    }

    if (EndsWithAdministrativeUnit(prev->value)) {
      return true;
    }
  }

  return false;
}

bool HasRitsuSuffixCandidate(const Lattice& lattice, size_t begin_pos) {
  for (const Node* node : lattice.begin_nodes(begin_pos)) {
    if (node == nullptr) {
      continue;
    }

    if (node->key == "りつ" && node->value == "立") {
      return true;
    }
  }

  return false;
}

bool IsRitsuHijackNode(const dictionary::PosMatcher& pos_matcher,
                       const Node& node) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }

  if (node.key != "りつ") {
    return false;
  }

  // Keep the intended administrative suffix candidate.
  if (node.value == "立") {
    return false;
  }

  if (Util::GetScriptType(node.key) != Util::HIRAGANA) {
    return false;
  }

  if (!Util::ContainsScriptType(node.value, Util::KANJI)) {
    return false;
  }

  if (pos_matcher.IsUniqueNoun(node.lid) ||
      pos_matcher.IsUniqueNoun(node.rid)) {
    return false;
  }

  return true;
}

struct PlaceSuffixEvidence {
  absl::string_view key;
  absl::string_view value;
};

bool IsPlaceSuffixEvidenceNode(const Node& node) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }

  if (node.key.empty() || node.value.empty()) {
    return false;
  }

  // Keep this list conservative.  These suffixes are strong evidence that the
  // preceding same-span candidate is a place name rather than "content + が".
  static constexpr PlaceSuffixEvidence kStrongPlaceSuffixes[] = {
      {"ほうめん", "方面"},
      {"ほうこう", "方向"},
      {"ふきん", "付近"},
      {"きんぺん", "近辺"},
      {"しゅうへん", "周辺"},
      {"かいわい", "界隈"},
      {"いったい", "一帯"},
      {"きんこう", "近郊"},
      {"ちほう", "地方"},
      {"ちいき", "地域"},

      {"えき", "駅"},
      {"えきまえ", "駅前"},
      {"くうこう", "空港"},
      {"みなと", "港"},
      {"こう", "港"},
      {"おんせん", "温泉"},

      {"こうえん", "公園"},
      {"びじゅつかん", "美術館"},
      {"はくぶつかん", "博物館"},
      {"としょかん", "図書館"},
      {"だいがく", "大学"},
      {"こうこう", "高校"},
      {"びょういん", "病院"},

      {"えんせん", "沿線"},
      {"どうろ", "道路"},
      {"こくどう", "国道"},
      {"けんどう", "県道"},
      {"かいどう", "街道"},

      {"いき", "行き"},
      {"ゆき", "行き"},
      {"はつ", "発"},
      {"ちゃく", "着"},
      {"けいゆ", "経由"},
  };

  for (const PlaceSuffixEvidence& suffix : kStrongPlaceSuffixes) {
    if (node.key == suffix.key && node.value == suffix.value) {
      return true;
    }
  }

  return false;
}

bool HasPlaceSuffixEvidence(const Lattice& lattice, size_t begin_pos) {
  if (begin_pos >= lattice.key().size()) {
    return false;
  }

  for (const Node* node : lattice.begin_nodes(begin_pos)) {
    if (node == nullptr) {
      continue;
    }

    if (node->end_pos <= node->begin_pos ||
        node->end_pos > lattice.key().size()) {
      continue;
    }

    if (IsPlaceSuffixEvidenceNode(*node)) {
      return true;
    }
  }

  return false;
}

bool IsGaParticleNode(const dictionary::PosMatcher& pos_matcher,
                      const Node& node) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }

  if (node.key != "が" || node.value != "が") {
    return false;
  }

  return IsKanaFunctionalNode(pos_matcher, node);
}

bool IsPlaceLikeNode(const dictionary::PosMatcher& pos_matcher,
                     const Node& node) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }

  if (node.key.empty() || node.value.empty()) {
    return false;
  }

  if (node.key == node.value) {
    return false;
  }

  if (Util::GetScriptType(node.key) != Util::HIRAGANA) {
    return false;
  }

  if (!Util::ContainsScriptType(node.value, Util::KANJI)) {
    return false;
  }

  if (Util::CharsLen(node.key) < 2) {
    return false;
  }

  // Place names in Mozc are usually proper nouns.  Also accept candidates
  // ending in an administrative unit for cases such as "山梨県".
  return pos_matcher.IsUniqueNoun(node.lid) ||
         pos_matcher.IsUniqueNoun(node.rid) ||
         EndsWithAdministrativeUnit(node.value);
}

bool HasSameSpanPlaceCandidate(const dictionary::PosMatcher& pos_matcher,
                               const Lattice& lattice,
                               size_t begin_pos,
                               size_t end_pos) {
  if (begin_pos >= end_pos || end_pos > lattice.key().size()) {
    return false;
  }

  for (const Node* candidate : lattice.begin_nodes(begin_pos)) {
    if (candidate == nullptr) {
      continue;
    }

    if (candidate->end_pos != end_pos) {
      continue;
    }

    if (IsPlaceLikeNode(pos_matcher, *candidate)) {
      return true;
    }
  }

  return false;
}

bool IsOneKanaOneKanjiGaFusedNode(const Node& node) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }

  if ((node.attributes & Node::USER_DICTIONARY) != 0) {
    return false;
  }

  if (node.key.empty() || node.value.empty()) {
    return false;
  }

  if (Util::GetScriptType(node.key) != Util::HIRAGANA) {
    return false;
  }

  constexpr absl::string_view kGa = "が";

  if (!EndsWithLiteral(node.key, kGa) ||
      !EndsWithLiteral(node.value, kGa)) {
    return false;
  }

  const absl::string_view content_key =
      node.key.substr(0, node.key.size() - kGa.size());
  const absl::string_view content_value =
      node.value.substr(0, node.value.size() - kGa.size());

  if (content_key.empty() || content_value.empty()) {
    return false;
  }

  if (Util::GetScriptType(content_key) != Util::HIRAGANA) {
    return false;
  }

  if (Util::CharsLen(content_key) != 1) {
    return false;
  }

  if (Util::CharsLen(content_value) != 1) {
    return false;
  }

  if (!Util::ContainsScriptType(content_value, Util::KANJI)) {
    return false;
  }

  // Unlike IsOneKanaOneKanjiNode(), do not reject proper nouns here.
  // This guard is already gated by:
  //   same-span place candidate + strong place suffix.
  //
  // The problematic candidate can be a fused node such as:
  //   しが -> 子が
  // with ckey=し and cval=子.
  return true;
}

bool IsContentKanjiNodeForAdverbialGuard(
    const dictionary::PosMatcher& pos_matcher,
    const Node& node) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }
  if (node.key.empty() || node.value.empty()) {
    return false;
  }
  if (node.key == node.value) {
    return false;
  }
  if (Util::GetScriptType(node.key) != Util::HIRAGANA) {
    return false;
  }
  if (!Util::ContainsScriptType(node.value, Util::KANJI)) {
    return false;
  }

  const size_t key_chars = Util::CharsLen(node.key);
  if (key_chars < 2 || key_chars > 4) {
    return false;
  }

  // Proper nouns are handled by ApplyGrammarLikeProperNounGuard().
  if (pos_matcher.IsUniqueNoun(node.lid) ||
      pos_matcher.IsUniqueNoun(node.rid)) {
    return false;
  }

  return true;
}

bool HasSameStartAdverbialNiCandidate(
    const dictionary::PosMatcher& pos_matcher,
    const Lattice& lattice,
    const Node& node) {
  const std::string target_key = absl::StrCat(node.key, "に");
  const std::string self_adverbial_value = absl::StrCat(node.value, "に");

  for (const Node* candidate : lattice.begin_nodes(node.begin_pos)) {
    if (candidate == &node) {
      continue;
    }
    if (candidate->end_pos <= node.end_pos) {
      continue;
    }
    if (candidate->key != target_key) {
      continue;
    }
    if (!EndsWithLiteral(candidate->value, "に")) {
      continue;
    }

    // Do not count the same content word with "に" appended as evidence.
    //
    // Bad evidence:
    //   得 + に -> 得に
    //
    // Good evidence:
    //   とくに -> 特に
    if (candidate->value == self_adverbial_value) {
      continue;
    }

    if (pos_matcher.IsUniqueNoun(candidate->lid) ||
        pos_matcher.IsUniqueNoun(candidate->rid)) {
      continue;
    }
    return true;
  }

  return false;
}

bool IsRiskyAdverbialVariantValue(absl::string_view value) {
  return value.find("無碍") != absl::string_view::npos ||
         value.find("無礙") != absl::string_view::npos ||
         value.find("彼方") != absl::string_view::npos ||
         value.find("此方") != absl::string_view::npos ||
         value.find("其方") != absl::string_view::npos;
}

bool IsRiskyAdverbialVariantContentNode(
    const dictionary::PosMatcher& pos_matcher,
    const Node& node) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }
  if (node.key.empty() || node.value.empty()) {
    return false;
  }
  if (node.key == node.value) {
    return false;
  }
  if (Util::GetScriptType(node.key) != Util::HIRAGANA) {
    return false;
  }
  if (!Util::ContainsScriptType(node.value, Util::KANJI)) {
    return false;
  }

  const size_t key_chars = Util::CharsLen(node.key);
  if (key_chars < 2 || key_chars > 4) {
    return false;
  }

  if (!IsRiskyAdverbialVariantValue(node.value)) {
    return false;
  }

  if (pos_matcher.IsUniqueNoun(node.lid) ||
      pos_matcher.IsUniqueNoun(node.rid)) {
    return false;
  }

  return true;
}

bool HasSaferSameSpanContentCandidate(
    const dictionary::PosMatcher& pos_matcher,
    const Lattice& lattice,
    const Node& node) {
  for (const Node* candidate : lattice.begin_nodes(node.begin_pos)) {
    if (candidate == &node) {
      continue;
    }
    if (candidate->end_pos != node.end_pos) {
      continue;
    }
    if (candidate->key != node.key) {
      continue;
    }
    if (candidate->value == node.value) {
      continue;
    }
    if (!Util::ContainsScriptType(candidate->value, Util::KANJI)) {
      continue;
    }
    if (IsRiskyAdverbialVariantValue(candidate->value)) {
      continue;
    }
    if (pos_matcher.IsUniqueNoun(candidate->lid) ||
        pos_matcher.IsUniqueNoun(candidate->rid)) {
      continue;
    }
    return true;
  }

  return false;
}

bool IsFullSpanGrammarLikeProperNoun(
    const dictionary::PosMatcher& pos_matcher,
    const Lattice& lattice,
    const Node& node,
    size_t conversion_begin_pos) {
  if (node.node_type != Node::NOR_NODE) {
    return false;
  }
  if (node.begin_pos != conversion_begin_pos ||
      node.end_pos != lattice.key().size()) {
    return false;
  }
  if (!pos_matcher.IsUniqueNoun(node.lid) &&
      !pos_matcher.IsUniqueNoun(node.rid)) {
    return false;
  }
  if (!IsGrammarLikeReading(node.key)) {
    return false;
  }

  // Very short proper nouns should be handled by ordinary cost ranking.
  if (Util::CharsLen(node.key) < 4) {
    return false;
  }

  // Short all-kanji place-like values such as "音根内" / "温根内" may have
  // readings ending with grammar-like suffixes such as "ない", but they are
  // not ordinary inflected phrases.  Do not suppress them here.
  if (IsShortAllKanjiValue(node.value)) {
    return false;
  }

  return true;
}

bool IsTwoHiraganaCharSpan(absl::string_view text) {
  return Util::GetScriptType(text) == Util::HIRAGANA &&
         Util::CharsLen(text) == 2;
}

}  // namespace

ImmutableConverter::ImmutableConverter(const engine::Modules& modules)
    : dictionary_(modules.GetDictionary()),
      suffix_dictionary_(modules.GetSuffixDictionary()),
      user_dictionary_(modules.GetUserDictionary()),
      connector_(modules.GetConnector()),
      segmenter_(modules.GetSegmenter()),
      pos_matcher_(modules.GetPosMatcher()),
      pos_group_(modules.GetPosGroup()),
      suggestion_filter_(modules.GetSuggestionFilter()),
      first_name_id_(pos_matcher_.GetFirstNameId()),
      last_name_id_(pos_matcher_.GetLastNameId()),
      number_id_(pos_matcher_.GetNumberId()),
      unknown_id_(pos_matcher_.GetUnknownId()),
      last_to_first_name_transition_cost_(
          connector_.GetTransitionCost(last_name_id_, first_name_id_)) {}

void ImmutableConverter::InsertDummyCandidates(Segment* segment,
                                               size_t expand_size) const {
  const Candidate* top_candidate =
      segment->candidates_size() == 0 ? nullptr : segment->mutable_candidate(0);
  const Candidate* last_candidate =
      segment->candidates_size() == 0
          ? nullptr
          : segment->mutable_candidate(segment->candidates_size() - 1);

  // Insert a dummy candidate whose content_value is katakana.
  // If functional_key() is empty, no need to make a dummy candidate.
  if (segment->candidates_size() > 0 &&
      segment->candidates_size() < expand_size &&
      !segment->candidate(0).functional_key().empty() &&
      Util::GetScriptType(segment->candidate(0).content_key) ==
          Util::HIRAGANA) {
    // Use last_candidate as a reference of cost.
    // Use top_candidate as a refarence of lid/rid and key/value.
    DCHECK(top_candidate);
    DCHECK(last_candidate);
    Candidate* new_candidate = segment->add_candidate();
    DCHECK(new_candidate);

    *new_candidate = *top_candidate;
    new_candidate->content_value =
        japanese_util::HiraganaToKatakana(segment->candidate(0).content_key);
    new_candidate->value.clear();
    absl::StrAppend(&new_candidate->value, new_candidate->content_value,
                    top_candidate->functional_value());
    new_candidate->cost = last_candidate->cost + 1;
    new_candidate->wcost = last_candidate->wcost + 1;
    new_candidate->structure_cost = last_candidate->structure_cost + 1;
    new_candidate->attributes = 0;
    // We cannot copy inner_segment_boundary; see b/8109381.
    new_candidate->inner_segment_boundary.clear();
    last_candidate = new_candidate;
  }

  // Insert a dummy hiragana candidate.
  if (segment->candidates_size() == 0 ||
      (segment->candidates_size() < expand_size &&
       Util::GetScriptType(segment->key()) == Util::HIRAGANA)) {
    Candidate* new_candidate = segment->add_candidate();
    DCHECK(new_candidate);

    if (last_candidate != nullptr) {
      *new_candidate = *last_candidate;
      // We cannot copy inner_segment_boundary; see b/8109381.
      new_candidate->inner_segment_boundary.clear();
    }
    new_candidate->key = segment->key();
    new_candidate->value = segment->key();
    new_candidate->content_key = segment->key();
    new_candidate->content_value = segment->key();
    if (last_candidate != nullptr) {
      new_candidate->cost = last_candidate->cost + 1;
      new_candidate->wcost = last_candidate->wcost + 1;
      new_candidate->structure_cost = last_candidate->structure_cost + 1;
    }
    new_candidate->attributes = 0;
    last_candidate = new_candidate;
    // One character hiragana/katakana will cause side effect.
    // Type "し" and choose "シ". After that, "しました" will become "シました".
    if (Util::CharsLen(new_candidate->key) <= 1) {
      new_candidate->attributes |= Attribute::CONTEXT_SENSITIVE;
    }
  }

  // Insert a dummy katakana candidate.
  std::string katakana_value =
      japanese_util::HiraganaToKatakana(segment->key());
  if (segment->candidates_size() > 0 &&
      segment->candidates_size() < expand_size &&
      Util::GetScriptType(katakana_value) == Util::KATAKANA) {
    Candidate* new_candidate = segment->add_candidate();
    DCHECK(new_candidate);
    DCHECK(last_candidate);
    new_candidate->key = segment->key();
    new_candidate->value = katakana_value;
    new_candidate->content_key = segment->key();
    new_candidate->content_value = katakana_value;
    new_candidate->cost = last_candidate->cost + 1;
    new_candidate->wcost = last_candidate->wcost + 1;
    new_candidate->structure_cost = last_candidate->structure_cost + 1;
    new_candidate->lid = last_candidate->lid;
    new_candidate->rid = last_candidate->rid;
    if (Util::CharsLen(new_candidate->key) <= 1) {
      new_candidate->attributes |= Attribute::CONTEXT_SENSITIVE;
    }
  }

  DCHECK_GT(segment->candidates_size(), 0);
}

void ImmutableConverter::ApplyResegmentRules(size_t pos,
                                             Lattice* lattice) const {
  if (ResegmentArabicNumberAndSuffix(pos, lattice)) {
    MOZC_VLOG(1) << "ResegmentArabicNumberAndSuffix returned true";
    return;
  }

  if (ResegmentPrefixAndArabicNumber(pos, lattice)) {
    MOZC_VLOG(1) << "ResegmentArabicNumberAndSuffix returned true";
    return;
  }

  if (ResegmentPersonalName(pos, lattice)) {
    MOZC_VLOG(1) << "ResegmentPersonalName returned true";
    return;
  }
}

// Currently, only arabic_number + suffix patterns are resegmented
// TODO(taku): consider kanji number into consideration
bool ImmutableConverter::ResegmentArabicNumberAndSuffix(
    size_t pos, Lattice* lattice) const {
  ScopedLatticeNodeInserter inserter(lattice);

  for (const Node* compound_node : lattice->begin_nodes(pos)) {
    if (!compound_node->value.empty() && !compound_node->key.empty() &&
        pos_matcher_.IsNumber(compound_node->lid) &&
        !pos_matcher_.IsNumber(compound_node->rid) &&
        IsNumber(compound_node->value.front()) &&
        IsNumber(compound_node->key.front())) {
      auto [number_value, suffix_value] =
          DecomposeNumberAndSuffix(compound_node->value);
      auto [number_key, suffix_key] =
          DecomposeNumberAndSuffix(compound_node->key);

      if (suffix_value.empty() || suffix_key.empty()) {
        continue;
      }

      // not compatible
      if (number_value != number_key) {
        LOG(WARNING) << "Incompatible key/value number pair";
        continue;
      }

      // do -1 so that resegmented nodes are boosted
      // over compound node.
      const int32_t wcost = std::max(compound_node->wcost / 2 - 1, 0);

      Node* absl_nonnull number_node = lattice->NewNode();
      number_node->key = number_key;
      number_node->value = number_value;
      number_node->lid = compound_node->lid;
      number_node->rid = 0;  // 0 to 0 transition cost is 0
      number_node->wcost = wcost;
      number_node->node_type = Node::NOR_NODE;

      // insert number into the lattice
      inserter.Insert(pos, number_node);

      Node* absl_nonnull suffix_node = lattice->NewNode();
      suffix_node->key = suffix_key;
      suffix_node->value = suffix_value;
      suffix_node->lid = 0;
      suffix_node->rid = compound_node->rid;
      suffix_node->wcost = wcost;
      suffix_node->node_type = Node::NOR_NODE;

      suffix_node->constrained_prev = number_node;

      // insert suffix into the lattice
      inserter.Insert(pos + number_node->key.size(), suffix_node);
      MOZC_VLOG(1) << "Resegmented: " << compound_node->value << " "
                   << number_node->value << " " << suffix_node->value;
    }
  }

  return inserter.IsInserted();
}

bool ImmutableConverter::ResegmentPrefixAndArabicNumber(
    size_t pos, Lattice* lattice) const {
  ScopedLatticeNodeInserter inserter(lattice);

  for (const Node* compound_node : lattice->begin_nodes(pos)) {
    // Unlike ResegmentArabicNumberAndSuffix, we don't
    // check POS as words ending with Arabic numbers are pretty rare.
    if (compound_node->value.size() > 1 && compound_node->key.size() > 1 &&
        !IsNumber(compound_node->value.front()) &&
        !IsNumber(compound_node->key.front()) &&
        IsNumber(compound_node->value.back()) &&
        IsNumber(compound_node->key.back())) {
      auto [prefix_value, number_value] =
          DecomposePrefixAndNumber(compound_node->value);
      auto [prefix_key, number_key] =
          DecomposePrefixAndNumber(compound_node->key);

      if (prefix_value.empty() || prefix_key.empty()) {
        continue;
      }

      // not compatible
      if (number_value != number_key) {
        LOG(WARNING) << "Incompatible key/value number pair";
        continue;
      }

      // do -1 so that resegmented nodes are boosted
      // over compound node.
      const int32_t wcost = std::max(compound_node->wcost / 2 - 1, 0);

      Node* absl_nonnull prefix_node = lattice->NewNode();
      prefix_node->key = prefix_key;
      prefix_node->value = prefix_value;
      prefix_node->lid = compound_node->lid;
      prefix_node->rid = 0;  // 0 to 0 transition cost is 0
      prefix_node->wcost = wcost;
      prefix_node->node_type = Node::NOR_NODE;

      // insert number into the lattice
      inserter.Insert(pos, prefix_node);

      Node* absl_nonnull number_node = lattice->NewNode();
      number_node->key = number_key;
      number_node->value = number_value;
      number_node->lid = 0;
      number_node->rid = compound_node->rid;
      number_node->wcost = wcost;
      number_node->node_type = Node::NOR_NODE;

      number_node->constrained_prev = prefix_node;

      // insert number into the lattice
      inserter.Insert(pos + prefix_node->key.size(), number_node);
      MOZC_VLOG(1) << "Resegmented: " << compound_node->value << " "
                   << prefix_node->value << " " << number_node->value;
    }
  }

  return inserter.IsInserted();
}

bool ImmutableConverter::ResegmentPersonalName(size_t pos,
                                               Lattice* lattice) const {
  ScopedLatticeNodeInserter inserter(lattice);

  // find a combination of last_name and first_name, e.g. "田中麗奈".
  for (const Node* compound_node : lattice->begin_nodes(pos)) {
    // left word is last name and right word is first name
    if (compound_node->lid != last_name_id_ ||
        compound_node->rid != first_name_id_) {
      continue;
    }

    const size_t len = Util::CharsLen(compound_node->value);

    // Don't resegment one-word last_name/first_name like 林健,
    // as it would deliver side effect.
    if (len <= 2) {
      continue;
    }

    // Don't resegment if the value is katakana
    if (Util::GetScriptType(compound_node->value) == Util::KATAKANA) {
      continue;
    }

    // Do constrained Viterbi search inside the compound "田中麗奈".
    // Constraints:
    // 1. Concats of last_name and first_name should be "田中麗奈"
    // 2. consisting of two words (last_name and first_name)
    // 3. Segment-boundary exist between the two words.
    // 4.a Either (a) POS of lnode is last_name or (b) POS of rnode is fist_name
    //     (len >= 4)
    // 4.b Both (a) POS of lnode is last_name and (b) POS of rnode is fist_name
    //     (len == 3)
    const Node* best_last_name_node = nullptr;
    const Node* best_first_name_node = nullptr;
    int best_cost = 0x7FFFFFFF;
    for (const Node* lnode : lattice->begin_nodes(pos)) {
      // lnode(last_name) is a prefix of compound, Constraint 1.
      if (compound_node->value.size() > lnode->value.size() &&
          compound_node->key.size() > lnode->key.size() &&
          compound_node->value.starts_with(lnode->value)) {
        // rnode(first_name) is a suffix of compound, Constraint 1.
        for (const Node* rnode :
             lattice->begin_nodes(pos + lnode->key.size())) {
          if ((lnode->value.size() + rnode->value.size()) ==
                  compound_node->value.size() &&
              (lnode->value + rnode->value) == compound_node->value &&
              segmenter_.IsBoundary(*lnode, *rnode, false)) {  // Constraint 3.
            const int32_t cost = lnode->wcost + GetCost(lnode, rnode);
            if (cost < best_cost) {  // choose the smallest ones
              best_last_name_node = lnode;
              best_first_name_node = rnode;
              best_cost = cost;
            }
          }
        }
      }
    }

    // No valid first/last names are found
    if (best_first_name_node == nullptr || best_last_name_node == nullptr) {
      continue;
    }

    // Constraint 4.a
    if (len >= 4 && (best_last_name_node->lid != last_name_id_ &&
                     best_first_name_node->rid != first_name_id_)) {
      continue;
    }

    // Constraint 4.b
    if (len == 3 && (best_last_name_node->lid != last_name_id_ ||
                     best_first_name_node->rid != first_name_id_)) {
      continue;
    }

    // Insert LastName and FirstName as independent nodes.
    // Duplications will be removed in nbest enumerations.
    // word costs are calculated from compound node by assuming that
    // transition cost is 0.
    //
    // last_name_cost + transition_cost + first_name_cost == compound_cost
    // last_name_cost == first_name_cost
    // i.e.,
    // last_name_cost = first_name_cost =
    // (compound_cost - transition_cost) / 2;
    // do -1 so that resegmented nodes are boosted over compound node.
    const int32_t wcost = std::max(
        (compound_node->wcost - last_to_first_name_transition_cost_) / 2 - 1,
        0);

    Node* absl_nonnull last_name_node = lattice->NewNode();
    last_name_node->key = best_last_name_node->key;
    last_name_node->value = best_last_name_node->value;
    last_name_node->lid = compound_node->lid;
    last_name_node->rid = last_name_id_;
    last_name_node->wcost = wcost;
    last_name_node->node_type = Node::NOR_NODE;

    // insert last_name into the lattice
    inserter.Insert(pos, last_name_node);

    Node* absl_nonnull first_name_node = lattice->NewNode();
    first_name_node->key = best_first_name_node->key;
    first_name_node->value = best_first_name_node->value;
    first_name_node->lid = first_name_id_;
    first_name_node->rid = compound_node->rid;
    first_name_node->wcost = wcost;
    first_name_node->node_type = Node::NOR_NODE;

    first_name_node->constrained_prev = last_name_node;

    // insert first_name into the lattice
    inserter.Insert(pos + last_name_node->key.size(), first_name_node);

    MOZC_VLOG(2) << "Resegmented: " << compound_node->value << " "
                 << last_name_node->value << " " << first_name_node->value;
  }

  return inserter.IsInserted();
}

std::vector<Node*> ImmutableConverter::Lookup(int begin_pos,
                                              const ConversionOptions& options,
                                              bool is_reverse,
                                              Lattice* lattice) const {
  absl::string_view key = lattice->key();
  const absl::string_view key_substr =
      key.substr(std::min<int>(begin_pos, key.size()));

  BaseNodeListBuilder builder(lattice->node_allocator(), kMaxNodesSize);
  if (is_reverse) {
    dictionary_.LookupReverse(key_substr, options, &builder);
  } else {
    ConversionOptions lookup_options = options;
    // The dictionary receives only a suffix: check the previous byte in the
    // complete lattice key. Never interpret a substring of an ASCII-alphanumeric
    // identifier (such as ID1000000 or 1231000000) as a postal code.
    if (begin_pos > 0 && begin_pos <= static_cast<int>(key.size())) {
      const char previous = key[begin_pos - 1];
      if ((previous >= '0' && previous <= '9') ||
          (previous >= 'A' && previous <= 'Z') ||
          (previous >= 'a' && previous <= 'z')) {
        lookup_options.enable_hyphenless_zipcode_alias = false;
      }
    }
    dictionary_.LookupPrefix(key_substr, lookup_options, &builder);
  }
  AddCharacterTypeBasedNodes(key_substr, lattice, &builder);

  return builder.result();
}

void ImmutableConverter::AddCharacterTypeBasedNodes(
    absl::string_view key_substr, Lattice* lattice,
    BaseNodeListBuilder* builder) const {
  const Utf8AsChars32 utf8_as_chars32(key_substr);
  Utf8AsChars32::const_iterator it = utf8_as_chars32.begin();
  DCHECK_NE(it, utf8_as_chars32.end());
  const char32_t codepoint = it.char32();

  const Util::ScriptType first_script_type = Util::GetScriptType(codepoint);
  const Util::FormType first_form_type = Util::GetFormType(codepoint);

  // Add 1 character node. It can be either UnknownId or NumberId.
  {
    Node* absl_nonnull new_node = lattice->NewNode();
    if (first_script_type == Util::NUMBER) {
      new_node->lid = number_id_;
      new_node->rid = number_id_;
    } else {
      new_node->lid = unknown_id_;
      new_node->rid = unknown_id_;
    }

    new_node->wcost = kMaxCost;
    new_node->value.assign(it.view());
    new_node->key.assign(it.view());
    new_node->node_type = Node::NOR_NODE;
    builder->AppendToResult(new_node);

    if (first_script_type == Util::NUMBER) {
      new_node->wcost = kDefaultNumberCost;
      return;
    }

    if (first_script_type != Util::ALPHABET &&
        first_script_type != Util::KATAKANA) {
      return;
    }
  }  // scope out |new_node|

  // group by same char type
  int num_char = 1;
  DCHECK_NE(it, utf8_as_chars32.end());
  for (++it; it != utf8_as_chars32.end(); ++it, ++num_char) {
    const char32_t next_codepoint = it.char32();
    if (first_script_type != Util::GetScriptType(next_codepoint) ||
        first_form_type != Util::GetFormType(next_codepoint)) {
      break;
    }
  }

  if (num_char > 1) {
    Node* absl_nonnull new_node = lattice->NewNode();
    if (first_script_type == Util::NUMBER) {
      new_node->lid = number_id_;
      new_node->rid = number_id_;
    } else {
      new_node->lid = unknown_id_;
      new_node->rid = unknown_id_;
    }
    new_node->wcost = kMaxCost / 2;
    const absl::string_view key_substr_up_to_it =
        key_substr.substr(0, it.to_address() - key_substr.data());
    new_node->value.assign(key_substr_up_to_it);
    new_node->key.assign(key_substr_up_to_it);
    new_node->node_type = Node::NOR_NODE;
    builder->AppendToResult(new_node);
  }
}

namespace {

// Reasonably big cost. Cannot use INT_MAX because a new cost will be
// calculated based on kVeryBigCost.
constexpr int kVeryBigCost = (INT_MAX >> 2);

// At a given position unconstrained right nodes with the same left ID
// have the same incoming costs, including any particle-omission bonus. Keep
// one previously evaluated node per slot for this Viterbi pass. Collisions
// only cause a new search. Do not reuse across passes that change constraints.
using IncomingPaths = std::array<const Node*, 32>;

// Runs viterbi algorithm at position |pos|.
// |right_boundary| is the boundary of the current segment.
template <typename TConnector>
inline void ViterbiInternal(TConnector& conn, size_t pos, size_t right_boundary,
                            Lattice* lattice, IncomingPaths& incoming) {
  for (Node* rnode : lattice->begin_nodes(pos)) {
    if (rnode->end_pos > right_boundary) {
      // Invalid rnode.
      rnode->prev = nullptr;
      continue;
    }

    if (rnode->constrained_prev != nullptr) {
      // Constrained node.
      if (rnode->constrained_prev->prev == nullptr) {
        rnode->prev = nullptr;
      } else {
        conn.ResetCacheIfNecessary(rnode->lid);
        rnode->prev = rnode->constrained_prev;
        rnode->cost = rnode->prev->cost + rnode->wcost +
                      conn.GetTransitionCost(rnode->prev->rid, rnode->lid);
      }
      continue;
    }

    const Node*& same = incoming[rnode->lid % incoming.size()];
    if (same && same->begin_pos == pos && same->lid == rnode->lid) {
      rnode->prev = same->prev;
      rnode->cost = same->cost - same->wcost + rnode->wcost;
      continue;
    }
    same = rnode;
    conn.ResetCacheIfNecessary(rnode->lid);

    // Find a valid node which connects to the rnode with minimum cost.
    int best_cost = kVeryBigCost;
    Node* best_node = nullptr;
    for (Node* lnode : lattice->end_nodes(pos)) {
      if (lnode->prev == nullptr) {
        // Invalid lnode.
        continue;
      }

      int cost = lnode->cost + conn.GetTransitionCost(lnode->rid, rnode->lid);
      if (cost < best_cost) {
        best_cost = cost;
        best_node = lnode;
      }
    }

    rnode->prev = best_node;
    rnode->cost = best_cost + rnode->wcost;
  }
}

}  // namespace

bool ImmutableConverter::Viterbi(const ConversionOptions& options,
                                 const Segments& segments,
                                 Lattice* lattice) const {
  absl::string_view key = lattice->key();

  // Process BOS.
  {
    Node* absl_nonnull bos_node = lattice->bos_node();

    const size_t right_boundary = segments.segment(0).key().size();
    for (Node* rnode : lattice->begin_nodes(0)) {
      if (rnode->end_pos > right_boundary) {
        // Invalid rnode.
        continue;
      }

      // Only the prototype's prefix search (FixPathForSurfacePrefix) puts a
      // constraint here, to disable the node.
      if (rnode->constrained_prev != nullptr) {
        rnode->prev = nullptr;
        continue;
      }

      rnode->prev = bos_node;
      rnode->cost = bos_node->cost +
                    connector_.GetTransitionCost(bos_node->rid, rnode->lid) +
                    rnode->wcost;
    }
  }

  size_t left_boundary = 0;

  auto run_viterbi_loop = [&](auto& conn) {
    IncomingPaths incoming{};
    // Specialization for the first segment.
    // Don't run on the left boundary (the connection with BOS node),
    // because it is already run above.
    {
      const size_t right_boundary =
          left_boundary + segments.segment(0).key().size();
      for (size_t pos = left_boundary + 1; pos < right_boundary; ++pos) {
        ViterbiInternal(conn, pos, right_boundary, lattice, incoming);
      }
      left_boundary = right_boundary;
    }
    // The condition to break is in the loop.
    for (const Segment& segment : segments.all().drop(1)) {
      // Run Viterbi for each position the segment.
      const size_t right_boundary = left_boundary + segment.key().size();
      for (size_t pos = left_boundary; pos < right_boundary; ++pos) {
        ViterbiInternal(conn, pos, right_boundary, lattice, incoming);
      }
      left_boundary = right_boundary;
    }
  };

  if (options.particle_omission_transition_cost_bonus == 0) {
    CachingConnector<false> conn(connector_, 0, pos_matcher_);
    run_viterbi_loop(conn);
  } else {
    CachingConnector<true> conn(connector_,
                                options.particle_omission_transition_cost_bonus,
                                pos_matcher_);
    run_viterbi_loop(conn);
  }

  // Process EOS.
  {
    Node* absl_nonnull eos_node = lattice->eos_node();

    // Ensure only one eos node.
    DCHECK(eos_node);

    // No constrained prev.
    DCHECK(eos_node->constrained_prev == nullptr);

    left_boundary = key.size() - segments.all().back().key().size();
    // Find a valid node which connects to the rnode with minimum cost.
    int best_cost = kVeryBigCost;
    Node* best_node = nullptr;
    for (Node* lnode : lattice->end_nodes(key.size())) {
      if (lnode->prev == nullptr) {
        // Invalid lnode.
        continue;
      }

      int cost =
          lnode->cost + connector_.GetTransitionCost(lnode->rid, eos_node->lid);
      if (cost < best_cost) {
        best_cost = cost;
        best_node = lnode;
      }
    }

    eos_node->prev = best_node;
    eos_node->cost = best_cost + eos_node->wcost;
  }

  // Traverse the node from end to begin.
  Node* absl_nonnull node = lattice->eos_node();
  Node* prev = nullptr;
  while (node->prev != nullptr) {
    prev = node->prev;
    prev->next = node;
    node = prev;
  }

  if (lattice->bos_node() != prev) {
    LOG(WARNING) << "cannot make lattice";
    return false;
  }

  return true;
}

namespace {

// How many bytes of `prefix` a path matches after `value`, given `matched`
// before it; the whole prefix once it is passed. -1 when `value` departs
// from it.
int AdvanceSurfacePrefix(absl::string_view prefix, int matched,
                         absl::string_view value) {
  const int size = static_cast<int>(prefix.size());
  if (matched == size) {
    return size;
  }
  const absl::string_view rest = prefix.substr(matched);
  if (rest.starts_with(value)) {
    return matched + static_cast<int>(value.size());
  }
  if (value.starts_with(rest)) {
    return size;
  }
  return -1;
}

struct SurfacePrefixState {
  int matched = 0;
  // The numerals read so far of a number the prefix writes in Arabic digits
  // from `matched` on, while more number nodes may follow as part of it.
  std::string number;
  int cost = 0;
  const Node* prev = nullptr;
  int prev_matched = 0;
  std::string prev_number;
};

// Zenz may spell a dictionary compound as several unrelated words with
// the same reading (下位互換性 -> 介護|完成). Compare just that span, with
// the proposed neighbours on both sides, not the costs of two sentences.
using PrefixPath = absl::Span<const std::pair<const Node*, int>>;

bool IsKatakanaNounReading(const Node& kana,
                           const dictionary::PosMatcher& pos) {
  return pos.IsGeneralNoun(kana.lid) && kana.rid == kana.lid &&
         Util::GetScriptType(kana.value) == Util::KATAKANA &&
         japanese_util::HiraganaToKatakana(kana.key) == kana.value;
}

// A single kana can be an intermediate step to an unrelated name. Only
// compare when the rest of the original construction is still present.
bool ReplacesKanjiWithKana(const Node& word, PrefixPath parts,
                           PrefixPath following,
                           const dictionary::PosMatcher& pos) {
  const Node& kana = *parts.front().first;
  if (parts.size() > 2 || Util::CharsLen(kana.value) != 1 ||
      !IsKatakanaNounReading(kana, pos) ||
      ((word.attributes | kana.attributes) &
       (Node::SPELLING_CORRECTION | Node::KEY_EXPANDED)) ||
      Util::GetScriptType(word.value) != Util::KANJI) {
    return false;
  }
  if (parts.size() == 2 && pos.IsNounPrefix(word.lid)) {
    const Node& stem = *parts.back().first;
    return pos.IsContentNoun(stem.lid) && stem.rid == word.rid &&
           word.key == absl::StrCat(kana.key, stem.key) &&
           Util::Utf8SubString(word.value, 1) == stem.value;
  }
  // Preserve a sentence-initial noun followed by a particle and a
  // predicate. Leave standalone names and lists of notes alone.
  return parts.size() == 1 && word.begin_pos == 0 && word.key == kana.key &&
         word.lid == kana.lid && word.rid == kana.rid &&
         Util::CharsLen(word.value) == 1 && following.size() >= 2 &&
         pos.IsAcceptableParticleAtBeginOfSegment(following[0].first->lid) &&
         (pos.IsAdverb(following[1].first->lid) ||
          pos.IsContentWordWithConjugation(following[1].first->lid));
}

bool ReplacesPreferredWord(const Node& word, PrefixPath path, const Node* eos,
                           const dictionary::PosMatcher& pos,
                           const Connector& connector,
                           absl::string_view numerals) {
  if (word.node_type != Node::NOR_NODE ||
      (word.attributes & Node::USER_DICTIONARY) ||
      (!pos.IsContentNoun(word.lid) && !pos.IsNounPrefix(word.lid)) ||
      word.constrained_prev != nullptr) {
    return false;
  }
  size_t first = 0;
  while (first < path.size() && path[first].first->begin_pos < word.begin_pos) {
    ++first;
  }
  size_t end = first;
  while (end < path.size() && path[end].first->end_pos <= word.end_pos) {
    ++end;
  }
  if (end == first || path[first].first->begin_pos != word.begin_pos ||
      path[end - 1].first->end_pos != word.end_pos) {
    return false;
  }
  const PrefixPath parts = path.subspan(first, end - first);
  const Node* left = first == 0 ? word.prev : path[first - 1].first;
  const Node* right = end == path.size() ? eos : path[end].first;
  if (right->constrained_prev != nullptr) return false;

  const bool kana = ReplacesKanjiWithKana(word, parts, path.subspan(end), pos);
  if (!kana && (parts.size() < 2 || !pos.IsContentNoun(word.lid))) {
    return false;
  }
  // Keep numeric formatting and counters independent of lexical compounds
  // such as 一強他弱. The latter must retain the same leading numeral.
  if (!numerals.empty() &&
      (!pos.IsGeneralNoun(word.lid) || word.rid != word.lid ||
       parts.front().first->value != numerals)) {
    return false;
  }

  // A place can be a misread phrase (秋田市 -> 飽きたし). Protect only
  // another spelling of the same place construction, not ordinary prose.
  if (pos.IsGeographicProperNoun(word.lid)) {
    const Node& ending = *parts.back().first;
    if ((!pos.IsGeographicSuffix(word.rid) &&
         !pos.IsGeographicSuffix(ending.rid)) ||
        !word.value.ends_with(ending.value)) {
      return false;
    }
  } else if (!pos.IsContentNoun(word.rid) ||
             Util::GetScriptType(word.value) != Util::KANJI) {
    // A noun with a productive suffix can be reanalysed in context.
    return false;
  }

  std::string spelling;
  int cost = 0;
  const Node* prev = left;
  for (const auto& [part, unused] : parts) {
    if (part->node_type != Node::NOR_NODE ||
        (part->attributes & Node::USER_DICTIONARY) ||
        (!(kana && part == parts.front().first) &&
         Util::GetScriptType(part->value) != Util::KANJI)) {
      return false;
    }
    spelling += part->value;
    cost += connector.GetTransitionCost(prev->rid, part->lid) + part->wcost;
    prev = part;
  }
  cost += connector.GetTransitionCost(prev->rid, right->lid);
  const int original = connector.GetTransitionCost(left->rid, word.lid) +
                       word.wcost +
                       connector.GetTransitionCost(word.rid, right->lid);
  return spelling != word.value && original < cost;
}

// The ranked spelling can differ from the cheapest lattice path. Check the
// text actually under review against the entire reading, including when
// the rewriter has assembled a compound from two separate segments.
bool KeepsDictionarySpelling(const SurfacePrefixConstraint& constraint,
                             absl::string_view key,
                             const ConversionOptions& options,
                             const dictionary::DictionaryInterface& dictionary,
                             const dictionary::PosMatcher& pos) {
  const absl::string_view value = constraint.reviewed_value;
  if (constraint.purpose !=
          SurfacePrefixConstraint::Purpose::kCheckSuggestion ||
      constraint.spelling_check ==
          SurfacePrefixConstraint::SpellingCheck::kWord ||
      value.empty() || value.starts_with(constraint.prefix) ||
      !Util::IsScriptType(key, Util::HIRAGANA)) {
    return false;
  }

  // Allow internal kana only in common nouns, and then only guard against
  // respelling the final kanji in hiragana (e.g. 乾き物 -> 乾きもの).
  const size_t length = Util::CharsLen(value);
  if (length < 2) return false;
  const bool all_kanji = Util::IsScriptType(value, Util::KANJI);
  if (!all_kanji) {
    const absl::string_view stem = Util::Utf8SubString(value, 0, length - 1);
    if (!Util::IsScriptType(Util::Utf8SubString(value, 0, 1), Util::KANJI) ||
        !Util::IsScriptType(value.substr(stem.size()), Util::KANJI) ||
        !Util::IsScriptType(Util::Utf8SubString(value, 1, length - 2),
                            Util::HIRAGANA) ||
        !constraint.prefix.starts_with(stem) ||
        !Util::IsScriptType(
            absl::string_view(constraint.prefix).substr(stem.size()),
            Util::HIRAGANA)) {
      return false;
    }
  }
  bool found = false;
  bool veto = false;
  dictionary::InlineCallback callback;
  callback.OnToken([&](absl::string_view, absl::string_view,
                       const dictionary::Token& token) {
    using enum dictionary::DictionaryInterface::Callback::ResultType;
    if (token.key != key) return TRAVERSE_CONTINUE;
    if (token.value != value || token.attributes != dictionary::Token::NONE ||
        token.lid != token.rid || pos.IsFunctional(token.lid) ||
        pos.IsUniqueNoun(token.lid) || pos.IsNumber(token.lid) ||
        pos.IsKanjiNumber(token.lid) ||
        (!all_kanji && !pos.IsGeneralNoun(token.lid))) {
      veto = true;
      return TRAVERSE_DONE;
    }
    found = true;
    return TRAVERSE_CONTINUE;
  });
  dictionary.LookupExact(key, options, &callback);
  return found && !veto;
}

// A shared reading and connection IDs do not establish a single verb
// when there are competing dictionary entries such as 歌っ and 謳っ.
bool HasCompetingSpelling(const Lattice& lattice, const Node& word) {
  for (const Node* other : lattice.begin_nodes(word.begin_pos)) {
    if (other->end_pos == word.end_pos && other->key == word.key &&
        other->lid == word.lid && other->rid == word.rid &&
        other->value != word.value &&
        Util::ContainsScriptType(other->value, Util::KANJI)) {
      return true;
    }
  }
  return false;
}

// A forced first kana can split a dictionary predicate into an unrelated
// noun and another predicate. Compare the complete paths only when every
// following node is the very same functional word on both paths.
bool SplitsStandalonePredicate(const Node& word, PrefixPath path,
                               const Lattice& lattice,
                               const dictionary::PosMatcher& pos,
                               absl::string_view reviewed) {
  if (path.size() < 2 || word.prev != lattice.bos_node() ||
      !IsPlainDictionaryNode(word) || word.lid != word.rid ||
      !pos.IsContentWordWithConjugation(word.lid) ||
      !Util::ContainsScriptType(word.value, Util::KANJI) ||
      !Util::ContainsScriptType(word.value, Util::HIRAGANA) ||
      !absl::ConsumePrefix(&reviewed, word.value))
    return false;

  const Node& head = *path[0].first;
  const Node& predicate = *path[1].first;
  if (!IsPlainDictionaryNode(head) || !IsKatakanaNounReading(head, pos) ||
      !IsPlainDictionaryNode(predicate) || predicate.lid != word.lid ||
      predicate.rid != word.rid || predicate.end_pos != word.end_pos ||
      word.key != absl::StrCat(head.key, predicate.key) ||
      word.value.ends_with(predicate.value) ||
      HasCompetingSpelling(lattice, word))
    return false;

  const Node* next = word.next;
  for (const auto& [part, unused] : path.subspan(2)) {
    if (part != next || !IsPlainDictionaryNode(*part) ||
        !IsKanaFunctionalNode(pos, *part) || !pos.IsFunctional(part->lid) ||
        !pos.IsFunctional(part->rid) ||
        !absl::ConsumePrefix(&reviewed, part->value))
      return false;
    next = part->next;
  }
  return next == lattice.eos_node() && reviewed.empty();
}

bool IsKanjiHiraganaMix(absl::string_view value) {
  bool kanji = false;
  bool kana = false;
  for (const char32_t c : Utf8AsChars32(value)) {
    const auto script = Util::GetScriptType(c);
    if (script == Util::KANJI) {
      kanji = true;
    } else if (script == Util::HIRAGANA) {
      kana = true;
    } else {
      return false;
    }
  }
  return kanji && kana;
}

// Strip whole proposed words from either end. The only change allowed
// here is a kana/kanji respelling of one noninitial word (身にしみる →
// 身に染みる). The first word can instead be an unrelated homophone.
bool PreservesExpression(absl::string_view text, PrefixPath path) {
  size_t i = 0;
  while (i < path.size() && absl::ConsumePrefix(&text, path[i].first->value))
    ++i;
  if (i == path.size()) return text.empty();
  if (i == 0) return false;
  for (size_t end = path.size(); end > i + 1; --end) {
    if (!absl::ConsumeSuffix(&text, path[end - 1].first->value)) return false;
  }
  const Node& part = *path[i].first;
  if (text.empty() || !Util::IsScriptType(part.key, Util::HIRAGANA))
    return false;
  return (text == part.key &&
          Util::ContainsScriptType(part.value, Util::KANJI)) ||
         (part.value == part.key && Util::IsScriptType(text, Util::KANJI));
}

// A single dictionary entry can lose its meaning when a prefix forces an
// unrelated phrase with the same reading. Compare the entire proposed path,
// including the portion beyond the prefix, against the word under review.
bool SplitsDictionaryExpression(const Node& word, PrefixPath path,
                                absl::string_view reading,
                                const dictionary::PosMatcher& pos,
                                SurfacePrefixConstraint::SpellingCheck check) {
  const auto excluded = [&](uint16_t id) {
    return pos.IsUniqueNoun(id) || pos.IsNumber(id) || pos.IsKanjiNumber(id);
  };
  if (path.size() < 2 || !IsPlainDictionaryNode(word) || word.key != reading ||
      excluded(word.lid) || excluded(word.rid))
    return false;

  const size_t length = Util::CharsLen(word.value);
  if (length < 4) return false;
  const bool compound = Util::IsScriptType(word.value, Util::KANJI);
  if (!compound) {
    // A short expression can also be a literal phrase (気になる / 木になる).
    if (length == 4 && check == SurfacePrefixConstraint::SpellingCheck::kWord)
      return false;
    if (path.size() < 3 || !IsKanjiHiraganaMix(word.value) ||
        PreservesExpression(word.value, path))
      return false;
  }

  absl::flat_hash_set<char32_t> original;
  if (compound) {
    for (char32_t c : Utf8AsChars32(word.value)) original.insert(c);
  }
  bool functional = false;
  bool kana = false;
  for (const auto& [part, unused] : path) {
    if (!IsPlainDictionaryNode(*part) ||
        !absl::ConsumePrefix(&reading, part->key))
      return false;
    if (!compound) {
      functional |= IsKanaFunctionalNode(pos, *part);
      continue;
    }
    for (char32_t c : Utf8AsChars32(part->value)) {
      if (original.contains(c)) return false;
      const auto script = Util::GetScriptType(c);
      kana |= script == Util::HIRAGANA || script == Util::KATAKANA;
    }
  }
  return reading.empty() && (compound ? kana : functional);
}

// The two paths must use the same reading span. A change of boundaries
// (e.g. 痛い to い + たい) can correct the meaning, not just the spelling.
bool IsKanaRespelling(const Node& original, const Node& proposal,
                      const dictionary::PosMatcher& pos) {
  if (original.node_type != Node::NOR_NODE ||
      proposal.node_type != Node::NOR_NODE || original.attributes != 0 ||
      proposal.attributes != 0 || original.begin_pos != proposal.begin_pos ||
      original.end_pos != proposal.end_pos || original.key != proposal.key ||
      proposal.value != proposal.key ||
      !Util::IsScriptType(proposal.value, Util::HIRAGANA)) {
    return false;
  }
  // Functional nouns (dependent nouns and nominal suffixes) can
  // have spelling-specific connection IDs. Exclude particles and auxiliaries.
  const auto nominal = [&](uint16_t id) {
    return pos.IsFunctional(id) && !pos.IsSuffixWord(id);
  };
  if (nominal(original.lid) && nominal(proposal.lid) &&
      original.lid == original.rid && proposal.lid == proposal.rid) {
    return Util::IsScriptType(original.value, Util::KANJI);
  }
  // A conjugated word can include adjacent particles in a single node.
  if (original.lid != proposal.lid || original.rid != proposal.rid ||
      !(pos.IsContentWordWithConjugation(original.lid) ||
        (pos.IsFunctional(original.lid) && pos.IsFunctional(original.rid)))) {
    return false;
  }
  return IsKanjiHiraganaMix(original.value);
}

// Only the node completing the proposed prefix can veto this edit.
// Match earlier words against the text actually checked by Zenz, since
// accepted corrections need not follow the cheapest path in the lattice.
bool KeepsWordSpelling(const SurfacePrefixConstraint& constraint,
                       const Lattice& lattice,
                       const dictionary::PosMatcher& pos, PrefixPath path,
                       int prefix_size) {
  if (constraint.purpose !=
          SurfacePrefixConstraint::Purpose::kCheckSuggestion ||
      constraint.spelling_check ==
          SurfacePrefixConstraint::SpellingCheck::kWholeReading) {
    return false;
  }
  absl::string_view source = constraint.reviewed_value;
  for (const auto& [candidate, end] : path) {
    if (end != prefix_size) {
      if (!absl::ConsumePrefix(&source, candidate->value)) return false;
      continue;
    }
    const Node* original = lattice.eos_node()->prev;
    while (original && original->begin_pos > candidate->begin_pos) {
      original = original->prev;
    }
    return original && source.starts_with(original->value) &&
           IsKanaRespelling(*original, *candidate, pos) &&
           !HasCompetingSpelling(lattice, *original);
  }
  return false;
}

bool HasAsciiDigit(absl::string_view value) {
  const std::string half = japanese_util::FullWidthAsciiToHalfWidthAscii(value);
  return absl::c_any_of(half, [](char c) { return '0' <= c && c <= '9'; });
}

constexpr size_t kMaxNumberRunChars = 16;

bool IsAsciiDigit(char c) { return '0' <= c && c <= '9'; }

}  // namespace

SurfacePrefixOutcome ImmutableConverter::FixPathForSurfacePrefix(
    const SurfacePrefixConstraint& constraint, size_t history_key_size,
    Lattice* lattice) const {
  // Full and half width ASCII count as the same: the rewriters set the width
  // afterwards.
  const std::string prefix =
      japanese_util::FullWidthAsciiToHalfWidthAscii(constraint.prefix);
  const size_t key_size = lattice->key().size();
  const int prefix_size = static_cast<int>(prefix.size());
  const Node* bos_node = lattice->bos_node();
  // Arabic digits in the prefix are a number written as NumberRewriter
  // writes it, while the lattice has it in numerals (三, 千|九百九十|一):
  // a run of digits matches a run of number nodes whose numerals
  // NumberUtil reads as those digits (or as digits that start with them at
  // the end of the prefix), followed by what comes after the numerals in the
  // last node. NumberRewriter then gives the Arabic form as a candidate.
  auto number_parts = [&](const Node* node, absl::string_view* numerals,
                          absl::string_view* suffix) {
    std::string kanji, arabic, rest;
    if (!NumberUtil::NormalizeNumbersWithSuffix(node->value, false, &kanji,
                                                &arabic, &rest) ||
        arabic.empty()) {
      return false;
    }
    if (!pos_matcher_.IsNumber(node->lid) &&
        !pos_matcher_.IsKanjiNumber(node->lid) &&
        rest.size() == node->value.size()) {
      return false;
    }
    const size_t numeral_size = node->value.size() - rest.size();
    *numerals = absl::string_view(node->value).substr(0, numeral_size);
    *suffix = absl::string_view(node->value).substr(numeral_size);
    return true;
  };
  auto digits_at = [&](int matched) {
    int end = matched;
    while (end < prefix_size && IsAsciiDigit(prefix[end])) ++end;
    return end;
  };
  // Where the digits from `matched` end if `numerals` read as them; -1 if not.
  auto read_digits = [&](int matched, absl::string_view numerals) {
    const int end = digits_at(matched);
    std::string kanji, arabic;
    if (end == matched ||
        !NumberUtil::NormalizeNumbers(numerals, false, &kanji, &arabic)) {
      return -1;
    }
    const absl::string_view digits =
        absl::string_view(prefix).substr(matched, end - matched);
    if (end == prefix_size ? !absl::string_view(arabic).starts_with(digits)
                           : arabic != digits) {
      return -1;
    }
    return end;
  };
  // A forward search over (node, bytes of the prefix matched at its end):
  // the least cost of reaching the node with that much matched.
  std::unordered_map<const Node*, std::vector<SurfacePrefixState>> states;
  auto relax = [&](const Node* node, const SurfacePrefixState& state) {
    std::vector<SurfacePrefixState>& list = states[node];
    for (SurfacePrefixState& s : list) {
      if (s.matched == state.matched && s.number == state.number) {
        if (state.cost < s.cost) s = state;
        return;
      }
    }
    list.push_back(state);
  };
  // All right nodes at this position share the same reachable predecessors.
  // Keep pointers to the mapped vectors, not iterators: relax may rehash
  // states, but only appends to right nodes at this position.
  struct Predecessor {
    const Node* node;
    const std::vector<SurfacePrefixState>* paths;  // null for BOS/history
  };
  std::vector<Predecessor> reachable;
  struct Incoming {
    const Predecessor* from = nullptr;
    int transition = 0;
  };
  std::unordered_map<uint16_t, Incoming> best_by_lid;
  for (size_t pos = history_key_size; pos < key_size; ++pos) {
    if (lattice->begin_nodes(pos).empty()) continue;
    best_by_lid.clear();  // Entries point into reachable at this position.
    reachable.clear();
    for (const Node* lnode : lattice->end_nodes(pos)) {
      if (pos == history_key_size) {
        if (lnode == bos_node || lnode->prev != nullptr) {
          reachable.push_back({lnode, nullptr});
        }
      } else if (const auto it = states.find(lnode); it != states.end()) {
        reachable.push_back({lnode, &it->second});
      }
    }
    if (reachable.empty()) continue;
    // With a single common matching state, every predecessor permits the
    // same next states. Only the incoming cost varies, and the word cost
    // is independent of the predecessor. BOS/history all start at zero
    // matched bytes with no pending number.
    const bool shared = reachable.size() > 1 &&
                        (pos == history_key_size ||
                         absl::c_all_of(reachable, [&](const Predecessor& p) {
                           const auto& first = reachable.front().paths->front();
                           return p.paths->size() == 1 &&
                                  p.paths->front().matched == first.matched &&
                                  p.paths->front().number == first.number;
                         }));
    for (const Node* rnode : lattice->begin_nodes(pos)) {
      if (rnode->prev == nullptr) {
        continue;  // Not reachable in Viterbi.
      }
      absl::Span<const Predecessor> incoming = reachable;
      const Incoming* cached = nullptr;
      if (shared && rnode->constrained_prev == nullptr) {
        auto& best = best_by_lid[rnode->lid];
        if (best.from == nullptr) {
          int minimum = INT_MAX;
          // Keep the first predecessor on ties, just like relax.
          for (const auto& p : reachable) {
            const int base = p.paths ? p.paths->front().cost : p.node->cost;
            const int transition =
                connector_.GetTransitionCost(p.node->rid, rnode->lid);
            const int cost = base + transition;
            if (cost < minimum || best.from == nullptr) {
              minimum = cost;
              best = {&p, transition};
            }
          }
        }
        incoming = {best.from, 1};
        cached = &best;
      }
      std::optional<std::string> value;
      std::optional<bool> is_number;
      absl::string_view numerals;
      bool arabic_node = false;
      std::string suffix;
      for (const auto& [lnode, paths] : incoming) {
        if (rnode->constrained_prev != nullptr &&
            rnode->constrained_prev != lnode) {
          continue;
        }
        const int transition =
            (cached ? cached->transition
                    : connector_.GetTransitionCost(lnode->rid, rnode->lid)) +
            rnode->wcost;
        auto step = [&](const SurfacePrefixState& s, int base_cost) {
          const int cost = base_cost + transition;
          auto add = [&](int next, std::string number) {
            relax(rnode, {next, std::move(number), cost, lnode, s.matched,
                          s.number});
          };
          if (s.number.empty()) {
            // After the prefix, only the path cost matters.
            if (s.matched == prefix_size) {
              add(prefix_size, "");
              return;
            }
            if (!value) {
              value =
                  japanese_util::FullWidthAsciiToHalfWidthAscii(rnode->value);
            }
            const int next = AdvanceSurfacePrefix(prefix, s.matched, *value);
            if (next >= 0) add(next, "");
          }
          if (s.matched == prefix_size || !IsAsciiDigit(prefix[s.matched])) {
            return;
          }
          // Only a path facing a digit needs the numeric interpretation.
          // Share even an unsuccessful parse across paths to this node.
          if (!is_number.has_value()) {
            absl::string_view rest;
            is_number = number_parts(rnode, &numerals, &rest);
            if (*is_number) {
              arabic_node = HasAsciiDigit(numerals);
              suffix = japanese_util::FullWidthAsciiToHalfWidthAscii(rest);
            }
          }
          if (!*is_number) return;
          // As a number in Arabic digits. A node already in Arabic digits
          // is a number on its own, never part of a longer one.
          if (arabic_node && !s.number.empty()) return;
          const std::string run = absl::StrCat(s.number, numerals);
          if (Util::CharsLen(run) > kMaxNumberRunChars) return;
          const int end = read_digits(s.matched, run);
          if (end >= 0) {
            if (end == prefix_size) {
              add(prefix_size, "");
            } else if (suffix.empty()) {
              add(end, "");
            } else {
              const int next = AdvanceSurfacePrefix(prefix, end, suffix);
              if (next >= 0) add(next, "");
            }
          }
          if (suffix.empty() && !arabic_node) {
            add(s.matched, run);  // The number may go on.
          }
        };
        if (paths == nullptr) {
          step(SurfacePrefixState(), lnode->cost);
        } else {
          for (const SurfacePrefixState& s : *paths) {
            step(s, s.cost);
          }
        }
      }
    }
  }

  const Node* eos_node = lattice->eos_node();
  const Node* best = nullptr;
  int best_cost = kVeryBigCost;
  for (const Node* lnode : lattice->end_nodes(key_size)) {
    const auto it = states.find(lnode);
    if (it == states.end()) continue;
    for (const SurfacePrefixState& s : it->second) {
      if (s.matched != prefix_size || !s.number.empty()) continue;
      const int cost =
          s.cost + connector_.GetTransitionCost(lnode->rid, eos_node->lid);
      if (cost < best_cost) {
        best_cost = cost;
        best = lnode;
      }
    }
  }
  if (best == nullptr) {
    return SurfacePrefixOutcome::kNoPath;
  }

  // Walk back: the path, with the bytes matched at the end of each node.
  std::vector<std::pair<const Node*, int>> path;
  const Node* node = best;
  int matched = prefix_size;
  std::string number;
  while (node != nullptr) {
    const auto it = states.find(node);
    if (it == states.end()) break;
    const SurfacePrefixState* found = nullptr;
    for (const SurfacePrefixState& s : it->second) {
      if (s.matched == matched && s.number == number) found = &s;
    }
    if (found == nullptr) break;
    // A node inside a number has not matched its digits yet.
    path.emplace_back(node, number.empty() ? matched : -1);
    matched = found->prev_matched;
    number = found->prev_number;
    node = found->prev;
  }
  std::reverse(path.begin(), path.end());

  if (KeepsWordSpelling(constraint, *lattice, pos_matcher_, path,
                        prefix_size)) {
    return SurfacePrefixOutcome::kKeepSpelling;
  }

  if (constraint.keep_kanji_words) {
    absl::string_view numerals, suffix;
    auto is_kanji_word = [&](const Node* n) {
      return Util::CharsLen(n->value) >= 2 &&
             Util::GetScriptType(n->value) == Util::KANJI &&
             !number_parts(n, &numerals, &suffix);
    };
    auto has_kana = [](absl::string_view value) {
      for (const char32_t c : Utf8AsChars32(value)) {
        if (0x3041 <= c && c <= 0x30FF) return true;
      }
      return false;
    };
    // Mozc's path, as the first Viterbi left it.
    for (const Node* o = lattice->eos_node()->prev;
         o != nullptr && o != bos_node && o->begin_pos >= history_key_size;
         o = o->prev) {
      if (!is_kanji_word(o)) continue;
      for (const auto& [n, unused] : path) {
        if (n->begin_pos >= o->begin_pos && n->end_pos <= o->end_pos &&
            has_kana(n->value)) {
          return SurfacePrefixOutcome::kKeptWord;
        }
      }
    }
  }

  // Fix the nodes up to the one that completes the prefix.
  absl::flat_hash_set<const Node*> fixed;
  size_t fixed_end = history_key_size;
  for (size_t i = 0; i < path.size(); ++i) {
    fixed.insert(path[i].first);
    fixed_end = path[i].first->end_pos;
    if (path[i].second == prefix_size) break;
  }
  if (constraint.purpose == SurfacePrefixConstraint::Purpose::kCheckSuggestion) {
    // Only the last character of the prefix is new. It may end inside
    // 管理 in 管理|銘柄. Compare the original word with the entire split,
    // without reopening earlier fixes or judging an unrelated later word.
    const Node* word = lattice->eos_node()->prev;
    while (word != bos_node && word->begin_pos >= fixed_end) {
      word = word->prev;
    }
    if (!constraint.strong_split_evidence && word != bos_node &&
        word == eos_node->prev && word->begin_pos == history_key_size &&
        word->value == constraint.reviewed_value &&
        best_cost > eos_node->cost &&
        SplitsDictionaryExpression(*word, path,
                                   lattice->key().substr(history_key_size),
                                   pos_matcher_, constraint.spelling_check)) {
      return SurfacePrefixOutcome::kKeptWord;
    }
    if (constraint.initial_standalone && constraint.keep_kanji_words &&
        history_key_size == 0 && word != bos_node &&
        best_cost > eos_node->cost &&
        path.front().first->end_pos == fixed_end &&
        SplitsStandalonePredicate(*word, path, *lattice, pos_matcher_,
                                  constraint.reviewed_value)) {
      return SurfacePrefixOutcome::kKeptWord;
    }
    // A verification prefix can undo a complete numeral even when
    // the dictionary prefers it. Never veto an explicit selection.
    if (word != bos_node && word->begin_pos >= history_key_size &&
        word->end_pos == fixed_end && pos_matcher_.IsKanjiNumber(word->rid) &&
        best_cost > eos_node->cost && word->next &&
        (DescribesInterval(*word->next, pos_matcher_) ||
         pos_matcher_.IsCounterSuffixWord(word->next->lid))) {
      for (size_t i = 0; i < path.size(); ++i) {
        const Node* part = path[i].first;
        if (part->end_pos != fixed_end) continue;
        const Node* counter = CounterReading(*part, *lattice, pos_matcher_);
        const Node* first = part->begin_pos == word->begin_pos ? counter
                            : i > 0 ? path[i - 1].first
                                    : nullptr;
        if (!first || !counter ||
            !DecadeAndCounter(*word, *first, *counter, pos_matcher_))
          break;
        if (pos_matcher_.IsCounterSuffixWord(word->next->lid)) {
          if (i + 1 < path.size() &&
              PreservesCountedNumber(*word, *part, *path[i + 1].first, *lattice,
                                     pos_matcher_, user_dictionary_))
            return SurfacePrefixOutcome::kKeptWord;
        } else if (!HasRegisteredInterval(*lattice, word->begin_pos,
                                          word->next->next->end_pos)) {
          return SurfacePrefixOutcome::kKeptWord;
        }
        break;
      }
    }
    // A prefix can cross the boundary and strand the final 日 by itself
    // (今日 | 給料日 -> 供給量 | 日). Only veto that more costly split.
    if (history_key_size == 0 && path.size() >= 2 && word != bos_node &&
        word->prev != bos_node && path.front().first->end_pos == fixed_end &&
        fixed_end > word->begin_pos &&
        path[1].first->end_pos == word->end_pos &&
        path[1].first->value == "日" && best_cost > eos_node->cost &&
        IsCalendarHead(*word->prev, *lattice, pos_matcher_) &&
        IsCalendarEvent(*word, *lattice, pos_matcher_) &&
        IsOrdinaryCalendarNode(*path.front().first) &&
        IsOrdinaryCalendarNode(*path[1].first)) {
      return SurfacePrefixOutcome::kKeptWord;
    }
    absl::string_view numerals, suffix;
    if (word != bos_node && word->begin_pos >= history_key_size &&
        (!number_parts(word, &numerals, &suffix) ||
         (!suffix.empty() && !HasAsciiDigit(prefix))) &&
        ReplacesPreferredWord(*word, path, lattice->eos_node(), pos_matcher_,
                              connector_, numerals)) {
      return SurfacePrefixOutcome::kKeptWord;
    }
  }
  Node* disabled = lattice->NewNode();
  disabled->prev = nullptr;
  for (size_t pos = history_key_size; pos < fixed_end; ++pos) {
    for (Node* rnode : lattice->begin_nodes(pos)) {
      if (!fixed.contains(rnode)) {
        rnode->constrained_prev = disabled;
      }
    }
  }
  // Chain the fixed nodes as Resegment chains the nodes it splits: the
  // candidates made of them are then context sensitive, and CandidateFilter
  // does not drop them for a shape it would not pick itself (a number in
  // several number nodes, for one).
  for (size_t i = 1; i < path.size() && fixed.contains(path[i].first); ++i) {
    const_cast<Node*>(path[i].first)->constrained_prev =
        const_cast<Node*>(path[i - 1].first);
  }
  return SurfacePrefixOutcome::kApplied;
}

// faster Viterbi algorithm for prediction
//
// Run simple Viterbi algorithm with contracting the same lid and rid.
// Because the original Viterbi has speciall nodes, we should take it
// consideration.
// 1. CONNECTED nodes: are normal nodes.
// 2. WEAK_CONNECTED nodes: don't occur in prediction, so we do not have to
//    consider about them.
// 3. NOT_CONNECTED nodes: occur when they are between history nodes and
//    normal nodes.
// For NOT_CONNECTED nodes, we should run Viterbi for history nodes first,
// and do it for normal nodes second. The function "PredictionViterbiSub"
// runs Viterbi for positions between calc_begin_pos and calc_end_pos,
// inclusive.
//
// We cannot apply this function in suggestion because in suggestion there are
// WEAK_CONNECTED nodes and this function is not designed for them.
//
// TODO(toshiyuki): We may be able to use faster viterbi for
// conversion/suggestion if we use richer info as contraction group.

bool ImmutableConverter::PredictionViterbi(const ConversionOptions& options,
                                           const Segments& segments,
                                           Lattice* lattice) const {
  const size_t key_length = lattice->key().size();
  size_t history_length = 0;
  for (const Segment& segment : segments.history_segments()) {
    history_length += segment.key().size();
  }
  PredictionViterbiInternal(options, 0, history_length, lattice);
  PredictionViterbiInternal(options, history_length, key_length, lattice);

  Node* absl_nonnull node = lattice->eos_node();
  Node* prev = nullptr;
  while (node->prev != nullptr) {
    prev = node->prev;
    prev->next = node;
    node = prev;
  }

  if (lattice->bos_node() != prev) {
    LOG(WARNING) << "cannot make lattice";
    return false;
  }

  return true;
}

namespace {

// Mapping from lnode's rid to (cost, Node) of best way/cost, and vice versa.
// Note that, the average number of lid/rid variation is less than 30 in
// most cases. So, in order to avoid too many allocations for internal
// nodes of std::map, we use vector of key-value pairs.
using CostAndNode = std::pair<int, Node*>;
using BestMap = std::vector<std::pair<int, CostAndNode>>;

BestMap::iterator LowerBound(BestMap& best_map,
                             const std::pair<int, CostAndNode>& key) {
  return std::lower_bound(
      best_map.begin(), best_map.end(), key,
      [](const std::pair<int, CostAndNode>& l,
         const std::pair<int, CostAndNode>& r) { return l.first < r.first; });
}

template <typename TConnector>
void PredictionViterbiInternalImpl(TConnector& connector, size_t pos,
                                   int calc_end_pos, Lattice* lattice,
                                   BestMap* lbest, BestMap* rbest) {
  lbest->clear();
  const CostAndNode kInvalidValue(INT_MAX, nullptr);

  for (Node* lnode : lattice->end_nodes(pos)) {
    const int rid = lnode->rid;
    const BestMap::value_type key(rid, kInvalidValue);
    const BestMap::iterator iter = LowerBound(*lbest, key);
    if (iter == lbest->end() || iter->first != rid) {
      lbest->insert(
          iter, BestMap::value_type(rid, std::make_pair(lnode->cost, lnode)));
    } else if (lnode->cost < iter->second.first) {
      iter->second.first = lnode->cost;
      iter->second.second = lnode;
    }
  }

  if (lbest->empty()) {
    return;
  }

  rbest->clear();
  for (Node* rnode : lattice->begin_nodes(pos)) {
    if (rnode->end_pos > calc_end_pos) {
      continue;
    }
    const BestMap::value_type key(rnode->lid, kInvalidValue);
    const BestMap::const_iterator iter = LowerBound(*rbest, key);
    if (iter == rbest->end() || iter->first != rnode->lid) {
      rbest->insert(iter, key);
    }
  }

  if (rbest->empty()) {
    return;
  }

  for (BestMap::value_type& riter : *rbest) {
    connector.ResetCacheIfNecessary(riter.first);
    for (BestMap::value_type& liter : *lbest) {
      const int cost = liter.second.first +
                       connector.GetTransitionCost(liter.first, riter.first);
      if (cost < riter.second.first) {
        riter.second.first = cost;
        riter.second.second = liter.second.second;
      }
    }
  }

  for (Node* rnode : lattice->begin_nodes(pos)) {
    if (rnode->end_pos > calc_end_pos) {
      continue;
    }
    const BestMap::value_type key(rnode->lid, kInvalidValue);
    const BestMap::const_iterator iter = LowerBound(*rbest, key);
    if (iter == rbest->end() || iter->first != rnode->lid ||
        iter->second.second == nullptr) {
      continue;
    }

    rnode->cost = iter->second.first + rnode->wcost;
    rnode->prev = iter->second.second;
  }
}

}  // namespace

void ImmutableConverter::PredictionViterbiInternal(
    const ConversionOptions& options, int calc_begin_pos, int calc_end_pos,
    Lattice* lattice) const {
  DCHECK_LE(calc_begin_pos, calc_end_pos);
  BestMap lbest, rbest;
  lbest.reserve(128);
  rbest.reserve(128);

  auto run_viterbi_loop = [&](auto& conn) {
    for (size_t pos = calc_begin_pos; pos <= calc_end_pos; ++pos) {
      PredictionViterbiInternalImpl(conn, pos, calc_end_pos, lattice, &lbest,
                                    &rbest);
    }
  };

  if (options.particle_omission_transition_cost_bonus == 0) {
    CachingConnector<false> conn(connector_, 0, pos_matcher_);
    run_viterbi_loop(conn);
  } else {
    CachingConnector<true> conn(connector_,
                                options.particle_omission_transition_cost_bonus,
                                pos_matcher_);
    run_viterbi_loop(conn);
  }
}

bool ImmutableConverter::MakeLattice(const ConversionOptions& options,
                                     Segments* segments,
                                     Lattice* lattice) const {
  if (segments == nullptr) {
    LOG(ERROR) << "Segments is nullptr";
    return false;
  }

  if (lattice == nullptr) {
    LOG(ERROR) << "Lattice is nullptr";
    return false;
  }

  if (segments->segments_size() >= kMaxSegmentsSize) {
    LOG(WARNING) << "too many segments";
    return false;
  }

  NormalizeHistorySegments(segments);

  const bool is_reverse =
      (options.request_type == RequestType::REVERSE_CONVERSION);

  const bool is_prediction = (options.request_type == RequestType::SUGGESTION ||
                              options.request_type == RequestType::PREDICTION);

  // In suggestion mode, ImmutableConverter will not accept multiple-segments.
  // The result always consists of one segment.
  if (is_reverse || is_prediction) {
    const Segments::range conversion_segments = segments->conversion_segments();
    if (conversion_segments.size() != 1 ||
        conversion_segments.front().segment_type() != Segment::FREE) {
      LOG(WARNING) << "ImmutableConverter doesn't support constrained requests";
      return false;
    }
  }

  // Make the conversion key.
  std::string conversion_key;
  for (const Segment& segment : segments->conversion_segments()) {
    DCHECK(!segment.key().empty());
    conversion_key.append(segment.key());
  }
  const size_t max_char_len =
      is_reverse ? kMaxCharLengthForReverseConversion : kMaxCharLength;
  if (conversion_key.empty() || conversion_key.size() >= max_char_len) {
    LOG(WARNING) << "Conversion key is empty or too long: " << conversion_key;
    return false;
  }

  // Make the history key.
  std::string history_key;
  for (const Segment& segment : segments->history_segments()) {
    DCHECK(!segment.key().empty());
    history_key.append(segment.key());
  }
  // Check if the total length (length of history_key + conversion_key) doesn't
  // exceed the maximum key length. If it exceeds the limit, we simply clears
  // such useless history segments, which is acceptable because such cases
  // rarely happen in normal use cases.
  if (history_key.size() + conversion_key.size() >= max_char_len) {
    LOG(WARNING) << "Clear history segments due to the limit of key length.";
    segments->clear_history_segments();
    history_key.clear();
  }

  {
    std::string key = absl::StrCat(history_key, conversion_key);
    lattice->SetKey(std::move(key), options.bos_id);
  }

  if (is_reverse) {
    // Reverse lookup for each prefix string in key is slow with current
    // implementation, so run it for them at once and cache the result.
    dictionary_.PopulateReverseLookupCache(lattice->key());
  }

  bool is_valid_lattice = true;
  // Perform the main part of lattice construction.
  if (!MakeLatticeNodesForHistorySegments(*segments, options, lattice) ||
      lattice->end_nodes(history_key.size()).empty()) {
    is_valid_lattice = false;
  }

  // Can not apply key corrector to invalid lattice.
  if (is_valid_lattice) {
    MakeLatticeNodesForConversionSegments(*segments, options, history_key,
                                          lattice);
  }

  if (is_reverse) {
    // No reverse look up will happen afterwards.
    dictionary_.ClearReverseLookupCache();
  }

  if (!is_valid_lattice) {
    // Safely bail out, since reverse look up cache was released already.
    return false;
  }

  if (lattice->end_nodes(lattice->key().size()).empty()) {
    LOG(WARNING) << "cannot build lattice from input";
    return false;
  }

  ApplyPrefixSuffixPenalty(options, conversion_key, lattice);

  // Re-segment personal-names, numbers ...etc
  if (options.request_type == RequestType::CONVERSION) {
    Resegment(*segments, history_key, conversion_key, lattice);
  }

  if (!is_reverse && !conversion_key.empty()) {
    ApplyFunctionalKanaGuard(history_key, lattice);
    ApplyContextualRecompositionScorer(history_key, lattice);
    ApplySahenShitaiGuard(history_key, lattice);
    ApplySahenShitaContentHijackGuard(history_key, lattice);
    ApplyAdministrativeRitsuGuard(history_key, lattice);
    ApplyPlaceSuffixGuard(history_key, lattice);
    ApplyAdverbialNiGuard(history_key, lattice);
    ApplyGrammarLikeProperNounGuard(history_key, lattice);

    // Apply only to normal conversion and only before the user explicitly
    // resizes segments.  Manual segment resizing is a stronger signal than
    // this automatic guard.
    if (options.request_type == RequestType::CONVERSION &&
        !segments->resized()) {
      if (history_key.empty() && segments->segments_size() == 1 &&
          segments->segment(0).segment_type() == Segment::FREE) {
        PreferCalendarBoundary(pos_matcher_, lattice);
      }
      ApplyShortCompoundSplitGuard(history_key, lattice);
    }
  }

  return true;
}

bool ImmutableConverter::MakeLatticeNodesForHistorySegments(
    const Segments& segments, const ConversionOptions& options,
    Lattice* lattice) const {
  const bool is_reverse =
      (options.request_type == RequestType::REVERSE_CONVERSION);
  const size_t history_segments_size = segments.history_segments_size();

  size_t segments_pos = 0;
  uint16_t last_rid = 0;

  for (size_t s = 0; s < history_segments_size; ++s) {
    const Segment& segment = segments.segment(s);
    if (segment.segment_type() != Segment::HISTORY &&
        segment.segment_type() != Segment::SUBMITTED) {
      LOG(WARNING) << "inconsistent history";
      return false;
    }
    if (segment.key().empty()) {
      LOG(WARNING) << "invalid history: key is empty";
      return false;
    }
    const Candidate& candidate = segment.candidate(0);

    // Add a virtual nodes corresponding to HISTORY segments.
    Node* absl_nonnull rnode = lattice->NewNode();
    rnode->lid = candidate.lid;
    rnode->rid = candidate.rid;
    rnode->wcost = 0;
    rnode->value = candidate.value;
    rnode->key = segment.key();
    rnode->node_type = Node::HIS_NODE;
    lattice->Insert(segments_pos, rnode);

    // For the last history segment,  we also insert a new node having
    // EOS part-of-speech. Viterbi algorithm will find the
    // best path from rnode(context) and rnode2(EOS).
    if (s + 1 == history_segments_size && candidate.rid != 0) {
      Node* absl_nonnull rnode2 = lattice->NewNode();
      rnode2->lid = candidate.lid;
      rnode2->rid = 0;  // 0 is BOS/EOS

      // This cost was originally set to 1500.
      // It turned out this penalty was so strong that it caused some
      // undesirable conversions like "の-なまえ" -> "の-な前" etc., so we
      // changed this to 0.
      // Reducing the cost promotes context-unaware conversions, and this may
      // have some unexpected side effects.
      // TODO(team): Figure out a better way to set the cost using
      // boundary.def-like approach.
      rnode2->wcost = 0;
      rnode2->value = candidate.value;
      rnode2->key = segment.key();
      rnode2->node_type = Node::HIS_NODE;
      lattice->Insert(segments_pos, rnode2);
    }

    // Dictionary lookup for the candidates which are
    // overlapping between history and conversion.
    // Check only the last history segment at this moment.
    //
    // Example: history "おいかわ(及川)", conversion: "たくや"
    // Here, try to find "おいかわたくや(及川卓也)" from dictionary
    // and insert "卓也" as a new word node with a modified cost
    //
    // Note: The overlapping lookup is disabled for prediction, because it can
    // produce noisy realtime candidates such as "て配" for the history "に",
    // which comes from "にて" + "配".
    // The bigram-like lookup ("卓也" from "及川") is covered in
    // dictionary_predictor.
    const bool is_prediction =
        (options.request_type == RequestType::SUGGESTION ||
         options.request_type == RequestType::PREDICTION);
    if (!is_prediction && s + 1 == history_segments_size) {
      for (const Node* compound_node :
           Lookup(segments_pos, options, is_reverse, lattice)) {
        // No overlaps
        if (compound_node->key.size() <= rnode->key.size() ||
            compound_node->value.size() <= rnode->value.size() ||
            !compound_node->key.starts_with(rnode->key) ||
            !compound_node->value.starts_with(rnode->value)) {
          // not a prefix
          continue;
        }

        // Must be in the same POS group.
        // http://b/issue?id=2977618
        if (pos_group_.GetPosGroup(candidate.lid) !=
            pos_group_.GetPosGroup(compound_node->lid)) {
          continue;
        }

        // make new virtual node
        Node* absl_nonnull new_node = lattice->NewNode();

        // get the suffix part ("たくや/卓也")
        new_node->key.assign(compound_node->key, rnode->key.size(),
                             compound_node->key.size() - rnode->key.size());
        new_node->value.assign(
            compound_node->value, rnode->value.size(),
            compound_node->value.size() - rnode->value.size());

        // rid/lid are derived from the compound.
        // lid is just an approximation
        new_node->rid = compound_node->rid;
        new_node->lid = compound_node->lid;
        new_node->node_type = Node::NOR_NODE;
        new_node->attributes |= Attribute::CONTEXT_SENSITIVE;

        // New cost recalcuration:
        //
        // compound_node->wcost * (candidate len / compound_node len)
        // - trans(candidate.rid, new_node.lid)
        new_node->wcost =
            compound_node->wcost * candidate.value.size() /
                compound_node->value.size() -
            connector_.GetTransitionCost(candidate.rid, new_node->lid);

        MOZC_VLOG(2) << " compound_node->lid=" << compound_node->lid
                     << " compound_node->rid=" << compound_node->rid
                     << " compound_node->wcost=" << compound_node->wcost;
        MOZC_VLOG(2) << " last_rid=" << last_rid
                     << " candidate.lid=" << candidate.lid
                     << " candidate.rid=" << candidate.rid
                     << " candidate.cost=" << candidate.cost
                     << " candidate.wcost=" << candidate.wcost;
        MOZC_VLOG(2) << " new_node->wcost=" << new_node->wcost;

        new_node->constrained_prev = rnode;

        // Added as new node
        lattice->Insert(segments_pos + rnode->key.size(), new_node);

        MOZC_VLOG(2) << "Added: " << new_node->key << " " << new_node->value;
      }
    }

    // update segment pos
    segments_pos += rnode->key.size();
    last_rid = rnode->rid;
  }
  return true;
}

void ImmutableConverter::MakeLatticeNodesForConversionSegments(
    const Segments& segments, const ConversionOptions& options,
    absl::string_view history_key, Lattice* lattice) const {
  absl::string_view key = lattice->key();
  const bool is_conversion = (options.request_type == RequestType::CONVERSION);
  // Do not use KeyCorrector if user changes the boundary.
  // http://b/issue?id=2804996
  std::unique_ptr<KeyCorrector> key_corrector;
  if (is_conversion && !segments.resized()) {
    KeyCorrector::InputMode mode = KeyCorrector::ROMAN;
    if (options.input_mode == ConversionOptions::InputMode::KANA) {
      mode = KeyCorrector::KANA;
    }
    key_corrector =
        std::make_unique<KeyCorrector>(key, mode, history_key.size());
  }

  const bool is_reverse =
      (options.request_type == RequestType::REVERSE_CONVERSION);
  for (size_t pos = history_key.size(); pos < key.size(); ++pos) {
    if (lattice->end_nodes(pos).empty()) continue;

    std::vector<Node*> rnodes = Lookup(pos, options, is_reverse, lattice);
    // If history key is NOT empty and user input seems to starts with
    // a particle ("はにで..."), mark the node as STARTS_WITH_PARTICLE.
    // We change the segment boundary if STARTS_WITH_PARTICLE attribute
    // is assigned.
    if (!history_key.empty() && pos == history_key.size()) {
      for (Node* node : rnodes) {
        if (pos_matcher_.IsAcceptableParticleAtBeginOfSegment(node->lid) &&
            node->lid == node->rid) {  // not a compound.
          node->attributes |= Node::STARTS_WITH_PARTICLE;
        }
      }
    }
    lattice->Insert(pos, rnodes);
    InsertCorrectedNodes(pos, key, options, key_corrector.get(), dictionary_,
                         lattice);
  }
}

void ImmutableConverter::ApplyPrefixSuffixPenalty(
    const ConversionOptions& options, absl::string_view conversion_key,
    Lattice* lattice) const {
  absl::string_view key = lattice->key();
  DCHECK_LE(conversion_key.size(), key.size());

  if (!options.disable_prefix_penalty) {
    const size_t conversion_begin = key.size() - conversion_key.size();
    // The prefix penalty assumes that the conversion key begins a phrase. A
    // particle typed right after a committed noun or pronoun ("彼" then
    // "はいしゃです") continues that phrase instead, so it gets half of the
    // penalty. Otherwise words such as "歯医者" win over "は" + "医者".
    // Half, not zero: the history may be stale, and a reading that starts
    // like a particle may still begin a new sentence. Prediction keeps the
    // full penalty so that the order of its candidates does not change.
    bool continues_noun = false;
    if (options.request_type == RequestType::CONVERSION &&
        !options.used_in_predictor_realtime_conversion) {
      for (const Node* history : lattice->end_nodes(conversion_begin)) {
        if (history->node_type == Node::HIS_NODE && history->rid != 0 &&
            (pos_matcher_.IsContentNoun(history->rid) ||
             pos_matcher_.IsPronoun(history->rid))) {
          continues_noun = true;
          break;
        }
      }
    }
    for (Node* node : lattice->begin_nodes(conversion_begin)) {
      int32_t penalty = segmenter_.GetPrefixPenalty(node->lid);
      if (continues_noun && (node->attributes & Node::STARTS_WITH_PARTICLE)) {
        penalty /= 2;
      }
      node->wcost += penalty;
    }
  }

  for (Node* node : lattice->end_nodes(key.size())) {
    node->wcost += segmenter_.GetSuffixPenalty(node->rid);
  }
}

void ImmutableConverter::ApplyFunctionalKanaGuard(
    absl::string_view history_key, Lattice* lattice) const {
  if (lattice == nullptr) {
    return;
  }

  const size_t key_size = lattice->key().size();
  const size_t conversion_begin_pos = history_key.size();

  if (conversion_begin_pos >= key_size) {
    return;
  }

  const FunctionalReachability reachable =
      BuildFunctionalReachability(pos_matcher_, *lattice, conversion_begin_pos);

  for (size_t pos = conversion_begin_pos; pos < key_size; ++pos) {
    for (Node* node : lattice->begin_nodes(pos)) {
      if (!IsOneKanaOneKanjiNode(pos_matcher_, *node)) {
        continue;
      }

      if (node->end_pos <= node->begin_pos || node->end_pos > key_size) {
        continue;
      }

      if (!HasKnownFunctionalKanaHijackPath(
              pos_matcher_, *lattice, reachable, *node,
              conversion_begin_pos)) {
        continue;
      }

      node->wcost += GetFunctionalKanaGuardPenalty(
          pos_matcher_, *lattice, reachable, *node);
    }
  }
}

void ImmutableConverter::ApplyContextualRecompositionScorer(
    absl::string_view history_key, Lattice* lattice) const {
  if (lattice == nullptr || history_key.empty()) {
    return;
  }

  const size_t conversion_begin_pos = history_key.size();
  if (conversion_begin_pos >= lattice->key().size()) {
    return;
  }

  const BoundaryContextForRecomposition context =
      ClassifyBoundaryContextForRecomposition(pos_matcher_, *lattice,
                                              conversion_begin_pos);
  if (context != BoundaryContextForRecomposition::kClosedNominal) {
    return;
  }

  const FunctionalReachability reachable =
      BuildFunctionalReachability(pos_matcher_, *lattice, conversion_begin_pos);

  constexpr int kContextualRecompositionPenalty = 1800;
  for (Node* node : lattice->begin_nodes(conversion_begin_pos)) {
    if (node == nullptr) {
      continue;
    }
    if (!IsPrefixConsumingContentNodeForRecomposition(pos_matcher_, *node,
                                                     conversion_begin_pos)) {
      continue;
    }

    const std::optional<FunctionalPrefixEvidence> evidence =
        FindFunctionalPrefixEvidence(reachable, *lattice, conversion_begin_pos,
                                     *node);
    if (!evidence.has_value()) {
      continue;
    }
    if (IsNumericContentNodeForRecomposition(pos_matcher_, *node) &&
        !IsSupportedWholeFunctionalChainForRecomposition(evidence->key)) {
      // Keep ordinary numeric expressions protected unless the evidence is a
      // strong copular functional chain such as "なのか" / "なんです".
      continue;
    }

    const int penalty =
        IsNaraContentNodeForRecomposition(*node, conversion_begin_pos)
            ? 2600
            : kContextualRecompositionPenalty;
    node->wcost += penalty;
  }
}

void ImmutableConverter::ApplySahenShitaiGuard(
    absl::string_view history_key, Lattice* lattice) const {
  if (lattice == nullptr) {
    return;
  }

  if (history_key.empty()) {
    return;
  }

  const size_t key_size = lattice->key().size();
  const size_t conversion_begin_pos = history_key.size();

  if (conversion_begin_pos >= key_size) {
    return;
  }

  const absl::string_view conversion_key =
      lattice->key().substr(conversion_begin_pos);

  if (!StartsWithStringView(conversion_key, "したい")) {
    return;
  }

  if (!HasSahenNounHistoryPredecessor(
          pos_matcher_, *lattice, conversion_begin_pos)) {
    return;
  }

  constexpr int kSahenShitaiHijackPenalty = 1800;

  for (Node* node : lattice->begin_nodes(conversion_begin_pos)) {
    if (!IsShitaiContentNounHijackNode(pos_matcher_, *node)) {
      continue;
    }

    node->wcost += kSahenShitaiHijackPenalty;
  }
}

void ImmutableConverter::ApplySahenShitaContentHijackGuard(
    absl::string_view history_key, Lattice* lattice) const {
  if (lattice == nullptr) {
    return;
  }

  if (history_key.empty()) {
    return;
  }

  const size_t key_size = lattice->key().size();
  const size_t conversion_begin_pos = history_key.size();

  if (conversion_begin_pos >= key_size) {
    return;
  }

  const absl::string_view conversion_key =
      lattice->key().substr(conversion_begin_pos);

  if (!StartsWithStringView(conversion_key, "した")) {
    return;
  }

  if (!HasSahenNounHistoryPredecessor(
          pos_matcher_, *lattice, conversion_begin_pos)) {
    return;
  }

  if (!HasSahenShitaPredicateEvidence(*lattice, conversion_begin_pos)) {
    return;
  }

  constexpr int kSahenShitaContentHijackPenalty = 2400;

  for (Node* node : lattice->begin_nodes(conversion_begin_pos)) {
    if (!IsShitaContentHijackNode(pos_matcher_, *node,
                                  conversion_begin_pos)) {
      continue;
    }

    node->wcost += kSahenShitaContentHijackPenalty;
  }
}

void ImmutableConverter::ApplyAdministrativeRitsuGuard(
    absl::string_view history_key, Lattice* lattice) const {
  if (lattice == nullptr) {
    return;
  }

  const size_t key_size = lattice->key().size();
  const size_t conversion_begin_pos = history_key.size();

  if (conversion_begin_pos >= key_size) {
    return;
  }

  constexpr int kAdministrativeRitsuPenalty = 2200;

  for (size_t pos = conversion_begin_pos; pos < key_size; ++pos) {
    if (!HasAdministrativePredecessor(*lattice, pos)) {
      continue;
    }

    if (!HasRitsuSuffixCandidate(*lattice, pos)) {
      continue;
    }

    for (Node* node : lattice->begin_nodes(pos)) {
      if (!IsRitsuHijackNode(pos_matcher_, *node)) {
        continue;
      }

      node->wcost += kAdministrativeRitsuPenalty;
    }
  }
}

void ImmutableConverter::ApplyPlaceSuffixGuard(
    absl::string_view history_key, Lattice* lattice) const {
  if (lattice == nullptr) {
    return;
  }

  const size_t key_size = lattice->key().size();
  const size_t conversion_begin_pos = history_key.size();

  if (conversion_begin_pos >= key_size) {
    return;
  }

  absl::flat_hash_set<Node*> penalized;
  constexpr int kPlaceSuffixSplitPenalty = 2600;

  for (size_t pos = conversion_begin_pos; pos < key_size; ++pos) {
    for (Node* left : lattice->begin_nodes(pos)) {
      // Case 1:
      //   fused content+particle node
      //
      // Example:
      //   node: しが -> 子が
      //   same span candidate: しが -> 滋賀
      //   suffix: ほうめん -> 方面
      //
      // Candidate logs show this as:
      //   key=しが ckey=し val=子が cval=子
      if (IsOneKanaOneKanjiGaFusedNode(*left)) {
        if (left->end_pos <= left->begin_pos || left->end_pos >= key_size) {
          continue;
        }

        if (!HasPlaceSuffixEvidence(*lattice, left->end_pos)) {
          continue;
        }

        if (!HasSameSpanPlaceCandidate(
                pos_matcher_, *lattice, left->begin_pos, left->end_pos)) {
          continue;
        }

        if (penalized.insert(left).second) {
          left->wcost += kPlaceSuffixSplitPenalty;
        }

        continue;
      }

      // Case 2:
      //   split content + particle path
      //
      // Example:
      //   left: し -> 子
      //   ga:   が -> が
      //   same span candidate: しが -> 滋賀
      //   suffix: ほうめん -> 方面
      if (!IsOneKanaOneKanjiNode(pos_matcher_, *left)) {
        continue;
      }

      if (left->end_pos <= left->begin_pos || left->end_pos >= key_size) {
        continue;
      }

      for (const Node* ga : lattice->begin_nodes(left->end_pos)) {
        if (ga == nullptr) {
          continue;
        }

        if (!IsGaParticleNode(pos_matcher_, *ga)) {
          continue;
        }

        if (ga->end_pos <= ga->begin_pos || ga->end_pos >= key_size) {
          continue;
        }

        if (!HasPlaceSuffixEvidence(*lattice, ga->end_pos)) {
          continue;
        }

        if (!HasSameSpanPlaceCandidate(
                pos_matcher_, *lattice, left->begin_pos, ga->end_pos)) {
          continue;
        }

        if (penalized.insert(left).second) {
          left->wcost += kPlaceSuffixSplitPenalty;
        }
      }
    }
  }
}

void ImmutableConverter::ApplyAdverbialNiGuard(
    absl::string_view history_key, Lattice* lattice) const {
  if (lattice == nullptr) {
    return;
  }

  const size_t key_size = lattice->key().size();
  const size_t conversion_begin_pos = history_key.size();

  if (conversion_begin_pos >= key_size) {
    return;
  }

  for (size_t pos = conversion_begin_pos; pos < key_size; ++pos) {
    for (Node* node : lattice->begin_nodes(pos)) {
      if (!IsContentKanjiNodeForAdverbialGuard(pos_matcher_, *node)) {
        continue;
      }

      if (node->end_pos <= node->begin_pos || node->end_pos >= key_size) {
        continue;
      }

      const absl::string_view rest = lattice->key().substr(node->end_pos);

      // High-precision contexts.  Avoid broad "には" demotion because phrases
      // such as "得にはならない" can be valid.
      if (!HasAnyPrefix(rest, {
              "にはありません",
              "にはございません",
              "にはできない",
              "にはいかない",
              "にもかかわらず",
          })) {
        continue;
      }

      if (!HasSameStartAdverbialNiCandidate(
              pos_matcher_, *lattice, *node)) {
        continue;
      }

      constexpr int kAdverbialNiGuardPenalty = 4500;
      node->wcost += kAdverbialNiGuardPenalty;
    }
  }
}

void ImmutableConverter::ApplyGrammarLikeProperNounGuard(
    absl::string_view history_key, Lattice* lattice) const {
  if (lattice == nullptr) {
    return;
  }

  const size_t key_size = lattice->key().size();
  const size_t conversion_begin_pos = history_key.size();

  if (conversion_begin_pos >= key_size) {
    return;
  }

  for (Node* node : lattice->begin_nodes(conversion_begin_pos)) {
    if (!IsFullSpanGrammarLikeProperNoun(
            pos_matcher_, *lattice, *node, conversion_begin_pos)) {
      continue;
    }

    // Generated long-tail proper nouns should remain available, but should not
    // consume an ordinary grammar-like full input without contextual evidence.
    constexpr int kGrammarLikeProperNounPenalty = 6500;
    node->wcost += kGrammarLikeProperNounPenalty;
  }
}

void ImmutableConverter::ApplyShortCompoundSplitGuard(
    absl::string_view history_key, Lattice* lattice) const {
  if (lattice == nullptr) {
    return;
  }

  const size_t key_size = lattice->key().size();
  const size_t conversion_begin_pos = history_key.size();

  if (conversion_begin_pos >= key_size) {
    return;
  }

  const absl::string_view conversion_key =
      lattice->key().substr(conversion_begin_pos);

  // Keep this guard extremely narrow for now.
  //
  // It is intended to fix cases where the entire short input is split too
  // eagerly:
  //
  //   にじ -> に | じ -> 二 | 時
  //
  // Do not apply it to internal two-kana spans inside longer input such as:
  //
  //   ひとこない
  //   みたことないとりいる
  //   おきてねがおみてた
  //
  // Penalizing internal short content nodes can suppress useful verbs such as
  // "来" and "見".
  if (!IsTwoHiraganaCharSpan(conversion_key)) {
    return;
  }

  absl::flat_hash_set<Node*> penalized;

  const size_t pos = conversion_begin_pos;
  for (Node* left : lattice->begin_nodes(pos)) {
    if (!IsOneKanaOneKanjiNode(pos_matcher_, *left)) {
      continue;
    }

    if (left->end_pos <= left->begin_pos || left->end_pos > key_size) {
      continue;
    }

    for (Node* right : lattice->begin_nodes(left->end_pos)) {
      if (!IsOneKanaOneKanjiNode(pos_matcher_, *right)) {
        continue;
      }

      if (right->end_pos <= right->begin_pos ||
          right->end_pos > key_size) {
        continue;
      }

      if (right->end_pos != key_size) {
        continue;
      }

      if (!HasCompetitiveShortWholeSpanCandidate(
              pos_matcher_, connector_, *lattice, *left, *right)) {
        continue;
      }

      if (penalized.insert(left).second) {
        left->wcost += GetShortCompoundSplitPenalty(pos_matcher_, *left);
      }

      if (penalized.insert(right).second) {
        right->wcost += GetShortCompoundSplitPenalty(pos_matcher_, *right);
      }
    }
  }
}

void ImmutableConverter::Resegment(const Segments& segments,
                                   absl::string_view history_key,
                                   absl::string_view conversion_key,
                                   Lattice* lattice) const {
  for (size_t pos = history_key.size();
       pos < history_key.size() + conversion_key.size(); ++pos) {
    ApplyResegmentRules(pos, lattice);
  }

  // Enable constrained node.
  size_t segments_pos = 0;
  for (const Segment& segment : segments) {
    if (segment.segment_type() == Segment::FIXED_VALUE) {
      const Candidate& candidate = segment.candidate(0);
      Node* absl_nonnull rnode = lattice->NewNode();
      rnode->lid = candidate.lid;
      rnode->rid = candidate.rid;
      rnode->wcost = kMinCost;
      rnode->value = candidate.value;
      rnode->key = segment.key();
      rnode->node_type = Node::CON_NODE;
      lattice->Insert(segments_pos, rnode);
    }
    segments_pos += segment.key().size();
  }
}

// Single segment conversion results should be set to |segments|.
void ImmutableConverter::InsertFirstSegmentToCandidates(
    const ConversionOptions& options, Segments* segments,
    const Lattice& lattice, absl::Span<const uint16_t> group,
    size_t max_candidates_size, bool allow_exact) const {
  const size_t only_first_segment_candidate_pos =
      segments->conversion_segment(0).candidates_size();
  InsertCandidates(options, segments, lattice, group, max_candidates_size,
                   ONLY_FIRST_SEGMENT);
  // Note that inserted candidates might consume the entire key.
  // e.g. key: "なのは", value: "ナノは"
  // Erase them later.
  if (segments->conversion_segment(0).candidates_size() <=
      only_first_segment_candidate_pos) {
    return;
  }

  // Set new costs for only first segment candidates
  // Basically, only first segment candidates cost is smaller
  // than that of single segment conversion results.
  // For example, the cost of "私の" is smaller than "私の名前は".
  // To merge these two categories of results, we will add the
  // cost penalty based on the cost diff.
  const Segment& first_segment = segments->conversion_segment(0);
  const int base_cost_diff = std::max(
      0, (first_segment.candidate(0).cost -
          first_segment.candidate(only_first_segment_candidate_pos).cost));
  const int base_wcost_diff = std::max(
      0, (first_segment.candidate(0).wcost -
          first_segment.candidate(only_first_segment_candidate_pos).wcost));
  constexpr int kOnlyFirstSegmentOffset = 300;

  if (allow_exact) {
    for (size_t i = only_first_segment_candidate_pos;
         i < first_segment.candidates_size(); ++i) {
      Candidate* candidate =
          segments->mutable_conversion_segment(0)->mutable_candidate(i);
      if (candidate->key.size() < first_segment.key().size()) {
        candidate->cost += (base_cost_diff + kOnlyFirstSegmentOffset);
        candidate->wcost += (base_wcost_diff + kOnlyFirstSegmentOffset);
        DCHECK(!(candidate->attributes & Attribute::PARTIALLY_KEY_CONSUMED));
        candidate->attributes |= Attribute::PARTIALLY_KEY_CONSUMED;
      }
      candidate->consumed_key_size = Util::CharsLen(candidate->key);
    }
  } else {
    for (size_t i = only_first_segment_candidate_pos;
         i < first_segment.candidates_size();) {
      Candidate* candidate =
          segments->mutable_conversion_segment(0)->mutable_candidate(i);
      if (candidate->key.size() >= first_segment.key().size()) {
        segments->mutable_conversion_segment(0)->erase_candidate(i);
        // If the size of candidate's key is greater than or
        // equal to 1st segment's key,
        // it means that the result consumes the entire key.
        // Such results are not appropriate for PARTIALLY_KEY_CONSUMED so erase
        // it.
        continue;
      }
      candidate->cost += (base_cost_diff + kOnlyFirstSegmentOffset);
      candidate->wcost += (base_wcost_diff + kOnlyFirstSegmentOffset);
      DCHECK(!(candidate->attributes & Attribute::PARTIALLY_KEY_CONSUMED));
      candidate->attributes |= Attribute::PARTIALLY_KEY_CONSUMED;
      candidate->consumed_key_size = Util::CharsLen(candidate->key);
      ++i;
    }
  }
}

bool ImmutableConverter::IsSegmentEndNode(const ConversionOptions& options,
                                          const Segments& segments,
                                          const Node* node,
                                          absl::Span<const uint16_t> group,
                                          bool is_single_segment) const {
  DCHECK(node->next);
  if (node->next->node_type == Node::EOS_NODE) {
    return true;
  }

  // In reverse conversion, group consecutive white spaces into one segment.
  // For example, "ほん むりょう" -> "ほん", " ", "むりょう".
  if (options.request_type == RequestType::REVERSE_CONVERSION) {
    const bool this_node_is_ws = ContainsWhiteSpacesOnly(node->key);
    const bool next_node_is_ws = ContainsWhiteSpacesOnly(node->next->key);
    if (this_node_is_ws) {
      return !next_node_is_ws;
    }
    if (next_node_is_ws) {
      return true;
    }
    // If this and next nodes are both non-white spaces, fall back to the
    // subsequent logic.
  }

  const Segment& old_segment = segments.segment(group[node->begin_pos]);
  // |node| and |node->next| should be in same segment due to FIXED_BOUNDAY
  // |node->next| is NOT a boundary. Very strong constraint.
  if (group[node->begin_pos] == group[node->next->begin_pos] &&
      old_segment.segment_type() == Segment::FIXED_BOUNDARY) {
    return false;
  }

  // |node->next| is a boundary. Very strong constraint.
  if (group[node->begin_pos] != group[node->next->begin_pos]) {
    return true;
  }

  // CON_NODE is generated for FIXED_VALUE candidate.
  if (node->node_type == Node::CON_NODE) {
    return true;
  }

  // Grammatically segmented.
  if (segmenter_.IsBoundary(*node, *node->next, is_single_segment)) {
    return true;
  }

  return false;
}

Segment* ImmutableConverter::GetInsertTargetSegment(
    const Lattice& lattice, absl::Span<const uint16_t> group,
    InsertCandidatesType type, size_t begin_pos, const Node* node,
    Segments* segments) const {
  if (type != MULTI_SEGMENTS) {
    // Realtime conversion that produces only one segment.
    return segments->mutable_segment(segments->segments_size() - 1);
  }

  // 'Normal' conversion. Add new segment and initialize it.
  Segment* segment = segments->add_segment();
  DCHECK(segment);
  segment->clear_candidates();
  segment->set_key(lattice.key().substr(begin_pos, node->end_pos - begin_pos));
  const Segment& old_segment = segments->segment(group[node->begin_pos]);
  segment->set_segment_type(old_segment.segment_type());
  return segment;
}

void ImmutableConverter::InsertCandidates(const ConversionOptions& options,
                                          Segments* segments,
                                          const Lattice& lattice,
                                          absl::Span<const uint16_t> group,
                                          size_t max_candidates_size,
                                          InsertCandidatesType type) const {
  if (options.particle_omission_transition_cost_bonus == 0) {
    CachingConnector<false> conn(connector_, 0, pos_matcher_);
    InsertCandidatesImpl(conn, options, segments, lattice, group,
                         max_candidates_size, type);
  } else {
    CachingConnector<true> conn(connector_,
                                options.particle_omission_transition_cost_bonus,
                                pos_matcher_);
    InsertCandidatesImpl(conn, options, segments, lattice, group,
                         max_candidates_size, type);
  }
}

template <typename TConnector>
void ImmutableConverter::InsertCandidatesImpl(
    TConnector& conn, const ConversionOptions& options, Segments* segments,
    const Lattice& lattice, absl::Span<const uint16_t> group,
    size_t max_candidates_size, InsertCandidatesType type) const {
  // skip HIS_NODE(s)
  const Node* absl_nonnull prev = lattice.bos_node();
  for (Node* node = lattice.bos_node()->next;
       node->next != nullptr && node->node_type == Node::HIS_NODE;
       node = node->next) {
    prev = node;
  }

  const size_t expand_size = std::clamp<size_t>(max_candidates_size, 1, 512);

  const bool is_single_segment =
      (type == SINGLE_SEGMENT || type == FIRST_INNER_SEGMENT);

  NBestGenerator<TConnector> nbest_generator(user_dictionary_, segmenter_, conn,
                                             pos_matcher_, lattice,
                                             suggestion_filter_);

  std::string original_key;
  for (const Segment& segment : segments->conversion_segments()) {
    original_key.append(segment.key());
  }

  size_t begin_pos = std::string::npos;
  for (Node* node = prev->next; node->next != nullptr; node = node->next) {
    if (begin_pos == std::string::npos) {
      begin_pos = node->begin_pos;
    }

    if (!IsSegmentEndNode(options, *segments, node, group, is_single_segment)) {
      continue;
    }

    Segment* segment =
        GetInsertTargetSegment(lattice, group, type, begin_pos, node, segments);
    DCHECK(segment);

    typename NBestGenerator<TConnector>::Options nbest_options;
    if (type == SINGLE_SEGMENT || type == FIRST_INNER_SEGMENT) {
      // For real time conversion.
      nbest_options.boundary_mode = NBestGenerator<TConnector>::ONLY_EDGE;
      nbest_options.candidate_mode |=
          NBestGenerator<TConnector>::FILL_INNER_SEGMENT_INFO;
    } else if (segment->segment_type() == Segment::FIXED_BOUNDARY) {
      // Boundary is specified. Skip boundary check in n-best generator.
      nbest_options.boundary_mode = NBestGenerator<TConnector>::ONLY_MID;
    }
    if (type == FIRST_INNER_SEGMENT) {
      // Inserts only first segment from realtime conversion path.
      nbest_options.candidate_mode |=
          NBestGenerator<TConnector>::BUILD_FROM_ONLY_FIRST_INNER_SEGMENT;
      nbest_options.candidate_mode |=
          NBestGenerator<TConnector>::FILL_INNER_SEGMENT_INFO;
    }
    nbest_generator.Reset(*prev, *(node->next), nbest_options);
    nbest_generator.SetCandidates(options, original_key, expand_size, *segment);

    if (type == MULTI_SEGMENTS || type == SINGLE_SEGMENT) {
      InsertDummyCandidates(segment, expand_size);
    }

    if (node->node_type == Node::CON_NODE) {
      segment->set_segment_type(Segment::FIXED_VALUE);
    }

    if (type == ONLY_FIRST_SEGMENT) {
      break;
    }
    begin_pos = std::string::npos;
    prev = node;
  }
}

bool ImmutableConverter::MakeSegments(const ConversionOptions& options,
                                      const Lattice& lattice,
                                      Segments* segments) const {
  if (segments == nullptr) {
    LOG(WARNING) << "Segments is nullptr";
    return false;
  }

  const std::vector<uint16_t> group = MakeGroup(*segments);
  const RequestType type = options.request_type;

  if (type == RequestType::CONVERSION ||
      type == RequestType::REVERSE_CONVERSION) {
    InsertCandidatesForConversion(options, lattice, group, segments);
  } else {
    InsertCandidatesForPrediction(options, lattice, group, segments);
  }

  return true;
}

void ImmutableConverter::InsertCandidatesForConversion(
    const ConversionOptions& options, const Lattice& lattice,
    absl::Span<const uint16_t> group, Segments* segments) const {
  DCHECK(!options.create_partial_candidates);
  // Currently, we assume that REVERSE_CONVERSION only
  // requires 1 result.
  // TODO(taku): support to set the size on REVESER_CONVERSION mode.
  const size_t max_candidates_size =
      ((options.request_type == RequestType::REVERSE_CONVERSION)
           ? 1
           : options.max_conversion_candidates_size);

  // InsertCandidates inserts new segments after the existing
  // conversion segments. So we have to erase old conversion segments.
  // We have to keep old segments for calling InsertCandidates because
  // we need segment constraints like FIXED_BOUNDARY.
  // TODO(toshiyuki): We want more beautiful structure.
  const size_t old_conversion_segments_size =
      segments->conversion_segments_size();
  InsertCandidates(options, segments, lattice, group, max_candidates_size,
                   MULTI_SEGMENTS);
  if (old_conversion_segments_size > 0) {
    segments->erase_segments(segments->history_segments_size(),
                             old_conversion_segments_size);
  }
}

void ImmutableConverter::InsertCandidatesForRealtimeWithCandidateChecker(
    const ConversionOptions& options, const Lattice& lattice,
    absl::Span<const uint16_t> group, Segments* segments) const {
  constexpr int kSingleSegmentCharCoverage = 12;
  Segment* target_segment = segments->mutable_conversion_segment(0);
  absl::flat_hash_set<std::string> added;
  Segments tmp_segments = *segments;
  {
    // Candidates for the whole path
    constexpr int kMaxSize = 3;
    InsertCandidates(options, &tmp_segments, lattice, group, kMaxSize,
                     SINGLE_SEGMENT);

    // At least one candidate should be added.
    // Skip to add the similar candidates unless the char coverage is still
    // available.
    DCHECK_GT(tmp_segments.conversion_segment(0).candidates_size(), 0);
    const auto& top_cand = tmp_segments.conversion_segment(0).candidate(0);
    const std::vector<absl::string_view> top_boundary =
        GetBoundaryInfo(top_cand);
    int remaining_char_coverage = kSingleSegmentCharCoverage;
    for (int i = 0; i < tmp_segments.conversion_segment(0).candidates_size();
         ++i) {
      const auto& c = tmp_segments.conversion_segment(0).candidate(i);
      constexpr int kCostDiff = 2302;  // 500*log(100)
      if (c.cost - top_cand.cost > kCostDiff) {
        continue;
      }
      if (i != 0 && GetBoundaryInfo(c) == top_boundary &&
          remaining_char_coverage < 0) {
        // Skip to add the similar candidates when there is no remaining
        // coverage.
        continue;
      }
      Candidate* candidate = target_segment->add_candidate();
      *candidate = c;
      added.insert(c.value);
      remaining_char_coverage -= Util::CharsLen(c.value);
    }
  }
  tmp_segments.mutable_conversion_segment(0)->clear_candidates();

  {
    // Candidates for the first segment of each n-best path.
    InsertCandidates(options, &tmp_segments, lattice, group,
                     options.max_conversion_candidates_size -
                         target_segment->candidates_size(),
                     FIRST_INNER_SEGMENT);
    constexpr int kMaxCostDiffForFirstInnerSegment = 3107;  // 500*log(500)
    FirstInnerSegmentCandidateChecker checker(*target_segment,
                                              kMaxCostDiffForFirstInnerSegment);
    for (int i = 0; i < tmp_segments.conversion_segment(0).candidates_size();
         ++i) {
      Candidate* c =
          tmp_segments.mutable_conversion_segment(0)->mutable_candidate(i);
      if (added.contains(c->value)) {
        continue;
      }
      if (c->key.size() != target_segment->key().size()) {
        // Explicitly add suffix penalty, since the penalty is not added for non
        // end nodes.
        const int32_t suffix_penalty = segmenter_.GetSuffixPenalty(c->rid);
        c->wcost += suffix_penalty;
        c->cost += suffix_penalty;
      }

      if (!checker.IsGoodCandidate(*c)) {
        continue;
      }
      Candidate* candidate = target_segment->add_candidate();
      *candidate = *c;
      checker.AddEntry(*c);
      added.insert(c->value);
    }
  }
}

void ImmutableConverter::InsertCandidatesForPrediction(
    const ConversionOptions& options, const Lattice& lattice,
    absl::Span<const uint16_t> group, Segments* segments) const {
  const size_t max_candidates_size = options.max_conversion_candidates_size;

  if (!options.create_partial_candidates) {
    // Desktop (or physical keyboard / handwriting in Mobile)
    InsertCandidates(options, segments, lattice, group, max_candidates_size,
                     SINGLE_SEGMENT);
    return;
  }

  // Mobile
  InsertCandidatesForRealtimeWithCandidateChecker(options, lattice, group,
                                                  segments);
}

std::vector<uint16_t> ImmutableConverter::MakeGroup(
    const Segments& segments) const {
  std::vector<uint16_t> group;
  for (size_t i = 0; i < segments.segments_size(); ++i) {
    for (size_t j = 0; j < segments.segment(i).key().size(); ++j) {
      group.push_back(static_cast<uint16_t>(i));
    }
  }
  group.push_back(static_cast<uint16_t>(segments.segments_size()));
  return group;
}

bool ImmutableConverter::Convert(const ConversionOptions& options,
                                 Segments* segments, Lattice* lattice) const {
  return Convert(options, nullptr, segments, lattice, nullptr);
}

namespace {
// Use only delimiters actually selected as separate nodes in this input.
// A mark embedded in another node (or nested quotes) is ambiguous.
std::array<const Node*, 4> ParallelQuotes(const Lattice& lattice,
                                          size_t history) {
  const auto key = lattice.key().substr(history);
  if (key.find("「") == key.npos && key.find("『") == key.npos) return {};
  std::array<const Node*, 4> marks{};
  size_t count = 0;
  for (const Node* n = lattice.bos_node()->next; n != lattice.eos_node();
       n = n->next) {
    if (n->begin_pos < history) continue;
    const auto raw =
        lattice.key().substr(n->begin_pos, n->end_pos - n->begin_pos);
    if (raw != n->key) return {};
    if (raw.find("「") == raw.npos && raw.find("」") == raw.npos &&
        raw.find("『") == raw.npos && raw.find("』") == raw.npos)
      continue;
    if (count == marks.size() || raw != n->value) return {};
    marks[count++] = n;
  }
  if (count != marks.size() || marks[0]->key != marks[2]->key ||
      marks[1]->key != marks[3]->key)
    return {};
  // Only a continuous clause can identify a parallel term. In
  // particular, do not borrow a noun from a different sentence.
  const auto between = lattice.key().substr(
      marks[1]->end_pos, marks[2]->begin_pos - marks[1]->end_pos);
  for (char32_t c : Util::Utf8ToUtf32(between)) {
    if (c != U'、' && Util::GetScriptType(c) != Util::HIRAGANA) return {};
  }
  if ((marks[0]->key == "「" && marks[1]->key == "」") ||
      (marks[0]->key == "『" && marks[1]->key == "』"))
    return marks;
  return {};
}

bool PlainNoun(const Node& n, const dictionary::PosMatcher& pos) {
  return n.node_type == Node::NOR_NODE && !n.constrained_prev &&
         n.attributes == 0 && n.lid == n.rid && pos.IsContentNoun(n.lid) &&
         !pos.IsUniqueNoun(n.lid);
}

// A competing full entry or a user spelling takes precedence over analogy.
bool CanExtendQuote(const Lattice& lattice, const Node& open, const Node& close,
                    const dictionary::PosMatcher& pos) {
  for (const Node* n = open.next; n != &close; n = n->next) {
    if (pos.IsUniqueNoun(n->lid) || pos.IsUniqueNoun(n->rid) ||
        pos.IsNumber(n->lid) || pos.IsKanjiNumber(n->lid) ||
        pos.IsNumber(n->rid) || pos.IsKanjiNumber(n->rid) ||
        n->constrained_prev ||
        n->attributes & (Node::SPELLING_CORRECTION | Node::KEY_EXPANDED))
      return false;
  }
  return !absl::c_any_of(lattice.begin_nodes(open.end_pos), [&](const Node* n) {
    return n->end_pos == close.begin_pos;
  });
}
const Node* CompoundHead(const Lattice& lattice,
                         const dictionary::PosMatcher& pos, const Node& model,
                         absl::string_view target, absl::string_view ending) {
  const Node* head = nullptr;
  for (const Node* n : lattice.begin_nodes(model.begin_pos)) {
    if (!PlainNoun(*n, pos) ||
        n->value != Util::Utf8SubString(model.value, 0, 1) ||
        !StartsWithStringView(model.key, n->key))
      continue;
    const auto tail = absl::string_view(model.key).substr(n->key.size());
    if (tail.size() <= ending.size() || !EndsWithStringView(target, tail))
      continue;
    if (head && (head->key != n->key || head->lid != n->lid)) return nullptr;
    head = n;
  }
  return head;
}

const Node* ParallelHead(const Lattice& lattice,
                         const dictionary::PosMatcher& pos,
                         const dictionary::UserDictionaryInterface& user,
                         const Node& head, const Node& model, const Node& close,
                         const Node& second, absl::string_view target) {
  const size_t start = second.end_pos;
  const auto reading =
      target.substr(0, target.size() - (model.key.size() - head.key.size()));
  const Node* chosen = nullptr;
  for (const Node* n : lattice.begin_nodes(start)) {
    if (n->key != reading || n->lid != head.lid || !PlainNoun(*n, pos) ||
        n->value == head.value || Util::CharsLen(n->value) != 1 ||
        Util::GetScriptType(n->value) != Util::KANJI)
      continue;
    for (const Node* hint = close.next; hint != &second; hint = hint->next) {
      if (!PlainNoun(*hint, pos) || hint->lid != n->lid ||
          Util::GetScriptType(hint->value) != Util::KANJI ||
          hint->value.find(n->value) == std::string::npos ||
          user.IsSuppressedEntry(hint->key, hint->value))
        continue;
      if (chosen && chosen->value != n->value) return nullptr;
      chosen = n;
    }
  }
  return chosen;
}
}  // namespace

bool ImmutableConverter::PreferIntervalNumbers(size_t history,
                                               Lattice* lattice) const {
  bool changed = false;
  for (const Node* part = lattice->bos_node()->next;
       part != lattice->eos_node(); part = part->next) {
    if (part->begin_pos < history ||
        !DescribesInterval(*part->next, pos_matcher_))
      continue;
    const Node* counter = CounterReading(*part, *lattice, pos_matcher_);
    if (!counter) continue;
    const Node* first =
        pos_matcher_.IsKanjiNumber(counter->lid) ? part : part->prev;
    if (first->begin_pos < history || !first->prev ||
        HasRegisteredInterval(*lattice, first->begin_pos,
                              part->next->next->end_pos))
      continue;
    for (Node* word : lattice->begin_nodes(first->begin_pos)) {
      if (!DecadeAndCounter(*word, first == part ? *counter : *first, *counter,
                            pos_matcher_) ||
          !word->prev || word->prev->prev != first->prev->prev ||
          word->prev->key != first->prev->key ||
          word->prev->value != first->prev->value ||
          user_dictionary_.IsSuppressedEntry(word->key, word->value))
        continue;
      // Reuse the numeric-evidence discount. Keep the alternative
      // counter available and let the normal path search decide.
      word->wcost -= kNumericEvidenceDiscount;
      changed = true;
    }
  }
  return changed;
}

// A compound can have a bound reading, for example a voiced second
// element. Reuse it only across parallel quoted terms. Require the same
// noun class for both heads and independent evidence for the replacement
// on the original best path. Never take evidence from committed text.
bool ImmutableConverter::AddParallelCompound(size_t history,
                                             Lattice* lattice) const {
  const auto [open, close, second, end] = ParallelQuotes(*lattice, history);
  if (!open || open->next->next != close || second->next == end ||
      !CanExtendQuote(*lattice, *second, *end, pos_matcher_))
    return false;
  const Node& model = *open->next;
  if (!PlainNoun(model, pos_matcher_) || Util::CharsLen(model.value) < 3 ||
      Util::GetScriptType(Util::Utf8SubString(model.value, 0, 2)) !=
          Util::KANJI)
    return false;
  const auto ending = Util::Utf8SubString(model.value, 2);
  if (Util::GetScriptType(ending) != Util::HIRAGANA ||
      !EndsWithStringView(model.key, ending))
    return false;
  const size_t start = second->end_pos;
  const auto target = lattice->key().substr(start, end->begin_pos - start);
  if (target == model.key || Util::GetScriptType(target) != Util::HIRAGANA ||
      Util::GetScriptType(model.key) != Util::HIRAGANA)
    return false;

  for (size_t i = history; i < end->end_pos; ++i) {
    for (const Node* n : lattice->begin_nodes(i))
      if (n->attributes & Node::USER_DICTIONARY) return false;
  }
  const Node* head =
      CompoundHead(*lattice, pos_matcher_, model, target, ending);
  if (!head) return false;
  const Node* chosen = ParallelHead(*lattice, pos_matcher_, user_dictionary_,
                                    *head, model, *close, *second, target);
  if (!chosen) return false;
  const auto value =
      absl::StrCat(chosen->value, Util::Utf8SubString(model.value, 1));
  if (user_dictionary_.IsSuppressedEntry(target, value) ||
      user_dictionary_.IsSuppressedEntry(model.key, model.value) ||
      user_dictionary_.IsSuppressedEntry(head->key, head->value) ||
      user_dictionary_.IsSuppressedEntry(chosen->key, chosen->value))
    return false;
  Node* node = lattice->NewNode();
  node->key = target;
  node->value = value;
  node->lid = model.lid;
  node->rid = model.rid;
  node->wcost = model.wcost + std::max(0, chosen->wcost - head->wcost);
  node->node_type = Node::NOR_NODE;
  lattice->Insert(start, node);
  return true;
}

bool ImmutableConverter::Convert(const ConversionOptions& options,
                                 const SurfacePrefixConstraint* constraint,
                                 Segments* segments, Lattice* lattice,
                                 SurfacePrefixOutcome* outcome) const {
  if (outcome != nullptr) {
    *outcome = SurfacePrefixOutcome::kNotAsked;
  }
  const bool is_prediction = (options.request_type == RequestType::PREDICTION ||
                              options.request_type == RequestType::SUGGESTION);

  if (!MakeLattice(options, segments, lattice)) {
    LOG(WARNING) << "could not make lattice";
    return false;
  }

  if (is_prediction) {
    if (!PredictionViterbi(options, *segments, lattice)) {
      LOG(WARNING) << "prediction_viterbi failed";
      return false;
    }
  } else {
    if (!Viterbi(options, *segments, lattice)) {
      LOG(WARNING) << "viterbi failed";
      return false;
    }
    if (options.request_type == RequestType::CONVERSION &&
        !options.used_in_predictor_realtime_conversion &&
        !segments->resized() && segments->conversion_segments_size() == 1 &&
        segments->conversion_segment(0).segment_type() == Segment::FREE) {
      const size_t history =
          lattice->key().size() - segments->conversion_segment(0).key().size();
      const bool numbers = PreferIntervalNumbers(history, lattice);
      const bool compounds = AddParallelCompound(history, lattice);
      if ((numbers || compounds) && !Viterbi(options, *segments, lattice))
        return false;
    }
    if (constraint != nullptr && !constraint->prefix.empty()) {
      const Segments::range conversion = segments->conversion_segments();
      SurfacePrefixOutcome applied = SurfacePrefixOutcome::kUnsupported;
      if (options.request_type == RequestType::CONVERSION &&
          conversion.size() == 1 &&
          conversion.front().segment_type() == Segment::FREE) {
        const size_t history_key_size =
            lattice->key().size() - conversion.front().key().size();
        applied = KeepsDictionarySpelling(*constraint, conversion.front().key(),
                                          options, dictionary_, pos_matcher_)
                      ? SurfacePrefixOutcome::kKeptWord
                      : FixPathForSurfacePrefix(*constraint, history_key_size,
                                                lattice);
        if (applied == SurfacePrefixOutcome::kApplied &&
            !Viterbi(options, *segments, lattice)) {
          LOG(WARNING) << "viterbi with the surface prefix failed";
          return false;
        }
      }
      if (outcome != nullptr) {
        *outcome = applied;
      }
    }
  }

  MOZC_VLOG(2) << lattice->DebugString();
  if (!MakeSegments(options, *lattice, segments)) {
    LOG(WARNING) << "make segments failed";
    return false;
  }

  return true;
}

namespace {

// The lattice the conversions of this thread reuse.
template <typename Fn>
bool WithLattice(Fn fn) {
#if defined(__ANDROID__) || defined(__APPLE__)
  // These platforms run the converter persistently on the same thread. Using
  // thread_local allows the Lattice to be reused, which improves the
  // performance. It's better not to use thread_local in general case as
  // creating thread_local per thread has more performance penalty.
  // TODO(all): Re-evaluate this implementation if we run converter on
  // multi-threaded environment.
  thread_local Lattice lattice;
#else   // defined(__ANDROID__) || defined(__APPLE__)
  Lattice lattice;
#endif  // defined(__ANDROID__) || defined(__APPLE__)
  return fn(&lattice);
}

}  // namespace

bool ImmutableConverter::Convert(const ConversionOptions& options,
                                 Segments* segments) const {
  return WithLattice(
      [&](Lattice* lattice) { return Convert(options, segments, lattice); });
}

bool ImmutableConverter::ConvertWithSurfacePrefix(
    const ConversionOptions& options, const SurfacePrefixConstraint& constraint,
    Segments* segments, SurfacePrefixOutcome* outcome) const {
  return WithLattice([&](Lattice* lattice) {
    return Convert(options, &constraint, segments, lattice, outcome);
  });
}

}  // namespace mozc
