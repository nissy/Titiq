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

#include "rewriter/learning_undo.h"

#include <cstddef>
#include <cstdint>
#include <string>
#include <utility>
#include <vector>

#include "absl/algorithm/container.h"
#include "absl/strings/match.h"
#include "absl/strings/string_view.h"
#include "absl/strings/strip.h"
#include "request/conversion_request.h"
#include "storage/lru_storage.h"

namespace mozc {
namespace {

constexpr size_t kCacheSize = 16;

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

LearningUndo::LearningUndo(storage::LruStorage& storage)
    : storage_(storage), commits_(kCacheSize), pending_(kCacheSize) {}

void LearningUndo::Store(absl::string_view key, absl::string_view record,
                         size_t value_end, Commit& commit) {
  if (key.empty()) return;
  const std::string previous(storage_.LookupAsString(key));
  if (!storage_.Insert(key, record.data())) return;
  // An earlier undo no longer owns this key, even on a reaffirmation.
  Forget(key);
  if (previous == record ||
      absl::c_any_of(commit.entries,
                     [&](const Entry& entry) { return entry.key == key; })) {
    return;
  }
  commit.entries.push_back(
      {std::string(key), std::string(record), previous, value_end});
}

void LearningUndo::Add(uint64_t revert_id, Commit commit) {
  if (!commit.entries.empty()) commits_.Insert(revert_id, std::move(commit));
}

void LearningUndo::Forget(absl::string_view key) {
  // A later write or deletion supersedes both stages of the same undo.
  for (auto* cache : {&commits_, &pending_}) {
    for (auto& commit : *cache) {
      std::erase_if(commit.value.entries,
                    [&](const Entry& entry) { return entry.key == key; });
      if (commit.value.entries.empty()) cache->Erase(commit.key);
    }
  }
}

void LearningUndo::ForgetPrevious(absl::string_view key,
                                  absl::string_view record) {
  for (auto* cache : {&commits_, &pending_}) {
    for (auto& commit : *cache) {
      for (Entry& entry : commit.value.entries) {
        if (entry.key == key && entry.previous_record == record) {
          entry.previous_record.clear();
        }
      }
    }
  }
}

void LearningUndo::Clear() {
  commits_.Clear();
  pending_.Clear();
}

bool LearningUndo::Has(uint64_t revert_id) const {
  const Commit* commit = commits_.LookupWithoutInsert(revert_id);
  return commit && !commit->entries.empty();
}

void LearningUndo::Revert(uint64_t revert_id, bool revert_all) {
  const Commit* stored = commits_.LookupWithoutInsert(revert_id);
  if (!stored) return;

  Commit commit = *stored;
  commits_.Erase(revert_id);
  if (commit.entries.empty()) return;
  if (revert_all) {
    Apply(commit, /*retained_size=*/0);
    return;
  }
  const uint64_t owner = commit.learning_context_id;
  // Once displaced, a pending undo can no longer verify surviving text.
  EndLearningContext(owner, LearningEnd::kNow);
  if (pending_.Size() == kCacheSize) {
    EndLearningContext(pending_.Tail()->key, LearningEnd::kNow);
  }
  pending_.Insert(owner, std::move(commit));
}

void LearningUndo::Discard(uint64_t revert_id) {
  if (revert_id != 0) commits_.Erase(revert_id);
}

void LearningUndo::EndLearningContext(uint64_t owner, LearningEnd end) {
  Commit* pending = pending_.MutableLookupWithoutInsert(owner);
  if (!pending) return;
  if (end == LearningEnd::kWhenAllowed) {
    pending->field_ended = true;
    return;
  }
  Apply(*pending, /*retained_size=*/0);
  pending_.Erase(owner);
}

void LearningUndo::TakeOver(LearningUndo& previous) {
  for (auto& commit : previous.pending_) {
    if (commit.value.field_ended && pending_.Size() < kCacheSize) {
      pending_.Insert(commit.key, std::move(commit.value));
    }
  }
  previous.Clear();
}

void LearningUndo::ApplyEnded() {
  for (auto& commit : pending_) {
    if (!commit.value.field_ended) continue;
    Apply(commit.value, /*retained_size=*/0);
    pending_.Erase(commit.key);
  }
}

void LearningUndo::ApplyBeforeLookup(const ConversionRequest& request) {
  if (!request.options().skip_pending_revert_for_suggestion_learning &&
      !request.options().without_side_effects && !request.incognito_mode() &&
      (request.request_type() == ConversionRequest::CONVERSION ||
       !request.key().empty())) {
    ApplyBeforeLearning(request);
  }
}

void LearningUndo::ApplyBeforeLearning(const ConversionRequest& request) {
  ApplyEnded();
  const uint64_t owner = request.learning_context_id();
  const Commit* pending = pending_.LookupWithoutInsert(owner);
  if (!pending) return;

  absl::string_view preceding_text = request.context().preceding_text();
  if (!request.key().empty()) {
    absl::ConsumeSuffix(&preceding_text, request.key());
  }
  Apply(*pending,
        LongestCommittedPrefixSuffixSize(pending->value, preceding_text));
  pending_.Erase(owner);
}

void LearningUndo::Apply(const Commit& commit, size_t retained_size) {
  for (const Entry& entry : commit.entries) {
    if (entry.value_end <= retained_size) continue;
    if (entry.previous_record.empty()) {
      storage_.Delete(entry.key);
    } else if (storage_.LookupAsString(entry.key) == entry.record) {
      storage_.Insert(entry.key, entry.previous_record.data());
    }
  }
}

}  // namespace mozc
