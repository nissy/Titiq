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

#ifndef MOZC_REWRITER_LEARNING_UNDO_H_
#define MOZC_REWRITER_LEARNING_UNDO_H_

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

#include "absl/strings/string_view.h"
#include "request/conversion_request.h"
#include "storage/lru_cache.h"
#include "storage/lru_storage.h"

namespace mozc {

// Takes back what a commit wrote to a learning storage.
class LearningUndo {
 public:
  // A record that a commit changed.
  struct Entry {
    std::string key;
    std::string record;
    std::string previous_record;  // Empty if there was none.
    // The end of the text that the record was learned from, in `value`.
    size_t value_end = 0;
  };

  struct Commit {
    uint64_t learning_context_id = 0;
    std::string value;  // What was committed.
    std::vector<Entry> entries;
    // Its field has ended while nothing could be written: none of it is left.
    bool field_ended = false;
  };

  // `storage` must outlive this.
  explicit LearningUndo(storage::LruStorage& storage);

  // Writes the record and adds the change to `commit`.
  void Store(absl::string_view key, absl::string_view record, size_t value_end,
             Commit& commit);
  // Makes the changes of a commit undoable, if there are any.
  void Add(uint64_t revert_id, Commit commit);

  // For a record that is written or deleted in another way: undo leaves it.
  void Forget(absl::string_view key);
  // Undo does not bring this record back.
  void ForgetPrevious(absl::string_view key, absl::string_view record);
  void Clear();

  bool Has(uint64_t revert_id) const;
  // Unless `revert_all`, waits for the next conversion or commit to see which
  // part of the committed text is still in the document.
  void Revert(uint64_t revert_id, bool revert_all);
  void Discard(uint64_t revert_id);
  // The document can no longer be seen: what waits is undone as a whole, at
  // once or before the next conversion or commit that may write.
  void EndLearningContext(uint64_t owner, LearningEnd end);
  // `previous` was used for the same file until now, and its fields are closed.
  void TakeOver(LearningUndo& previous);

  // Must be called before the storage is looked up for a conversion.
  void ApplyBeforeLookup(const ConversionRequest& request);
  // Must be called before a commit is learned: an older undo must not follow.
  void ApplyBeforeLearning(const ConversionRequest& request);

 private:
  void ApplyEnded();
  void Apply(const Commit& commit, size_t retained_size);

  storage::LruStorage& storage_;
  // By revert ID.
  storage::LruCache<uint64_t, Commit> commits_;
  // Commits that are being undone, by learning context. All clones of a field
  // keep the same converter and its rewriters alive.
  storage::LruCache<uint64_t, Commit> pending_;
};

}  // namespace mozc

#endif  // MOZC_REWRITER_LEARNING_UNDO_H_
