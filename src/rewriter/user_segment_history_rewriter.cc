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

#include "rewriter/user_segment_history_rewriter.h"

#include <algorithm>
#include <cctype>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <new>
#include <string>
#include <utility>
#include <vector>

#include "absl/algorithm/container.h"
#include "absl/container/btree_set.h"
#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/strings/match.h"
#include "absl/strings/str_join.h"
#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "base/config_file_stream.h"
#include "base/hash.h"
#include "base/strings/japanese.h"
#include "base/util.h"
#include "base/vlog.h"
#include "converter/attribute.h"
#include "converter/candidate.h"
#include "converter/inner_segment.h"
#include "converter/segments.h"
#include "dictionary/pos_group.h"
#include "dictionary/pos_matcher.h"
#include "protocol/config.pb.h"
#include "request/conversion_request.h"
#include "rewriter/rewriter_interface.h"
#include "storage/lru_storage.h"

namespace mozc {
namespace {

using ::mozc::config::Config;
using ::mozc::dictionary::PosGroup;
using ::mozc::dictionary::PosMatcher;
using ::mozc::storage::LruStorage;

constexpr uint32_t kValueSize = 4;
constexpr uint32_t kLruSize = 20000;
constexpr uint32_t kSeedValue = 0xf28defe3;
constexpr uint32_t kMaxCandidatesSize = 255;
// Size of candidates to be reranked to the top at one sorting operation.
// Note, if sorting operation is called twice, up to 10 (= 5 * 2) candidates
// could be reranked in total.
constexpr size_t kMaxRerankSize = 5;

constexpr char kFileName[] = "user://segment.db";

constexpr size_t kRevertCacheSize = 16;

bool UseInnerSegments(const ConversionRequest& request) {
  return request.request().mixed_conversion();
}

class FeatureValue {
 public:
  FeatureValue() : feature_type_(1), reserved_(0) {}
  bool IsValid() const { return (feature_type_ == 1); }

 private:
  uint32_t feature_type_ : 1;                // always 1
  [[maybe_unused]] uint32_t reserved_ : 31;  // this area is reserved for future
};

bool IsPunctuationInternal(absl::string_view str) {
  return (str == "。" || str == "｡" || str == "、" || str == "､" ||
          str == "，" || str == "," || str == "．" || str == ".");
}

class KeyTriggerValue {
 public:
  KeyTriggerValue() : feature_type_(0), reserved_(0), candidates_size_(0) {}

  bool IsValid() const { return (feature_type_ == 0); }

  uint32_t candidates_size() const { return candidates_size_; }

  void set_candidates_size(uint32_t size) {
    candidates_size_ = std::min(size, kMaxCandidatesSize);
  }

 private:
  uint32_t feature_type_ : 1;                // always 0
  [[maybe_unused]] uint32_t reserved_ : 23;  // this area is reserved for future
  // want to encode POS, freq etc.
  uint32_t candidates_size_ : 8;  // candidate size
};

// return the first candidate which has "BEST_CANDIDATE" attribute
inline int GetDefaultCandidateIndex(const Segment& segment) {
  // Check up to kMaxRerankSize + 1 candidates because candidate with
  // BEST_CANDIDATE is highly possibly in that range (http://b/9992330).
  const int size = std::min<int>(segment.candidates_size(), kMaxRerankSize + 1);
  for (int i = 0; i < size; ++i) {
    if (segment.candidate(i).attributes &
        converter::Attribute::BEST_CANDIDATE) {
      return i;
    }
  }
  MOZC_VLOG(2) << "Cannot find default candidate. " << "key: " << segment.key()
               << ", " << "candidates_size: " << segment.candidates_size();
  return 0;
}

template <typename... Strings>
std::string StrJoinWithTabs(const Strings&... strings) {
  // Make sure we use the string_view overload so the buffer is preallocated.
  return absl::StrJoin({static_cast<absl::string_view>(strings)...}, "\t");
}

using Choice = ConversionOptions::Choice;

class FeatureKey {
 public:
  FeatureKey(const Segments& segments, const PosMatcher& pos_matcher,
             size_t index)
      : segments_(segments), pos_matcher_(pos_matcher), index_(index) {}

  std::string LeftRight(absl::string_view base_key,
                        absl::string_view base_value) const;
  std::string LeftLeft(absl::string_view base_key,
                       absl::string_view base_value) const;
  std::string RightRight(absl::string_view base_key,
                         absl::string_view base_value) const;
  std::string Left(absl::string_view base_key,
                   absl::string_view base_value) const;
  std::string ChoiceKey(int id, const ConversionRequest* request,
                        Choice kind) const;
  std::string Right(absl::string_view base_key,
                    absl::string_view base_value) const;
  std::string Current(absl::string_view base_key,
                      absl::string_view base_value) const;
  std::string Single(absl::string_view base_key,
                     absl::string_view base_value) const;
  std::string LeftNumber(absl::string_view base_key,
                         absl::string_view base_value) const;
  std::string RightNumber(absl::string_view base_key,
                          absl::string_view base_value) const;

