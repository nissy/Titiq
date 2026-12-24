// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_STORAGE_LRU_STORAGE_FILE_H_
#define MOZC_STORAGE_LRU_STORAGE_FILE_H_

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>

#include "absl/base/thread_annotations.h"
#include "absl/functional/function_ref.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/time.h"
#include "base/stored_file.h"
#include "base/thread.h"
#include "storage/lru_storage.h"

namespace mozc::storage {

// An LruStorage in a file of what the user has taught. A file that cannot be
// read now is left as it is, the storage stays closed, and learning opens it
// once it can be read (#492). Not thread safe, as LruStorage: only the reading
// that checks the file runs on another thread.
class LruStorageFile {
 public:
  // Removes what must not be used from a storage that was just read.
  using Remover = absl::FunctionRef<void(LruStorage&)>;

  // Opens the file. With `has_pending`, the contents of the file of the same
  // name with ".merge_pending" are merged into it once.
  LruStorageFile(std::string path, LruStorage::Format format, bool has_pending);
  LruStorageFile(const LruStorageFile&) = delete;
  LruStorageFile& operator=(const LruStorageFile&) = delete;

  // The same object as long as this exists. It is closed while the file cannot
  // be read.
  LruStorage& storage() { return storage_; }
  const LruStorage& storage() const { return storage_; }

  // Learning calls this once, before it looks anything up: what was looked up
  // in a closed storage would be saved for undo as if there had been nothing.
  // Never reads a file that was not found readable in the background. Returns
  // true if records that were not there before were read from a file.
  bool Prepare(Remover remover);

  // Asks for the check that Prepare() needs, if there is anything to read.
  void RequestCheck();

  // For the end of the server: checks here and now, then opens the file if it
  // is a good one. Returns true as Prepare() does.
  bool PrepareAtTheEnd(Remover remover);

  // Whether there is a file left whose records are not in storage().
  bool HasUnreadFile() const { return !storage_.IsOpen() || pending_left_; }

  // Removes all the records, and the files kept under other names. On failure
  // no file is read before it could be removed.
  bool Erase();

  // `previous` was used for the same file until now.
  void TakeOver(const LruStorageFile& previous);

 private:
  using State = StoredFileJudge::State;
  // What a check found, and in which file: another one may be there by the time
  // the result is used.
  struct Checked {
    State state;
    FileReading::Identity identity;
  };

  void Check(uint64_t generation);
  void StartCheck();
  bool OpenChecked(Remover remover);
  bool OpenFile(const Checked& checked);
  bool Create();
  bool MergePending(const Checked& checked, Remover remover);
  bool RemoveFiles();

  const std::string path_;
  const std::string pending_path_;
  const LruStorage::Format format_;
  LruStorage storage_;
  bool pending_left_;
  bool erase_again_ = false;
  absl::Time next_trial_ = absl::InfinitePast();

  absl::Mutex mutex_;
  // The results of a check, until they are used.
  std::optional<Checked> state_ ABSL_GUARDED_BY(mutex_);
  std::optional<Checked> pending_state_ ABSL_GUARDED_BY(mutex_);
  StoredFileJudge judge_ ABSL_GUARDED_BY(mutex_);
  StoredFileJudge pending_judge_ ABSL_GUARDED_BY(mutex_);
  // Changed by Erase(). A check of the files before it means nothing.
  uint64_t generation_ ABSL_GUARDED_BY(mutex_) = 0;
  std::atomic<bool> checking_ = false;
  TaskManager checker_;  // The last member: its thread uses the others.

  friend class LruStorageFileTestPeer;
};

}  // namespace mozc::storage

#endif  // MOZC_STORAGE_LRU_STORAGE_FILE_H_
