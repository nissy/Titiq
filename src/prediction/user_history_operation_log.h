// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_PREDICTION_USER_HISTORY_OPERATION_LOG_H_
#define MOZC_PREDICTION_USER_HISTORY_OPERATION_LOG_H_

#include <cstddef>
#include <cstdint>
#include <deque>
#include <vector>

#include "absl/container/flat_hash_set.h"
#include "prediction/user_history_operation.h"

namespace mozc::prediction {

// What the user did while the history file could not be read, in order. Only in
// memory. Never written to a file or a log (#492).
class OperationLog {
 public:
  // The oldest commits and words added by hand are dropped beyond this. The
  // deletions stay: what the user deleted must not come back.
  static constexpr size_t kMaxLearned = 1000;

  void Add(history_operation::Operation operation);
  // Adds a part to the last commit, or to a new one.
  void AddPart(uint32_t revision, const history_operation::CommitPart& part);

  // What stays of a commit that is undone, because another field changed it
  // afterwards.
  struct Kept {
    // Fingerprints.
    absl::flat_hash_set<uint64_t> words;
    bool link = false;
    bool correction = false;
  };
  // Removes a commit except what is kept. Returns the words removed.
  std::vector<history_operation::LearnedEntry> Withdraw(uint32_t revision,
                                                        const Kept& kept);
  void Clear();

  bool empty() const { return operations_.empty(); }
  bool HasClear() const;
  const std::deque<history_operation::Operation>& operations() const {
    return operations_;
  }
  // Changes unless operations are only added to the end.
  uint64_t version() const { return version_; }

 private:
  std::deque<history_operation::Operation> operations_;
  size_t learned_ = 0;
  uint64_t version_ = 0;
};

}  // namespace mozc::prediction

#endif  // MOZC_PREDICTION_USER_HISTORY_OPERATION_LOG_H_