 private:
  const Segments& segments_;
  const PosMatcher& pos_matcher_;
  const size_t index_;
};

inline std::string NormalizeValue(absl::string_view value) {
  return japanese::FullWidthAsciiToHalfWidthAscii(value);
}

// Feature "Left Right"
std::string FeatureKey::LeftRight(absl::string_view base_key,
                                  absl::string_view base_value) const {
  if (index_ + 1 >= segments_.segments_size() || index_ <= 0) {
    return "";
  }
  const int j1 = GetDefaultCandidateIndex(segments_.segment(index_ - 1));
  const int j2 = GetDefaultCandidateIndex(segments_.segment(index_ + 1));
  return StrJoinWithTabs(
      "LR", base_key,
      NormalizeValue(segments_.segment(index_ - 1).candidate(j1).value),
      NormalizeValue(base_value),
      NormalizeValue(segments_.segment(index_ + 1).candidate(j2).value));
}

// Feature "Left Left"
std::string FeatureKey::LeftLeft(absl::string_view base_key,
                                 absl::string_view base_value) const {
  if (index_ < 2) {
    return "";
  }
  const int j1 = GetDefaultCandidateIndex(segments_.segment(index_ - 2));
  const int j2 = GetDefaultCandidateIndex(segments_.segment(index_ - 1));
  return StrJoinWithTabs(
      "LL", base_key,
      NormalizeValue(segments_.segment(index_ - 2).candidate(j1).value),
      NormalizeValue(segments_.segment(index_ - 1).candidate(j2).value),
      NormalizeValue(base_value));
}

// Feature "Right Right"
std::string FeatureKey::RightRight(absl::string_view base_key,
                                   absl::string_view base_value) const {
  if (index_ + 2 >= segments_.segments_size()) {
    return "";
  }
  const int j1 = GetDefaultCandidateIndex(segments_.segment(index_ + 1));
  const int j2 = GetDefaultCandidateIndex(segments_.segment(index_ + 2));
  return StrJoinWithTabs(
      "RR", base_key, NormalizeValue(base_value),
      NormalizeValue(segments_.segment(index_ + 1).candidate(j1).value),
      NormalizeValue(segments_.segment(index_ + 2).candidate(j2).value));
}

// Feature "Left"
std::string FeatureKey::Left(absl::string_view base_key,
                             absl::string_view base_value) const {
  if (index_ < 1) {
    return "";
  }
  const int j = GetDefaultCandidateIndex(segments_.segment(index_ - 1));
  return StrJoinWithTabs(
      "L", base_key,
      NormalizeValue(segments_.segment(index_ - 1).candidate(j).value),
      NormalizeValue(base_value));
}

// HistoryReconstructor may supply the surface as the key. In that case
// the current candidates can still identify a possible repeated reading.
bool CouldRepeatReading(const Segments& segments) {
  const size_t history = segments.history_segments_size();
  if (history == 0 || segments.conversion_segments_size() != 1) return false;
  const Segment& previous = segments.segment(history - 1);
  if (previous.candidates_size() == 0) return false;
  const Segment& current = segments.conversion_segment(0);
  const auto& left = previous.candidate(0).value;
  if (previous.key() == current.key()) return true;
  if (previous.key() != left) return false;
  for (const auto* row : current.candidates()) {
    if (row->key == current.key() && row->value == left) return true;
  }
  return false;
}

// One slot per context, even when the previous winner is no longer in
// the candidate list. Deletion has only the displayed segments.
std::string FeatureKey::ChoiceKey(int id, const ConversionRequest* request,
                                  Choice kind) const {
  if (index_ != segments_.history_segments_size()) return "";
  const auto choice =
      request ? segments_.SingleChoiceAt(id) : segments_.FirstChoiceAt(id);
  if (!choice || absl::StrContains(choice->previous, '\t') ||
      absl::StrContains(choice->reading, '\t') ||
      absl::StrContains(choice->value, '\t')) {
    return "";
  }
  if (request && request->context().has_preceding_text() &&
      !absl::EndsWith(request->context().preceding_text(), choice->previous)) {
    return "";
  }
  return StrJoinWithTabs(
      kind == Choice::kReplaced ? "LatestChoice" : "AcceptedTop",
      choice->reading, choice->previous);
}

// The existing history file has fixed four-byte records.
std::string ChoiceRecord(absl::string_view value) {
  const uint32_t fingerprint = static_cast<uint32_t>(CityFingerprint(value));
  return std::string(reinterpret_cast<const char*>(&fingerprint), kValueSize);
}

// Feature "Right"
std::string FeatureKey::Right(absl::string_view base_key,
                              absl::string_view base_value) const {
  if (index_ + 1 >= segments_.segments_size()) {
    return "";
  }
  const int j = GetDefaultCandidateIndex(segments_.segment(index_ + 1));
  return StrJoinWithTabs(
      "R", base_key, NormalizeValue(base_value),
      NormalizeValue(segments_.segment(index_ + 1).candidate(j).value));
}

// Feature "Current"
std::string FeatureKey::Current(absl::string_view base_key,
                                absl::string_view base_value) const {
  return StrJoinWithTabs("C", base_key, NormalizeValue(base_value));
}

// Feature "Single"
std::string FeatureKey::Single(absl::string_view base_key,
                               absl::string_view base_value) const {
  if (segments_.conversion_segments_size() != 1) {
    return "";
  }
  return StrJoinWithTabs("S", base_key, NormalizeValue(base_value));
}

// Feature "Left Number"
std::string FeatureKey::LeftNumber(absl::string_view base_key,
                                   absl::string_view base_value) const {
  if (index_ < 1) {
    return "";
  }
  const int j = GetDefaultCandidateIndex(segments_.segment(index_ - 1));
  const converter::Candidate& candidate =
      segments_.segment(index_ - 1).candidate(j);
  if (pos_matcher_.IsNumber(candidate.rid) ||
      pos_matcher_.IsKanjiNumber(candidate.rid) ||
      Util::GetScriptType(candidate.value) == Util::NUMBER) {
    return StrJoinWithTabs("LN", base_key, NormalizeValue(base_value));
  }
  return "";
}

// Feature "Right Number"
std::string FeatureKey::RightNumber(absl::string_view base_key,
                                    absl::string_view base_value) const {
  if (index_ + 1 >= segments_.segments_size()) {
    return "";
  }
  const int j = GetDefaultCandidateIndex(segments_.segment(index_ + 1));
  const converter::Candidate& candidate =
      segments_.segment(index_ + 1).candidate(j);
  if (pos_matcher_.IsNumber(candidate.lid) ||
      pos_matcher_.IsKanjiNumber(candidate.lid) ||
      Util::GetScriptType(candidate.value) == Util::NUMBER) {
    return StrJoinWithTabs("RN", base_key, NormalizeValue(base_value));
  }
  return "";
}

bool IsNumberSegment(const Segment& segment) {
  if (segment.key().empty()) {
    return false;
  }
  bool is_number = true;
  for (size_t i = 0; i < segment.key().size(); ++i) {
    if (!isdigit(static_cast<unsigned char>(segment.key()[i]))) {
      is_number = false;
      break;
    }
  }
  return is_number;
}

// Gets the candidate index which has same value as given candidate.
// This function returns false if not found.
// When candidate is in meta candidate,
// set meta candidate index, (-index-1) to position.
bool GetSameValueCandidatePosition(const Segment* segment,
                                   const converter::Candidate* candidate,
                                   int* position) {
  DCHECK(position);
  for (size_t i = 0; i < segment->candidates_size(); ++i) {
    if (segment->candidate(i).value == candidate->value) {
      *position = i;
      return true;
    }
  }
  for (size_t i = 0; i < segment->meta_candidates_size(); ++i) {
    if (segment->meta_candidate(i).value == candidate->value) {
      *position = (-static_cast<int>(i) - 1);  // meta candidate index
      return true;
    }
  }
  return false;
}

bool IsT13NCandidate(const converter::Candidate& cand) {
  // The cand with 0-id can be the transliterated candidate.
  return (cand.lid == 0 && cand.rid == 0);
}

size_t LongestCommittedPrefixSuffixSize(absl::string_view committed_value,
                                        absl::string_view preceding_text) {
  for (size_t size = committed_value.size(); size > 0; --size) {
    if (absl::EndsWith(preceding_text, committed_value.substr(0, size))) {
      return size;
    }
  }
  return 0;
}

}  // namespace

void UpdateBestCandidateAfterUserSegmentHistoryRewrite(Segment* segment) {
  DCHECK(segment);
  if (segment->candidates_size() == 0) {
    return;
  }

  // UserSegmentHistoryRewriter physically moves the learned candidate to
  // candidate(0).  The previous default candidate may still have
  // BEST_CANDIDATE because Rewrite() marks the old candidate(0) before
  // reranking.
  //
  // Some output paths consult BEST_CANDIDATE rather than blindly using
  // candidate(0), so keeping the stale marker makes the UI/commit path show
  // the old default value even after SortCandidates() has promoted the learned
  // value.
  for (size_t i = 0; i < segment->candidates_size(); ++i) {
    segment->mutable_candidate(i)->attributes &=
        ~converter::Attribute::BEST_CANDIDATE;
  }

  segment->mutable_candidate(0)->attributes |=
      converter::Attribute::BEST_CANDIDATE;
  segment->mutable_candidate(0)->attributes |=
      converter::Attribute::USER_SEGMENT_HISTORY_REWRITER;
}

bool UserSegmentHistoryRewriter::SortCandidates(
    absl::Span<const ScoreCandidate> sorted_scores, Segment* segment) const {
  const uint32_t top_score = sorted_scores[0].score;
  constexpr uint32_t kScoreGap = 20;  // TODO(taku): no justification
  absl::btree_set<std::string> seen;

  size_t next_pos = 0;
  for (size_t n = 0; n < sorted_scores.size() && next_pos < kMaxRerankSize;
       ++n) {
    // Move candidates when the score is close to the top score.
    if (kScoreGap < (top_score - sorted_scores[n].score)) {
      break;
    }
    const converter::Candidate* candidate = sorted_scores[n].candidate;
    DCHECK(candidate);
    int old_position = 0;

    if (!GetSameValueCandidatePosition(segment, candidate, &old_position)) {
      LOG(ERROR) << "cannot find the candidate: " << sorted_scores[0].candidate;
      return false;
    }

    const std::string seen_key =
        (candidate->attributes & converter::Attribute::NO_VARIANTS_EXPANSION)
            ? candidate->value
            : NormalizeValue(candidate->value);
    if (seen.insert(seen_key).second) {
      segment->move_candidate(old_position, next_pos);
      ++next_pos;
    }
  }
  return true;
}

UserSegmentHistoryRewriter::UserSegmentHistoryRewriter(
    const PosMatcher& pos_matcher, const PosGroup& pos_group)
    : file_(ConfigFileStream::GetFileName(kFileName),
            {.value_size = kValueSize, .size = kLruSize, .seed = kSeedValue},
            /*has_pending=*/true),
      storage_(&file_.storage()),
      pos_matcher_(&pos_matcher),
      pos_group_(&pos_group),
      revert_cache_(kRevertCacheSize),
      pending_reverts_(kRevertCacheSize) {
  CHECK_EQ(sizeof(uint32_t), sizeof(FeatureValue));
  CHECK_EQ(sizeof(uint32_t), sizeof(KeyTriggerValue));
}

UserSegmentHistoryRewriter::~UserSegmentHistoryRewriter() {
  if (deletions_.empty()) return;
  file_.PrepareAtTheEnd(
      [this](LruStorage& storage) { RemoveDeleted(storage); });
}

UserSegmentHistoryRewriter::Score UserSegmentHistoryRewriter::GetScore(
    const ConversionRequest& request, const Segments& segments,
    size_t segment_index, int candidate_index) const {
  const size_t segments_size = segments.conversion_segments_size();
  const converter::Candidate& top_candidate =
      segments.segment(segment_index).candidate(0);
  const converter::Candidate& candidate =
      segments.segment(segment_index).candidate(candidate_index);
  absl::string_view all_value = candidate.value;
  absl::string_view content_value = candidate.content_value;
  absl::string_view all_key = segments.segment(segment_index).key();
  absl::string_view content_key = candidate.content_key;
  // if the segments are resized by user OR
  // either top/target candidate has CONTEXT_SENSITIVE flags,
  // don't apply UNIGRAM model
  const bool context_sensitive =
      segments.resized() ||
      (candidate.attributes & converter::Attribute::CONTEXT_SENSITIVE) ||
      (segments.segment(segment_index).candidate(0).attributes &
       converter::Attribute::CONTEXT_SENSITIVE);

  const uint32_t trigram_weight = (segments_size == 3) ? 180 : 30;
  const uint32_t bigram_weight = (segments_size == 2) ? 60 : 10;
  const uint32_t bigram_number_weight = (segments_size == 2) ? 50 : 8;
  const uint32_t unigram_weight = (segments_size == 1) ? 36 : 6;
  const uint32_t single_weight = (segments_size == 1) ? 90 : 15;

  Score score = {0, 0};
  FeatureKey fkey(segments, *pos_matcher_, segment_index);
  score.Update(Fetch(fkey.LeftRight(all_key, all_value), trigram_weight));
  score.Update(Fetch(fkey.LeftLeft(all_key, all_value), trigram_weight));
  score.Update(Fetch(fkey.RightRight(all_key, all_value), trigram_weight));
  score.Update(Fetch(fkey.Left(all_key, all_value), bigram_weight));
  score.Update(Fetch(fkey.Right(all_key, all_value), bigram_weight));
  score.Update(Fetch(fkey.Single(all_key, all_value), single_weight));
  score.Update(
      Fetch(fkey.LeftNumber(content_key, content_value), bigram_number_weight));
  score.Update(Fetch(fkey.RightNumber(content_key, content_value),
                     bigram_number_weight));

  const bool is_replaceable = Replaceable(request, top_candidate, candidate);
  if (!context_sensitive && is_replaceable) {
    score.Update(Fetch(fkey.Current(all_key, all_value), unigram_weight));
  }

  if (!is_replaceable) {
    return score;
  }

  score.Update(
      Fetch(fkey.LeftRight(content_key, content_value), trigram_weight / 2));
  score.Update(
      Fetch(fkey.LeftLeft(content_key, content_value), trigram_weight / 2));
  score.Update(
      Fetch(fkey.RightRight(content_key, content_value), trigram_weight / 2));
  score.Update(Fetch(fkey.Left(content_key, content_value), bigram_weight / 2));
  score.Update(
      Fetch(fkey.Right(content_key, content_value), bigram_weight / 2));
  score.Update(
      Fetch(fkey.Single(content_key, content_value), single_weight / 2));
  score.Update(Fetch(fkey.LeftNumber(content_key, content_value),
                     bigram_number_weight / 2));
  score.Update(Fetch(fkey.RightNumber(content_key, content_value),
                     bigram_number_weight / 2));

  if (!context_sensitive) {
    score.Update(
        Fetch(fkey.Current(content_key, content_value), unigram_weight / 2));
  }

  return score;
}

// Returns true if |best_candidate| can be replaceable with |target_candidate|.
// Here, "best candidate" means the candidate from converter before applying
// personalization.
bool UserSegmentHistoryRewriter::Replaceable(
    const ConversionRequest& request,
    const converter::Candidate& best_candidate,
    const converter::Candidate& target_candidate) const {
  const bool same_functional_value = (best_candidate.functional_value() ==
                                      target_candidate.functional_value());
  const bool same_pos_group = (pos_group_->GetPosGroup(best_candidate.lid) ==
                               pos_group_->GetPosGroup(target_candidate.lid));
  return (same_functional_value &&
          (same_pos_group || IsT13NCandidate(best_candidate) ||
           IsT13NCandidate(target_candidate)));
}

void UserSegmentHistoryRewriter::RememberFirstCandidate(
    const ConversionRequest& request, const Segments& segments,
    size_t segment_index, size_t value_begin, size_t value_end,
    std::vector<RevertEntry>& revert_entries) {
  const Segment& seg = segments.segment(segment_index);
  const converter::Candidate& candidate = seg.candidate(0);

  // http://b/issue?id=3156109
  // Do not remember the preference of Punctuations
  if (IsPunctuation(seg, candidate)) {
    return;
  }

  const bool context_sensitive =
      segments.resized() ||
      (candidate.attributes & converter::Attribute::CONTEXT_SENSITIVE);
  absl::string_view all_value = candidate.value;
  absl::string_view content_value = candidate.content_value;
  absl::string_view all_key = seg.key();
  absl::string_view content_key = candidate.content_key;

  const bool force_insert =
      ((candidate.attributes & converter::Attribute::RERANKED) != 0);

  const int top_index = GetDefaultCandidateIndex(seg);
  const bool is_replaceable_with_top =
      ((top_index == 0) ||
       Replaceable(request, seg.candidate(top_index), candidate));

  FeatureKey fkey(segments, *pos_matcher_, segment_index);

  auto insert = [&](absl::string_view key, absl::string_view value,
                    size_t begin, size_t end) {
    Insert(key, value, begin, end, force_insert, revert_entries);
  };

  const Choice kind = request.options().conversion_choice;
  if (kind != Choice::kNone && !CouldRepeatReading(segments)) {
    const auto key = fkey.ChoiceKey(0, &request, kind);
    if (!key.empty() &&
        (kind == Choice::kReplaced ||
         storage_
             ->LookupAsString(fkey.ChoiceKey(0, &request, Choice::kReplaced))
             .empty())) {
      StoreRecord(key, ChoiceRecord(all_value), all_value, value_begin,
                  value_end, revert_entries);
    }
  }

  insert(fkey.LeftRight(all_key, all_value), all_value, value_begin, value_end);
  insert(fkey.LeftLeft(all_key, all_value), all_value, value_begin, value_end);
  insert(fkey.RightRight(all_key, all_value), all_value, value_begin, value_end);
  insert(fkey.Left(all_key, all_value), all_value, value_begin, value_end);
  insert(fkey.Right(all_key, all_value), all_value, value_begin, value_end);
  insert(fkey.LeftNumber(all_key, all_value), all_value, value_begin, value_end);
  insert(fkey.RightNumber(all_key, all_value), all_value, value_begin, value_end);
  insert(fkey.Single(all_key, all_value), all_value, value_begin, value_end);
  if (!context_sensitive && is_replaceable_with_top) {
    insert(fkey.Current(all_key, all_value), all_value, value_begin, value_end);
  }

  if (all_value != content_value && all_key != content_key &&
      is_replaceable_with_top) {
    const size_t content_value_begin = value_begin;
    const size_t content_value_end = value_begin + content_value.size();

    insert(fkey.LeftRight(content_key, content_value), content_value,
           content_value_begin, content_value_end);
    insert(fkey.LeftLeft(content_key, content_value), content_value,
           content_value_begin, content_value_end);
    insert(fkey.RightRight(content_key, content_value), content_value,
           content_value_begin, content_value_end);
    insert(fkey.Left(content_key, content_value), content_value,
           content_value_begin, content_value_end);
    insert(fkey.Right(content_key, content_value), content_value,
           content_value_begin, content_value_end);
    insert(fkey.LeftNumber(content_key, content_value), content_value,
           content_value_begin, content_value_end);
    insert(fkey.RightNumber(content_key, content_value), content_value,
           content_value_begin, content_value_end);
    insert(fkey.Single(content_key, content_value), content_value,
           content_value_begin, content_value_end);
    if (!context_sensitive) {
      insert(fkey.Current(content_key, content_value), content_value,
             content_value_begin, content_value_end);
    }
  }

  absl::string_view close_bracket_key;
  absl::string_view close_bracket_value;
  if (Util::IsOpenBracket(content_key, &close_bracket_key) &&
      Util::IsOpenBracket(content_value, &close_bracket_value)) {
    const size_t close_bracket_value_begin = value_begin;
    const size_t close_bracket_value_end =
        value_begin + close_bracket_value.size();

    insert(fkey.Single(close_bracket_key, close_bracket_value),
           close_bracket_value, close_bracket_value_begin,
           close_bracket_value_end);
    if (!context_sensitive) {
      insert(fkey.Current(close_bracket_key, close_bracket_value),
             close_bracket_value, close_bracket_value_begin,
             close_bracket_value_end);
    }
  }
}

bool UserSegmentHistoryRewriter::IsAvailable(const ConversionRequest& request,
                                             const Segments& segments) const {
  if (request.incognito_mode()) {
    MOZC_VLOG(2) << "incognito_mode";
    return false;
  }

  if (!request.options().enable_user_history_for_conversion) {
    MOZC_VLOG(2) << "user history for conversion is disabled";
    return false;
  }

  // check that all segments have candidate
  for (const Segment& segment : segments) {
    if (segment.candidates_size() == 0) {
      LOG(ERROR) << "candidate size is 0";
      return false;
    }
  }

  if (DisableLaegacyRewriterInMixedConversion(request,
                                              kDisableUserSegmentHistory) ||
      DisableLegacyRewriter(request, kDisableUserSegmentHistory)) {
    return false;
  }

  return true;
}

// Returns segments for learning.
// Inner segments boundary will be expanded.
Segments UserSegmentHistoryRewriter::MakeLearningSegmentsFromInnerSegments(
    const ConversionRequest& request, const Segments& segments) {
  Segments ret;
  for (const Segment& segment : segments) {
    const converter::Candidate& candidate = segment.candidate(0);
    if (candidate.inner_segment_boundary.empty()) {
      // No inner segment info
      Segment* seg = ret.add_segment();
      *seg = segment;
      continue;
    }
    int index = 0;
    for (const auto& iter : candidate.inner_segments()) {
      absl::string_view key = iter.GetKey();
      Segment* seg = ret.add_segment();
      seg->set_segment_type(segment.segment_type());
      seg->set_key(key);
      seg->clear_candidates();

      converter::Candidate* cand = seg->add_candidate();
      cand->attributes = candidate.attributes;
      cand->key = key;
      cand->content_key = iter.GetContentKey();
      cand->value = iter.GetValue();
      cand->content_value = iter.GetContentValue();
      // Fill IDs for the first and last inner segment.
      if (index == 0) {
        cand->lid = candidate.lid;
        cand->rid = candidate.lid;
      } else if (index == candidate.inner_segments().size() - 1) {
        cand->lid = candidate.rid;
        cand->rid = candidate.rid;
      }
      ++index;
    }
  }
  return ret;
}

void UserSegmentHistoryRewriter::PrepareForSuggestionLearning(
    const ConversionRequest& request) {
  // Undo is normally finalized by Rewrite(). A suggestion can instead be
  // committed immediately, without an intervening ordinary conversion.
  // Flush *before* the temporary full-reading probe, so its displayed-rank
  // comparison cannot consult a preference scheduled for deletion.
  if (request.request_type() == ConversionRequest::CONVERSION &&
      request.config().history_learning_level() == Config::DEFAULT_HISTORY &&
      !request.incognito_mode()) {
    MaybeApplyPendingRevert(request);
  }
}

void UserSegmentHistoryRewriter::FinishWithSuggestionLearningSegments(
    const ConversionRequest& request, const Segments& committed_segments,
    const Segments* suggestion_learning_segments) {
  // Share the original commit's revert_id; do not cause a second history
  // write. Normal conversion and an unverified suggestion use the original.
  if (suggestion_learning_segments != nullptr &&
      suggestion_learning_segments->revert_id() ==
          committed_segments.revert_id() &&
      suggestion_learning_segments->conversion_segments_size() > 0) {
    Finish(request, *suggestion_learning_segments);
    return;
  }
  Finish(request, committed_segments);
}

void UserSegmentHistoryRewriter::Finish(const ConversionRequest& request,
                                        const Segments& segments) {
  if (request.request_type() != ConversionRequest::CONVERSION) {
    return;
  }

  if (!IsAvailable(request, segments)) {
    return;
  }

  if (request.config().history_learning_level() != Config::DEFAULT_HISTORY) {
    MOZC_VLOG(2) << "history_learning_level is not DEFAULT_HISTORY";
    return;
  }

  // A new commit must never be followed by an older Undo's deferred delete.
  // This also protects paths that do not run the optional suggestion probe.
  MaybeApplyPendingRevert(request);
  PrepareStorage();
  if (!storage_->IsOpen()) {
    MOZC_VLOG(2) << "storage is not open";
    return;
  }

  const Segments target_segments =
      UseInnerSegments(request)
          ? MakeLearningSegmentsFromInnerSegments(request, segments)
          : segments;
  std::vector<RevertEntry> revert_entries;
  std::string committed_value;
  for (size_t i = target_segments.history_segments_size();
       i < target_segments.segments_size(); ++i) {
    const Segment& segment = target_segments.segment(i);
    if (segment.candidates_size() <= 0 ||
        segment.segment_type() != Segment::FIXED_VALUE ||
        segment.candidate(0).attributes &
            converter::Attribute::NO_HISTORY_LEARNING) {
      continue;
    }
    const size_t value_begin = committed_value.size();
    if (segment.candidates_size() > 0) {
      absl::StrAppend(&committed_value, segment.candidate(0).value);
    }
    const size_t value_end = committed_value.size();

    if (IsNumberSegment(segment)) {
      continue;
    }

    InsertTriggerKey(segment);
    RememberFirstCandidate(request, target_segments, i, value_begin, value_end,
                          revert_entries);
  }

  if (!revert_entries.empty()) {
    PendingRevert revert_data;
    revert_data.learning_context_id = request.learning_context_id();
    revert_data.entries = std::move(revert_entries);
    revert_data.committed_value = std::move(committed_value);
    revert_cache_.Insert(segments.revert_id(), std::move(revert_data));
  }
}

bool UserSegmentHistoryRewriter::Sync() { return true; }

void UserSegmentHistoryRewriter::PrepareStorage() {
  if (file_.Prepare([this](LruStorage& storage) { RemoveDeleted(storage); })) {
    // Undo would put back the records as they were before the file was read.
    revert_cache_.Clear();
    pending_reverts_.Clear();
  }
  FinishDeletions();
}

void UserSegmentHistoryRewriter::RememberDeletion(absl::string_view key,
                                                  absl::string_view record) {
  if (key.empty() || !file_.HasUnreadFile()) return;
  Deletion deletion = {.key = std::string(key),
                       .record = std::string(record),
                       .in_storage = storage_->IsOpen()};
  if (absl::c_linear_search(deletions_, deletion)) return;
  deletions_.push_back(std::move(deletion));
}

void UserSegmentHistoryRewriter::RemoveDeleted(LruStorage& storage) const {
  for (const Deletion& deletion : deletions_) {
    // The user may have chosen it again since then.
    if (deletion.in_storage && &storage == storage_) continue;
    if (deletion.record.empty() ||
        storage.LookupAsString(deletion.key) == deletion.record) {
      storage.Delete(deletion.key);
    }
  }
}

void UserSegmentHistoryRewriter::FinishDeletions() {
  if (!file_.HasUnreadFile()) {
    deletions_.clear();
  } else if (storage_->IsOpen()) {
    for (Deletion& deletion : deletions_) deletion.in_storage = true;
  }
}

void UserSegmentHistoryRewriter::TakeOver(RewriterInterface& previous) {
  auto* other = dynamic_cast<UserSegmentHistoryRewriter*>(&previous);
  if (other == nullptr) return;
  file_.TakeOver(other->file_);
  deletions_ = std::exchange(other->deletions_, {});
  if (deletions_.empty()) return;
  // This one may have read the files already, all of what was left.
  if (!file_.HasUnreadFile()) {
    for (Deletion& deletion : deletions_) deletion.in_storage = false;
  }
  if (storage_->IsOpen()) RemoveDeleted(*storage_);
  FinishDeletions();
}

bool UserSegmentHistoryRewriter::ShouldRewrite(
    const Segment& segment, size_t* max_candidates_size) const {
  if (segment.candidates_size() == 0) {
    LOG(ERROR) << "candidate size is 0";
    return false;
  }

  const KeyTriggerValue* v1 =
      reinterpret_cast<const KeyTriggerValue*>(storage_->Lookup(segment.key()));

  const KeyTriggerValue* v2 = nullptr;
  if (segment.key() != segment.candidate(0).content_key) {
    v2 = reinterpret_cast<const KeyTriggerValue*>(
        storage_->Lookup(segment.candidate(0).content_key));
  }

  const size_t v1_size =
      (v1 == nullptr || !v1->IsValid()) ? 0 : v1->candidates_size();
  const size_t v2_size =
      (v2 == nullptr || !v2->IsValid()) ? 0 : v2->candidates_size();

  *max_candidates_size = std::max(v1_size, v2_size);

  return *max_candidates_size > 0;
}

void UserSegmentHistoryRewriter::InsertTriggerKey(const Segment& segment) {
  if (!(segment.candidate(0).attributes & converter::Attribute::RERANKED)) {
    MOZC_VLOG(2) << "InsertTriggerKey is skipped";
    return;
  }

  KeyTriggerValue v;
  static_assert(sizeof(uint32_t) == sizeof(v),
                "KeyTriggerValue must be 32-bit int size.");

  v.set_candidates_size(segment.candidates_size());

  auto insert = [&](absl::string_view key) {
    storage_->Insert(key, reinterpret_cast<const char*>(&v));
  };

  insert(segment.key());
  if (segment.key() != segment.candidate(0).content_key) {
    insert(segment.candidate(0).content_key);
  }

  absl::string_view close_bracket_key;
  if (Util::IsOpenBracket(segment.key(), &close_bracket_key)) {
    insert(close_bracket_key);
  }
}

bool UserSegmentHistoryRewriter::Rewrite(const ConversionRequest& request,
                                         Segments* segments) const {
  if (!request.options().skip_pending_revert_for_suggestion_learning &&
      !request.options().without_side_effects && !request.incognito_mode() &&
      (request.request_type() == ConversionRequest::CONVERSION ||
       !request.key().empty())) {
    MaybeApplyPendingRevert(request);
  }

  if (request.context().has_preceding_text()) {
    segments->BeginChoiceLookup(request.context().preceding_text());
  } else {
    segments->clear_contextual_choice();
  }
  // Reused candidates may come from a different context. Clear the previous
  // lookup even if history is disabled or the segment is skipped this time.
  for (Segment& segment : *segments) {
    for (auto* candidate : segment.candidates()) {
      candidate->segment_history_match = false;
    }
    for (auto& candidate : *segment.mutable_meta_candidates()) {
      candidate.segment_history_match = false;
    }
  }

  if (!IsAvailable(request, *segments) || !storage_->IsOpen()) {
    return false;
  }

  if (request.config().history_learning_level() == Config::NO_HISTORY) {
    MOZC_VLOG(2) << "history_learning_level is NO_HISTORY";
    return false;
  }

  // set BEST_CANDIDATE marker in advance
  for (Segment& segment : *segments) {
    DCHECK_GT(segment.candidates_size(), 0);
    segment.mutable_candidate(0)->attributes |=
        converter::Attribute::BEST_CANDIDATE;
  }

  const bool use_choice =
      request.request_type() == ConversionRequest::CONVERSION &&
      segments->conversion_segments_size() == 1 &&
      segments->history_segments_size() > 0;
  const auto matches_choice = [&](int index) {
    const FeatureKey fkey(*segments, *pos_matcher_,
                          segments->history_segments_size());
    const auto key = fkey.ChoiceKey(index, &request, Choice::kReplaced);
    if (key.empty()) return false;
    const auto& row = segments->conversion_segment(0).candidate(index);
    return storage_->LookupAsString(key) == ChoiceRecord(row.value);
  };

  bool modified = false;
  for (size_t i = segments->history_segments_size();
       i < segments->segments_size(); ++i) {
    Segment* segment = segments->mutable_segment(i);
    DCHECK(segment);
    DCHECK_GT(segment->candidates_size(), 0);

    if (segment->segment_type() == Segment::FIXED_VALUE) {
      continue;
    }

    if (IsPunctuation(*segment, segment->candidate(0))) {
      continue;
    }

    if (IsNumberSegment(*segment)) {
      continue;
    }

    size_t max_candidates_size = 0;
    if (!ShouldRewrite(*segment, &max_candidates_size)) {
      continue;
    }

    if (segment->candidates_size() < max_candidates_size) {
      MOZC_DVLOG(2)
          << "Cannot expand candidates. ignored. Rewrite may be failed";
    }

    // for each all candidates expanded
    std::vector<ScoreCandidate> scores;
    const auto score_candidate = [&](int index) {
      const Score score = GetScore(request, *segments, i, index);
      if (score.score > 0) {
        auto* candidate = segment->mutable_candidate(index);
        candidate->segment_history_match = true;
        scores.emplace_back(score, candidate);
      }
    };
    for (size_t l = 0; l < segment->candidates_size(); ++l) {
      score_candidate(l);
    }
    for (size_t k = 0; k < segment->meta_candidates_size(); ++k) {
      score_candidate(-static_cast<int>(k) - 1);
    }

    if (scores.empty()) {
      continue;
    }

    absl::c_stable_sort(scores, std::greater<ScoreCandidate>());

    // Break ties before recency, without changing the score gap used by
    // SortCandidates. Check the actual row it moves for duplicate spellings.
    if (use_choice && scores.size() > 1 && scores[0].score == scores[1].score &&
        !CouldRepeatReading(*segments)) {
      for (auto it = scores.begin(); it != scores.end(); ++it) {
        if (it->score != scores.front().score) break;
        int index;
        if (GetSameValueCandidatePosition(segment, it->candidate, &index) &&
            index >= 0 && matches_choice(index)) {
          std::rotate(scores.begin(), it, it + 1);
          break;
        }
      }
    }

    // An accepted default may keep its place, but cannot promote a different
    // row or acquire the AI protection of a deliberate replacement.
    const auto& top = segment->candidate(0);
    if (use_choice && scores.front().candidate->value != top.value &&
        !CouldRepeatReading(*segments)) {
      const FeatureKey fkey(*segments, *pos_matcher_, i);
      const auto key = fkey.ChoiceKey(0, &request, Choice::kAccepted);
      if (!key.empty() &&
          storage_->LookupAsString(key) == ChoiceRecord(top.value) &&
          storage_
              ->LookupAsString(fkey.ChoiceKey(0, &request, Choice::kReplaced))
              .empty()) {
        scores.insert(scores.begin(), ScoreCandidate(scores.front(), &top));
      }
    }

    const std::string old_top_value = top.value;
    const bool sorted = SortCandidates(scores, segment);
    modified |= sorted;

    if (sorted && segment->candidate(0).value != old_top_value) {
      UpdateBestCandidateAfterUserSegmentHistoryRewrite(segment);
    } else if (sorted &&
               !(segment->candidate(0).attributes &
                 converter::Attribute::BEST_CANDIDATE)) {
      segment->mutable_candidate(0)->attributes |=
          converter::Attribute::USER_SEGMENT_HISTORY_REWRITER;
    }
  }
  // Recheck the actual winner, including when no reranking was triggered.
  if (use_choice) {
    const Segment& segment = segments->conversion_segment(0);
    if (segment.segment_type() != Segment::FIXED_VALUE &&
        !IsNumberSegment(segment) &&
        !IsPunctuation(segment, segment.candidate(0)) && matches_choice(0) &&
        !CouldRepeatReading(*segments)) {
      segments->RememberContextualChoice();
    }
  }
  return modified;
}

bool UserSegmentHistoryRewriter::Clear() {
  revert_cache_.Clear();
  pending_reverts_.Clear();
  MOZC_VLOG(1) << "Clearing user segment data";
  deletions_.clear();
  return file_.Erase();
}

bool UserSegmentHistoryRewriter::HasLearningRevert(uint64_t revert_id) const {
  const auto* revert = revert_cache_.LookupWithoutInsert(revert_id);
  return revert && !revert->entries.empty();
}

void UserSegmentHistoryRewriter::Revert(const Segments& segments,
                                        bool revert_all) {
  const PendingRevert* stored =
      revert_cache_.LookupWithoutInsert(segments.revert_id());
  if (!stored) return;

  PendingRevert revert = *stored;
  revert_cache_.Erase(segments.revert_id());
  if (revert.entries.empty()) return;
  if (revert_all) {
    ApplyRevert(revert, /*retained_size=*/0);
  } else {
    const auto owner = revert.learning_context_id;
    // Once displaced, a pending undo can no longer verify surviving text.
    EndLearningContext(owner);
    if (pending_reverts_.Size() == kRevertCacheSize) {
      EndLearningContext(pending_reverts_.Tail()->key);
    }
    pending_reverts_.Insert(owner, std::move(revert));
  }
}

void UserSegmentHistoryRewriter::EndLearningContext(uint64_t owner) const {
  if (const auto* pending = pending_reverts_.LookupWithoutInsert(owner)) {
    ApplyRevert(*pending, /*retained_size=*/0);
    pending_reverts_.Erase(owner);
  }
}

void UserSegmentHistoryRewriter::DiscardRevert(const Segments& segments) {
  if (segments.revert_id() != 0) {
    revert_cache_.Erase(segments.revert_id());
  }
}

void UserSegmentHistoryRewriter::MaybeApplyPendingRevert(
    const ConversionRequest& request) const {
  const auto owner = request.learning_context_id();
  const auto* pending = pending_reverts_.LookupWithoutInsert(owner);
  if (!pending) return;

  std::string preceding_text(request.context().preceding_text());

  if (!request.key().empty() && absl::EndsWith(preceding_text, request.key())) {
    preceding_text.resize(preceding_text.size() - request.key().size());
  }

  const size_t retained_size = LongestCommittedPrefixSuffixSize(
      pending->committed_value, preceding_text);

  ApplyRevert(*pending, retained_size);
  pending_reverts_.Erase(owner);
}

void UserSegmentHistoryRewriter::ApplyRevert(const PendingRevert& revert,
                                             size_t retained_size) const {
  for (const RevertEntry& entry : revert.entries) {
    if (entry.key.empty()) {
      continue;
    }

    if (entry.value_end <= retained_size) {
      continue;
    }

    if (entry.previous_record.empty()) {
      storage_->Delete(entry.key);
    } else if (storage_->LookupAsString(entry.key) ==
               ChoiceRecord(entry.value)) {
      storage_->Insert(entry.key, entry.previous_record.data());
    }
  }
}

bool UserSegmentHistoryRewriter::ClearHistoryEntry(const Segments& segments,
                                                   size_t segment_index,
                                                   int candidate_index) {
  DCHECK_LT(segment_index, segments.segments_size());
  const Segment& segment = segments.segment(segment_index);
  DCHECK(segment.is_valid_index(candidate_index));
  const converter::Candidate& candidate =
      segment.candidate(candidate_index);
  absl::string_view key = candidate.key;
  absl::string_view value = candidate.value;

  FeatureKey fkey(segments, *pos_matcher_, segment_index);
  bool result = false;
  for (const auto kind : {Choice::kReplaced, Choice::kAccepted}) {
    const auto choice = fkey.ChoiceKey(candidate_index, nullptr, kind);
    if (choice.empty()) continue;
    const auto record = ChoiceRecord(value);
    RememberDeletion(choice, record);
    if (storage_->LookupAsString(choice) == record)
      result |= DeleteEntry(choice);
    const auto forget = [&](PendingRevert& undo) {
      for (auto& entry : undo.entries) {
        if (entry.key == choice && entry.previous_record == record) {
          entry.previous_record.clear();
        }
      }
    };
    for (auto& commit : revert_cache_) forget(commit.value);
    for (auto& pending : pending_reverts_) forget(pending.value);
  }
  for (const std::string& feature :
       {fkey.LeftRight(key, value), fkey.LeftLeft(key, value),
        fkey.RightRight(key, value), fkey.Left(key, value),
        fkey.Right(key, value), fkey.LeftNumber(key, value),
        fkey.RightNumber(key, value), fkey.Single(key, value),
        fkey.Current(key, value)}) {
    RememberDeletion(feature, /*record=*/"");
    result |= DeleteEntry(feature);
  }
  file_.RequestCheck();
  return result;
}

bool UserSegmentHistoryRewriter::IsPunctuation(
    const Segment& seg, const converter::Candidate& candidate) const {
  return (pos_matcher_->IsJapanesePunctuations(candidate.lid) &&
          candidate.lid == candidate.rid && IsPunctuationInternal(seg.key()) &&
          IsPunctuationInternal(candidate.value));
}

UserSegmentHistoryRewriter::Score UserSegmentHistoryRewriter::Fetch(
    const absl::string_view key, const uint32_t weight) const {
  if (!key.empty()) {
    uint32_t atime;
    const FeatureValue* v = std::launder(
        reinterpret_cast<const FeatureValue*>(storage_->Lookup(key, &atime)));
    if (v && v->IsValid()) {
      return {weight, atime};
    }
  }
  return {0, 0};
}

void UserSegmentHistoryRewriter::Insert(
    absl::string_view key, absl::string_view value,
    size_t value_begin, size_t value_end, bool force,
    std::vector<RevertEntry>& revert_entries) {
  if (key.empty()) {
    return;
  }

  FeatureValue v;
  DCHECK(v.IsValid());
  const char* data = reinterpret_cast<const char*>(&v);
  if (force) {
    StoreRecord(key, absl::string_view(data, kValueSize), value, value_begin,
                value_end, revert_entries);
  } else {
    if (storage_->TryInsert(key, data)) ForgetRevertKey(key);
  }
}

void UserSegmentHistoryRewriter::ForgetRevertKey(absl::string_view key) {
  // A later write or deletion supersedes both stages of the same undo.
  for (auto* cache : {&revert_cache_, &pending_reverts_}) {
    for (auto& undo : *cache) {
      std::erase_if(undo.value.entries,
                    [&](const RevertEntry& entry) { return entry.key == key; });
      if (undo.value.entries.empty()) cache->Erase(undo.key);
    }
  }
}

void UserSegmentHistoryRewriter::StoreRecord(
    absl::string_view key, absl::string_view record, absl::string_view value,
    size_t begin, size_t end, std::vector<RevertEntry>& entries) {
  if (key.empty()) return;
  const std::string previous(storage_->LookupAsString(key));
  if (!storage_->Insert(key, record.data())) return;
  // An earlier undo no longer owns this key, even on a reaffirmation.
  ForgetRevertKey(key);
  if (previous == record ||
      std::any_of(entries.begin(), entries.end(),
                  [&](const RevertEntry& entry) { return entry.key == key; })) {
    return;
  }
  entries.push_back(
      {std::string(key), std::string(value), previous, begin, end});
}

bool UserSegmentHistoryRewriter::DeleteEntry(absl::string_view key) {
  if (storage_->Lookup(key) == nullptr) {
    return false;
  }
  storage_->Delete(key);
  ForgetRevertKey(key);
  return true;
}

}  // namespace mozc
