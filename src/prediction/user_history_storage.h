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

#ifndef MOZC_PREDICTION_USER_HISTORY_STORAGE_H_
#define MOZC_PREDICTION_USER_HISTORY_STORAGE_H_

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/functional/function_ref.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/time.h"
#include "absl/types/span.h"
#include "base/thread.h"
#include "converter/typing_correction_origin.h"
#include "prediction/user_history_contents.h"
#include "prediction/user_history_operation.h"
#include "prediction/user_history_operation_log.h"
#include "prediction/user_history_predictor.pb.h"
#include "storage/encrypted_string_storage.h"

// TODO(taku): Better to change the namespace instead of prediction.
namespace mozc::prediction {

class UserHistoryStorage;

namespace internal {

// Snapshot<T> is a smart pointer with unique lock.
// unique lock (RAII-based lock) is passed (moved) in the
// constructor so that the lock is released in detractor.
// `T` is managed by other module that holds the mutex.
// Snapshot<T> guarantees the thread-safe access to T.
template <class T>
class Snapshot {
 public:
  Snapshot() = delete;
  Snapshot(Snapshot&&) = default;
  Snapshot& operator=(Snapshot&&) = default;
  Snapshot(const Snapshot&) = delete;
  Snapshot& operator=(const Snapshot&) = delete;

  T* get() const { return ptr_; }
  T* operator->() const { return ptr_; }
  T& operator*() const { return *ptr_; }
  operator bool() const { return static_cast<bool>(ptr_); }

 private:
  friend class prediction::UserHistoryStorage;
  // `lock` must be moved so that we can release the lock in destructor.
  Snapshot(T* ptr, std::unique_lock<RecursiveMutex>&& lock)
      : ptr_(ptr), lock_(std::move(lock)) {}

  T* ptr_ = nullptr;
  std::unique_lock<RecursiveMutex> lock_;
};

}  // namespace internal

// UserHistoryStorage is a class that encapsulates lookup, insertion, and
// deletion of user history, as well as serialization to disk. All methods
// are thread-safe. This class is introduced to abstract and hide
// the storage implementation.
//
// Lookup method returns the Snapshot<Entry> that holds the scoped recursive
// mutex lock managed by UserHistoryStorage instance. The exclusive
// access on the same thread is guaranteed while `snapshot` is alive. Release
// `snapshot` when not necessary.
//
//  auto snapshot = storage.Lookup(fp);
//  LOG(INFO) << snapshot->key() << "\t" << snapshot->value();
//
// The file is taken in once. After that the contents in memory are the latest.
// While it cannot be read, it is left alone: what the user does is applied to
// the contents in memory and also kept as operations, which are applied again
// to the file once it can be read (#492).
class UserHistoryStorage {
 public:
  // Loads/stores the dict from/to `filename`.
  explicit UserHistoryStorage(absl::string_view filename);

  // Uses the default history filename.
  UserHistoryStorage();

  ~UserHistoryStorage();

  using Entry = UserHistoryContents::Entry;
  using TypingCorrection = UserHistoryContents::TypingCorrection;
  using CorrectionChange = UserHistoryContents::CorrectionChange;
  using CorrectionMatch = UserHistoryContents::CorrectionMatch;
  using CorrectionSpan = UserHistoryContents::CorrectionSpan;
  using EntryImages = UserHistoryContents::EntryImages;
  using RemainingEntry = UserHistoryContents::RemainingEntry;
  using EntryFlag = UserHistoryContents::EntryFlag;
  using enum UserHistoryContents::EntryFlag;

  std::vector<CorrectionSpan> LookupTypingCorrectionSpans(
      absl::string_view key) const;
  std::optional<CorrectionMatch> LookupTypingCorrection(
      absl::string_view key) const;
  // True when the user deleted this correction. Inference must not offer it
  // again, even though history for the corrected spelling remains.
  bool IsTypingCorrectionDeleted(absl::string_view before,
                                 absl::string_view key,
                                 absl::string_view value) const;

  // The part of a commit that was undone, until it is known what remains of
  // the committed text. The owner drops it when that is no longer asked.
  struct SetAside {
    // The committed words.
    std::vector<Entry> words;
    // As they were to be learned. Only while the file is not taken in.
    std::vector<history_operation::LearnedEntry> entries;
    // The user deleted a word of it or committed one again. None of it is
    // learned then.
    bool dropped = false;
  };

  struct CommitReceipt : UserHistoryContents::CommitReceipt {
    // The contents that it can be undone in.
    uint64_t contents_generation = 0;
    // Set by RevertCommit().
    std::shared_ptr<SetAside> aside;
  };

