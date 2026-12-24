// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "storage/lru_storage_file.h"

#include <sys/stat.h>
#include <unistd.h>

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <utility>

#include "absl/log/log.h"
#include "absl/status/status.h"
#include "absl/strings/str_cat.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/time.h"
#include "base/clock.h"
#include "base/stored_file.h"
#include "storage/lru_storage.h"

namespace mozc::storage {
namespace {

constexpr size_t kMaxFileSize = 64 << 20;
constexpr absl::Duration kInterval = absl::Seconds(30);

// The result of a check can be old when it is used.
bool HasContents(const std::string& path) {
  struct stat info;
  return ::stat(path.c_str(), &info) == 0 && info.st_size != 0;
}

}  // namespace

LruStorageFile::LruStorageFile(std::string path, LruStorage::Format format,
                               bool has_pending)
    : path_(std::move(path)),
      pending_path_(has_pending ? absl::StrCat(path_, ".merge_pending") : ""),
      format_(format),
      pending_left_(has_pending) {
  Check(/*generation=*/0);
  OpenChecked([](LruStorage&) {});
}

bool LruStorageFile::Prepare(Remover remover) {
  if (!HasUnreadFile() && !erase_again_) return false;
  if (erase_again_) {
    const absl::Time now = Clock::GetAbslTime();
    if (now < next_trial_) return false;
    next_trial_ = now + kInterval;
    erase_again_ = !RemoveFiles();
    if (erase_again_) return false;
  }
  const bool changed = OpenChecked(remover);
  RequestCheck();
  return changed;
}

void LruStorageFile::RequestCheck() {
  if (!HasUnreadFile() || erase_again_) return;
  {
    absl::MutexLock lock(mutex_);
    const std::optional<Checked>& state =
        storage_.IsOpen() ? pending_state_ : state_;
    if (state && state->state != StoredFileJudge::kUnavailable) return;
  }
  const absl::Time now = Clock::GetAbslTime();
  if (now < next_trial_ || checking_) return;
  next_trial_ = now + kInterval;
  StartCheck();
}

bool LruStorageFile::PrepareAtTheEnd(Remover remover) {
  if (!HasUnreadFile() || erase_again_) return false;
  checker_.Wait();
  uint64_t generation;
  {
    absl::MutexLock lock(mutex_);
    generation = generation_;
  }
  Check(generation);
  {
    // There is no learning that needs a new file.
    absl::MutexLock lock(mutex_);
    if (state_ && state_->state != StoredFileJudge::kGood) state_.reset();
  }
  return OpenChecked(remover);
}

void LruStorageFile::StartCheck() {
  uint64_t generation;
  {
    absl::MutexLock lock(mutex_);
    generation = generation_;
  }
  checking_ = true;
  checker_.Schedule([this, generation] {
    Check(generation);
    checking_ = false;
  });
}

void LruStorageFile::Check(uint64_t generation) {
  // Outside the lock: a disk that does not respond must not stop typing.
  const FileReading reading = ReadStoredFile(path_, kMaxFileSize);
  FileReading pending{.result = FileReading::kMissing};
  if (!pending_path_.empty()) {
    pending = ReadStoredFile(pending_path_, kMaxFileSize);
  }
  const std::optional<LruStorage::Format> pending_format =
      LruStorage::ReadFormat(pending.contents);

  absl::MutexLock lock(mutex_);
  if (generation != generation_) return;
  state_ = {judge_.Judge(reading,
                         LruStorage::ReadFormat(reading.contents).has_value()),
            reading.identity};
  pending_state_ = {
      pending_judge_.Judge(
          pending, pending_format &&
                       pending_format->value_size == format_.value_size &&
                       pending_format->seed == format_.seed),
      pending.identity};
}

bool LruStorageFile::OpenChecked(Remover remover) {
  bool changed = false;
  if (!storage_.IsOpen()) {
    std::optional<Checked> state;
    {
      absl::MutexLock lock(mutex_);
      state = std::exchange(state_, std::nullopt);
    }
    if (!state || !OpenFile(*state)) return false;
    remover(storage_);
    changed = storage_.used_size() > 0;
  }
  if (pending_left_) {
    std::optional<Checked> state;
    {
      absl::MutexLock lock(mutex_);
      state = std::exchange(pending_state_, std::nullopt);
    }
    if (state) changed |= MergePending(*state, remover);
  }
  return changed;
}

bool LruStorageFile::OpenFile(const Checked& checked) {
  switch (checked.state) {
    case StoredFileJudge::kUnavailable:
      return false;
    case StoredFileJudge::kMissing:
      return !HasContents(path_) && Create();
    case StoredFileJudge::kBroken:
      if (!IsSameFile(path_, checked.identity)) return false;
      if (absl::Status s = MoveBrokenFileAside(path_); !s.ok()) {
        LOG(ERROR) << s;
        return false;
      }
      return Create();
    case StoredFileJudge::kGood:
      break;
  }
  if (!storage_.Open(path_.c_str())) return false;
  if (storage_.value_size() == format_.value_size &&
      storage_.size() == format_.size) {
    return true;
  }
  // Another version of the server made it in another format.
  storage_.Close();
  return Create();
}

bool LruStorageFile::Create() {
  return LruStorage::CreateStorageFile(path_.c_str(), format_.value_size,
                                       format_.size, format_.seed) &&
         storage_.Open(path_.c_str());
}

bool LruStorageFile::MergePending(const Checked& checked, Remover remover) {
  switch (checked.state) {
    case StoredFileJudge::kUnavailable:
      return false;
    case StoredFileJudge::kMissing:
      if (HasContents(pending_path_)) return false;
      ::unlink(pending_path_.c_str());  // An empty one.
      pending_left_ = false;
      return false;
    case StoredFileJudge::kBroken:
      if (!IsSameFile(pending_path_, checked.identity)) return false;
      if (absl::Status s = MoveBrokenFileAside(pending_path_); !s.ok()) {
        LOG(ERROR) << s;
        return false;
      }
      pending_left_ = false;
      return false;
    case StoredFileJudge::kGood:
      break;
  }
  {
    LruStorage pending;
    if (!pending.Open(pending_path_.c_str())) return false;
    remover(pending);
    if (!storage_.Merge(pending)) return false;
  }
  // It must not be merged again: that would bring back what is deleted later.
  if (::unlink(pending_path_.c_str()) != 0 &&
      ::truncate(pending_path_.c_str(), 0) != 0) {
    LOG(ERROR) << "cannot remove " << pending_path_;
  }
  pending_left_ = false;
  return true;
}

bool LruStorageFile::Erase() {
  {
    absl::MutexLock lock(mutex_);
    ++generation_;
    state_.reset();
    pending_state_.reset();
    judge_ = StoredFileJudge();
    pending_judge_ = StoredFileJudge();
  }
  // The file in use is cleared in place. A failure closes the storage.
  if (storage_.IsOpen()) storage_.Clear();
  erase_again_ = !RemoveFiles();
  next_trial_ = absl::InfinitePast();
  return !erase_again_;
}

bool LruStorageFile::RemoveFiles() {
  bool removed = true;
  const auto remove = [&removed](const std::string& path) {
    const absl::Status status = RemoveStoredFile(path);
    if (status.ok()) return true;
    LOG(ERROR) << status;
    removed = false;
    return false;
  };
  if (!storage_.IsOpen() && remove(path_)) {
    // The next learning makes a new one without waiting for a check.
    absl::MutexLock lock(mutex_);
    state_ = {StoredFileJudge::kMissing, {}};
  }
  remove(TemporaryFilePath(path_));
  remove(BrokenFilePath(path_));
  if (!pending_path_.empty()) {
    if (remove(pending_path_)) pending_left_ = false;
    remove(BrokenFilePath(pending_path_));
  }
  return removed;
}

void LruStorageFile::TakeOver(const LruStorageFile& previous) {
  // The user cleared the file, but it is still there.
  if (previous.erase_again_ && !previous.storage_.IsOpen()) Erase();
}

}  // namespace mozc::storage
