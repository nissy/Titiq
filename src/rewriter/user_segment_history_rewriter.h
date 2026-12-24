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

#ifndef MOZC_REWRITER_USER_SEGMENT_HISTORY_REWRITER_H_
#define MOZC_REWRITER_USER_SEGMENT_HISTORY_REWRITER_H_

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "converter/candidate.h"
#include "converter/segments.h"
#include "dictionary/pos_group.h"
#include "dictionary/pos_matcher.h"
#include "request/conversion_request.h"
#include "rewriter/rewriter_interface.h"
#include "storage/lru_cache.h"
#include "storage/lru_storage.h"
#include "storage/lru_storage_file.h"

namespace mozc {

class UserSegmentHistoryRewriter : public RewriterInterface {
 public:
  UserSegmentHistoryRewriter(const dictionary::PosMatcher& pos_matcher,
                             const dictionary::PosGroup& pos_group);
  ~UserSegmentHistoryRewriter() override;

  bool Rewrite(const ConversionRequest& request,
               Segments* segments) const override;

  void PrepareForSuggestionLearning(
      const ConversionRequest& request) override;
  void Finish(const ConversionRequest& request,
              const Segments& segments) override;
  void FinishWithSuggestionLearningSegments(
      const ConversionRequest& request, const Segments& committed_segments,
      const Segments* suggestion_learning_segments) override;
  bool Sync() override;
  bool Clear() override;
  bool HasLearningRevert(uint64_t revert_id) const override;
  void Revert(const Segments& segments, bool revert_all = false) override;
  void EndLearningContext(uint64_t owner) const override;
  void DiscardRevert(const Segments& segments) override;
  bool ClearHistoryEntry(const Segments& segments, size_t segment_index,
                         int candidate_index) override;
  void TakeOver(RewriterInterface& previous) override;

 private:
  friend class UserSegmentHistoryRewriterTestPeer;

  struct Score {
    constexpr void Update(const Score other) {
      score = std::max(score, other.score);
      last_access_time = std::max(last_access_time, other.last_access_time);
    }

    friend constexpr bool operator>(const Score a, const Score b) {
      if (a.score == b.score) {
        return a.last_access_time > b.last_access_time;
      }
      return a.score > b.score;
    }

    uint32_t score, last_access_time;
  };

  struct ScoreCandidate : public Score {
    ScoreCandidate(const Score s, const converter::Candidate* candidate)
        : Score(s), candidate(candidate) {}

    const converter::Candidate* candidate;
  };

  struct RevertEntry {
    std::string key;
    std::string value;
    std::string previous_record;
    size_t value_begin = 0;
    size_t value_end = 0;
  };

  struct PendingRevert {
    uint64_t learning_context_id = 0;
    std::vector<RevertEntry> entries;
    std::string committed_value;
  };

  // A record that the user deleted while there was a file that could not be
  // read.
  struct Deletion {
    std::string key;
    // Deletes the record of the key only if it is this one, unless empty.
    std::string record;
    // Whether it is deleted from `storage_`, which leaves ".merge_pending".
    bool in_storage = false;
    bool operator==(const Deletion&) const = default;
  };

  // Before the first lookup of learning.
  void PrepareStorage();
  void RememberDeletion(absl::string_view key, absl::string_view record);
  void RemoveDeleted(storage::LruStorage& storage) const;
  void FinishDeletions();

  static Segments MakeLearningSegmentsFromInnerSegments(
      const ConversionRequest& request, const Segments& segments);

  bool IsAvailable(const ConversionRequest& request,
                   const Segments& segments) const;
  Score GetScore(const ConversionRequest& request, const Segments& segments,
                 size_t segment_index, int candidate_index) const;
  bool Replaceable(const ConversionRequest& request,
                   const converter::Candidate& best_candidate,
                   const converter::Candidate& target_candidate) const;
  // |revert_entries| will be stored to Segments and used to revert last
  // Finish() operation in Revert().
  void RememberFirstCandidate(const ConversionRequest& request,
                              const Segments& segments, size_t segment_index,
                              size_t value_begin, size_t value_end,
                              std::vector<RevertEntry>& revert_entries);

  bool ShouldRewrite(const Segment& segment, size_t* max_candidates_size) const;
  void InsertTriggerKey(const Segment& segment);
  bool IsPunctuation(const Segment& seg,
                     const converter::Candidate& candidate) const;
  bool SortCandidates(absl::Span<const ScoreCandidate> sorted_scores,
                      Segment* segment) const;
  Score Fetch(absl::string_view key, uint32_t weight) const;
  void Insert(absl::string_view key, absl::string_view value,
              size_t value_begin, size_t value_end, bool force,
              std::vector<RevertEntry>& revert_entries);

  void ForgetRevertKey(absl::string_view key);
  void StoreRecord(absl::string_view key, absl::string_view record,
                   absl::string_view value, size_t begin, size_t end,
                   std::vector<RevertEntry>& entries);

  void MaybeApplyPendingRevert(const ConversionRequest& request) const;
  void ApplyRevert(const PendingRevert& revert, size_t retained_size) const;
  // Returns true if deletion succeeded.
  bool DeleteEntry(absl::string_view key);

  storage::LruStorageFile file_;
  storage::LruStorage* storage_;  // Of `file_`.
  std::vector<Deletion> deletions_;
  const dictionary::PosMatcher* pos_matcher_;
  const dictionary::PosGroup* pos_group_;

  // Internal LRU cache to store feature keys touched by Finish().
  storage::LruCache<uint64_t, PendingRevert> revert_cache_;

  // All clones of a field keep the same converter and its rewriter alive.
  // Pending entries must only be applied to this rewriter's history.
  mutable storage::LruCache<uint64_t, PendingRevert> pending_reverts_;
};

}  // namespace mozc

#endif  // MOZC_REWRITER_USER_SEGMENT_HISTORY_REWRITER_H_