  // Applies one part of a commit and adds what it changed to `receipt`.
  // `correction_revision` marks the corrections this commit changes, and tells
  // which parts belong together.
  // Returns true if LearnInferredCorrection learned its entries.
  bool Apply(const history_operation::CommitPart& part,
             uint32_t correction_revision, CommitReceipt& receipt);

  // True while the parts of a commit may be applied again to another history.
  // Every part must be given then, also one with no effect on this one.
  bool NeedsEveryPart() const;

  void Apply(const history_operation::AddWord& operation);
  // Returns true if an entry or an N-gram link was removed.
  bool Apply(history_operation::DeleteWord operation);
  void Apply(const history_operation::DeleteUnusedWords& operation);
  // Returns false if the correction has changed since the candidate was made.
  bool DeleteTypingCorrection(const converter::TypingCorrectionOrigin& origin);

  // Clears the typing corrections, and what is kept of files that cannot be
  // read. Returns false if it does not last after this server ends.
  bool ClearTypingCorrections();

  // Undoes a commit. An entry that no longer equals its image in `committed`
  // was changed by another field and stays. Returns what was undone, with the
  // entries as they were after the commit. `reverted` gets the images of the
  // restored entries. A commit from before the file was taken in stays.
  CommitReceipt RevertCommit(const CommitReceipt& receipt,
                             const EntryImages& committed,
                             uint32_t correction_revision,
                             EntryImages& reverted);

  // Learns again what remains of a commit undone by RevertCommit(). Does
  // nothing if an entry no longer equals its image in `reverted`: a deletion
  // or a later choice in another field wins. A cut word that is already stored
  // is counted only when nothing was registered since the commit.
  void RelearnRemaining(const CommitReceipt& undone,
                        absl::Span<const RemainingEntry> remaining,
                        const EntryImages& reverted,
                        uint64_t registration_generation);

  using ConstEntrySnapshot = internal::Snapshot<const Entry>;
  using UniqueLock = std::unique_lock<RecursiveMutex>;

  // Non-blocking version of Save. Also reads a file again that could not be
  // read before.
  void AsyncSave();

  // Reads a file again that could not be read, unless that was tried a short
  // while ago. Does not wait for the disk.
  void RetryReading();

  // Waits for the active task and completes any save requested after its
  // snapshot. Returns false if that save failed.
  bool Wait();

  // Clears the storage and internal data. This method is blocking. Returns
  // false if a file could not be removed.
  bool Clear();

  // Returns true if the syncer is running.
  bool IsSyncerRunning() const;

  // An asynchronous load replaces the in-memory history.
  bool IsLoading() const { return loading_.load(); }

  // Keep each learning update together when Save takes its snapshot.
  // Returns an empty lock during a load, when entries would be overwritten.
  UniqueLock AcquireLearningLock() const;

  // Returns a unique lock object for RAII-based locking.
  // Example:
  // {
  //   auto lock = AcquireUniqueLock();
  //   for (...) { auto snapshot = Lookup(...); }
  // }
  //
  // By explicitly acquiring the lock initially, the Mutex lock inside
  // the for-loop is skipped due to the recursive call, resulting in better
  // performance on the same thread.
  UniqueLock AcquireUniqueLock() const;

  // Saves the user history to the local disk. This method is blocking.
  bool Save();

  // Iterates the all entries in LRU order.
  // `func` is the callback. When `func` returns false, stops the iteration.
  void ForEach(absl::FunctionRef<bool(uint64_t, const Entry&)> func) const;

  // Returns true if `fp` exists in the storage.
  bool Contains(uint64_t fp) const { return static_cast<bool>(Lookup(fp)); }

  // Counts registrations, including direct additions outside Finish. A
  // rollback only restores entries in place and does not register words.
  uint64_t registration_generation() const {
    auto lock = AcquireUniqueLock();
    return contents_->registration_generation();
  }

  // Lookup the immutable entry associated with `fp`.
  // LRU order is not updated.
  ConstEntrySnapshot Lookup(uint64_t fp) const;

  // Defines the wrapper of Contains/Lookup that
  // accept arbitrary `args`. Fingerprint(args) must be defined.
#define DEFINE_FP_WRAPPER(Method, RetType)                   \
  template <typename... Args>                                \
  inline RetType Method(Args&&... args) const {              \
    return Method(Fingerprint(std::forward<Args>(args)...)); \
  }

  DEFINE_FP_WRAPPER(Contains, bool);
  DEFINE_FP_WRAPPER(Lookup, ConstEntrySnapshot);

#undef DEFINE_FP_WRAPPER

  // Returns the LRU-head entry.
  ConstEntrySnapshot Head() const;

  // Returns the head->next entry.
  ConstEntrySnapshot HeadNext() const;

  // Returns null entry.
  // Useful to initialize snapshot with null variable.
  // auto snapshot = storage.NullEntry();
  // if (...) return snapshot;
  // snapshot = std::move(snapshot2);
  ConstEntrySnapshot NullEntry() const;

  // Finds the entry with linear search. Only top `size` elements are
  // searched. When the size is -1 (default) search all entries.
  ConstEntrySnapshot FindIf(
      absl::FunctionRef<bool(uint64_t, const Entry&)> func,
      int size = -1) const;

  // Returns true if the storage is empty.
  bool IsEmpty() const;

  // Returns fingerprints from various object.
  static uint64_t Fingerprint(absl::string_view key, absl::string_view value) {
    return UserHistoryContents::Fingerprint(key, value);
  }
  static uint64_t Fingerprint(const Entry& entry) {
    return UserHistoryContents::Fingerprint(entry);
  }

 private:
  friend class UserHistoryStorageTestPeer;

  using FileState = storage::EncryptedStringStorage::State;

  // The file that records that the user cleared the typing corrections while
  // the history could not be read. Holds only the id of that clear.
  struct ClearMark {
    enum State { kNone, kFound, kWrong, kUnavailable } state = kUnavailable;
    uint64_t id = 0;
  };
  ClearMark ReadClearMark() const;
  bool WriteClearMark(uint64_t id) const;
  // Removes the mark if the saved contents include its clear.
  void RemoveAppliedClearMark(uint64_t saved_clear);

  // Drops the contents and reads the file. Only for a new storage.
  bool Load();
  // Non-blocking version of Load().
  void AsyncLoad();
  void PrepareLoad();

  // Reads the file and takes it in with the operations kept so far. `start`
  // only finds what the file is: a storage that is not used must not change
  // it. Returns true if the history was taken in.
  bool TakeIn(bool start);
  // Applies the operations to `history` and uses it from now on.
  bool TakeInLoaded(const user_history_predictor::UserHistory& history,
                    const ClearMark& mark, uint64_t reading);
  // Goes on with the contents in memory, as there is nothing to read.
  bool TakeInNothing(const ClearMark& mark, uint64_t reading);

  // The functions below need the lock.
  void Record(history_operation::Operation operation);
  void StartReadingAgain(bool at_once);
  bool IsUnreadable() const {
    return !taken_in_ && file_state_ == FileState::kUnavailable;
  }
  // Looked broken once. It may have been read while it was being written.
  bool LooksBroken() const {
    return !taken_in_ && file_state_ == FileState::kSuspected;
  }
  // Drops each SetAside that `drops` returns true for.
  void DropSetAside(absl::FunctionRef<bool(const SetAside&)> drops);

  // A change alone does not make Wait() save: the save must be requested.
  std::atomic<bool> save_requested_ = false;

  // Sets true to cancel the syncer threads.
  std::atomic<bool> canceled_ = false;

  std::atomic<bool> loading_ = false;
  mutable TaskManager task_manager_;

  // Reading again must not hold up saving or typing when the disk does not
  // respond.
  std::atomic<bool> reading_again_ = false;
  TaskManager reader_;

  // One save at a time. Taken before `mutex_`.
  absl::Mutex save_mutex_;

  mutable RecursiveMutex mutex_;
  // The members below are guarded by `mutex_`.
  std::unique_ptr<UserHistoryContents> contents_;
  // The contents include those of the file, or are to replace them.
  bool taken_in_ = false;
  // What the file was when it was last read. Until `taken_in_`.
  FileState file_state_ = FileState::kUnavailable;
  absl::Time next_reading_ = absl::InfinitePast();
  // Kept until `taken_in_`.
  OperationLog log_;
  // Changes when a reading that has begun must not be used.
  uint64_t reading_ = 0;
  // Changes when the contents are replaced by others.
  uint64_t contents_generation_ = 0;
  std::vector<std::weak_ptr<SetAside>> set_aside_;
  // The id in the mark on the disk, to remove it once it is of no use.
  std::optional<uint64_t> clear_mark_;
  // To be written into a mark whose contents were wrong.
  std::optional<uint64_t> new_clear_mark_;
  // Files that Clear() could not remove.
  bool erase_again_ = false;

  // Called each time the operations were applied without the lock.
  std::function<void()> while_applying_for_test_;

  // Has its own lock. Taken after `mutex_`.
  std::unique_ptr<storage::EncryptedStringStorage> file_;
  const std::string clear_mark_file_;
};
}  // namespace mozc::prediction

#endif  // MOZC_PREDICTION_USER_HISTORY_STORAGE_H_
