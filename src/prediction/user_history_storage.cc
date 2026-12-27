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

#include "prediction/user_history_storage.h"

#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <variant>
#include <vector>

#include "absl/algorithm/container.h"
#include "absl/functional/function_ref.h"
#include "absl/log/log.h"
#include "absl/random/random.h"
#include "absl/status/status.h"
#include "absl/strings/numbers.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_format.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/time.h"
#include "absl/types/span.h"
#include "base/clock.h"
#include "base/config_file_stream.h"
#include "base/conversion_revision.h"
#include "base/file_util.h"
#include "base/random.h"
#include "base/stored_file.h"
#include "converter/typing_correction_origin.h"
#include "prediction/user_history_contents.h"
#include "prediction/user_history_operation.h"
#include "prediction/user_history_predictor.pb.h"
#include "storage/encrypted_string_storage.h"

namespace mozc::prediction {

namespace {

// File name for the history
constexpr absl::string_view kFileName = "user://.history.db";
constexpr absl::string_view kClearMarkSuffix = ".cleared";
// The id in hexadecimal digits.
constexpr size_t kClearMarkSize = 16;

constexpr absl::Duration kReadingInterval = absl::Seconds(30);

uint64_t MakeClearId() {
  Random random;
  return absl::Uniform<uint64_t>(absl::IntervalClosed, random, 1,
                                 std::numeric_limits<uint64_t>::max());
}

void ApplyTo(UserHistoryContents& contents,
             const history_operation::Operation& operation) {
  std::visit([&](const auto& o) { contents.Apply(o); }, operation);
}

bool IsSameWord(const UserHistoryStorage::Entry& entry, absl::string_view key,
                absl::string_view value) {
  return entry.key() == key && entry.value() == value;
}
}  // namespace

UserHistoryStorage::UserHistoryStorage(absl::string_view filename)
    : contents_(std::make_unique<UserHistoryContents>()),
      file_(std::make_unique<storage::EncryptedStringStorage>(filename)),
      clear_mark_file_(absl::StrCat(filename, kClearMarkSuffix)) {
  AsyncLoad();
}

UserHistoryStorage::UserHistoryStorage()
    : UserHistoryStorage::UserHistoryStorage(
          ConfigFileStream::GetFileName(kFileName)) {}

UserHistoryStorage::~UserHistoryStorage() {
  // Stops the loading threads immediately.
  canceled_ = true;
  task_manager_.Wait();
  reader_.Wait();
  canceled_ = false;

  bool unreadable;
  bool has_operations;
  {
    auto lock = AcquireUniqueLock();
    unreadable = IsUnreadable();
    has_operations = !log_.empty();
  }
  // The last chance to take the file in. A file that looks broken only now may
  // be a good one, so it is not read twice.
  if (unreadable && (!has_operations || !TakeIn(/*start=*/false))) return;

  // Call Saves() just in case as the internal data may be updated while syncer
  // thread is running.
  Save();
}

bool UserHistoryStorage::Wait() {
  task_manager_.Wait();
  // Clear and destruction handle the final contents themselves.
  return canceled_ || !save_requested_ || Save();
}

bool UserHistoryStorage::IsSyncerRunning() const {
  return task_manager_.IsRunning();
}

UserHistoryStorage::UniqueLock UserHistoryStorage::AcquireUniqueLock() const {
  return UniqueLock(mutex_);
}

UserHistoryStorage::UniqueLock UserHistoryStorage::AcquireLearningLock() const {
  if (IsLoading()) return {};
  // Save releases this lock before serialization, encryption and disk I/O.
  return AcquireUniqueLock();
}

void UserHistoryStorage::AsyncSave() {
  {
    auto lock = AcquireLearningLock();
    if (!lock) return;
    if (IsUnreadable()) {
      StartReadingAgain(/*at_once=*/false);
      // Reports that the operations are not saved, without waiting.
      if (!log_.empty()) save_requested_ = true;
      return;
    }
    if (LooksBroken() && log_.empty()) StartReadingAgain(/*at_once=*/false);
    if (!contents_->changed() && log_.empty() && !erase_again_) return;
    // Coalesce requests until the next snapshot includes their changes.
    save_requested_ = true;
  }
  if (!IsSyncerRunning()) {
    task_manager_.Schedule([this] { Save(); });
  }
}

void UserHistoryStorage::RetryReading() {
  auto lock = AcquireLearningLock();
  if (lock && (IsUnreadable() || LooksBroken())) {
    StartReadingAgain(/*at_once=*/false);
  }
}

void UserHistoryStorage::StartReadingAgain(bool at_once) {
  if (at_once) next_reading_ = absl::InfinitePast();
  const absl::Time now = Clock::GetAbslTime();
  if (now < next_reading_ || reading_again_.exchange(true)) return;
  next_reading_ = now + kReadingInterval;
  // Without anything to save, a broken file is left where it is.
  reader_.Schedule([this, only_look = LooksBroken()] {
    if (TakeIn(/*start=*/only_look)) Save();
    reading_again_ = false;
  });
}

void UserHistoryStorage::PrepareLoad() {
  auto lock = AcquireUniqueLock();
  const uint64_t generation = contents_->registration_generation();
  contents_ = std::make_unique<UserHistoryContents>();
  contents_->set_registration_generation(generation + 1);
  file_ = std::make_unique<storage::EncryptedStringStorage>(file_->filename());
  taken_in_ = false;
  file_state_ = FileState::kUnavailable;
  log_.Clear();
  ++reading_;
  clear_mark_.reset();
  new_clear_mark_.reset();
  erase_again_ = false;
}

bool UserHistoryStorage::Load() {
  ConversionRevision::Change revision_change;
  PrepareLoad();
  return TakeIn(/*start=*/true);
}

void UserHistoryStorage::AsyncLoad() {
  if (IsSyncerRunning()) return;
  // Cover the queueing interval too. IsLoading() affects lookup eligibility.
  auto change = std::make_unique<ConversionRevision::Change>();
  if (loading_.exchange(true)) return;
  task_manager_.Schedule([this, change = std::move(change)]() mutable {
    PrepareLoad();
    TakeIn(/*start=*/true);
    loading_ = false;
    change.reset();
  });
}

bool UserHistoryStorage::TakeIn(bool start) {
  uint64_t reading;
  {
    auto lock = AcquireUniqueLock();
    if (taken_in_) return true;
    reading = reading_;
  }
  const ClearMark mark = ReadClearMark();
  if (mark.state == ClearMark::kUnavailable) {
    // A clear must not be forgotten. Once read, the file counts as in use and
    // could not be replaced by a new one, so it is not even read.
    auto lock = AcquireUniqueLock();
    if (reading != reading_) return taken_in_;
    file_state_ = FileState::kUnavailable;
    return false;
  }
  user_history_predictor::UserHistory history;
  std::string unused;
  const FileState state = file_->Read(&unused, [&](absl::string_view contents) {
    return history.ParseFromString(contents);
  });
  {
    auto lock = AcquireUniqueLock();
    if (reading != reading_) return taken_in_;
    // If taking in stops halfway, the file is to be read again.
    file_state_ = state == FileState::kLoaded ? FileState::kUnavailable : state;
  }
  switch (state) {
    case FileState::kLoaded:
      return TakeInLoaded(history, mark, reading);
    case FileState::kMissing:
    case FileState::kBroken:
      return !start && TakeInNothing(mark, reading);
    case FileState::kSuspected:
    case FileState::kUnavailable:
      break;
  }
  return false;
}

bool UserHistoryStorage::TakeInLoaded(
    const user_history_predictor::UserHistory& history, const ClearMark& mark,
    uint64_t reading) {
  // A mark with wrong contents clears once, under an id of its own.
  const uint64_t clear_id =
      mark.state == ClearMark::kWrong ? MakeClearId() : mark.id;
  const auto make = [&]() -> std::unique_ptr<UserHistoryContents> {
    auto contents = std::make_unique<UserHistoryContents>();
    if (!contents->Load(history, [this] { return canceled_.load(); })) {
      return nullptr;
    }
    if (mark.state != ClearMark::kNone &&
        clear_id != contents->applied_clear()) {
      contents->Apply(history_operation::ClearCorrections{.id = clear_id});
      // Saved with the next change. Until then every start does the same.
      contents->set_changed(false);
    }
    return contents;
  };

  // Operations are applied without the lock, so that typing goes on.
  constexpr int kMaxTrials = 3;
  for (int trial = 0;; ++trial) {
    std::unique_ptr<UserHistoryContents> contents = make();
    if (!contents) return false;

    auto lock = AcquireUniqueLock();
    if (reading != reading_) return taken_in_;
    size_t applied = 0;
    if (trial < kMaxTrials) {
      const uint64_t version = log_.version();
      const std::vector<history_operation::Operation> operations(
          log_.operations().begin(), log_.operations().end());
      lock.unlock();
      for (const auto& operation : operations) ApplyTo(*contents, operation);
      applied = operations.size();
      if (while_applying_for_test_) while_applying_for_test_();
      lock.lock();
      if (reading != reading_) return taken_in_;
      if (version != log_.version()) continue;
    }
    for (size_t i = applied; i < log_.operations().size(); ++i) {
      ApplyTo(*contents, log_.operations()[i]);
    }

    contents->set_changed(!log_.empty());
    contents->set_registration_generation(contents_->registration_generation() +
                                          1);
    ConversionRevision::Change revision_change;
    contents_ = std::move(contents);
    ++contents_generation_;
    if (!clear_mark_ && mark.state != ClearMark::kNone) {
      clear_mark_ = clear_id;
      if (mark.state == ClearMark::kWrong) new_clear_mark_ = clear_id;
    }
    taken_in_ = true;
    log_.Clear();
    ++reading_;
    return true;
  }
}

bool UserHistoryStorage::TakeInNothing(const ClearMark& mark,
                                       uint64_t reading) {
  bool broken;
  bool cleared = mark.state != ClearMark::kNone;
  {
    auto lock = AcquireUniqueLock();
    broken = file_state_ == FileState::kBroken;
    cleared |= log_.HasClear();
  }
  bool erase_again = false;
  if (broken && cleared) {
    // What the user cleared must not be kept under another name.
    erase_again = !file_->Erase();
  } else if (!file_->PrepareForNew()) {
    auto lock = AcquireUniqueLock();
    if (reading == reading_) file_state_ = FileState::kUnavailable;
    return false;
  }

  auto lock = AcquireUniqueLock();
  if (reading != reading_) return taken_in_;
  ConversionRevision::Change revision_change;
  // Cleared in the meantime.
  if (!cleared && log_.HasClear()) erase_again = !file_->EraseBroken();
  erase_again_ |= erase_again;
  if (!clear_mark_ && mark.state != ClearMark::kNone) {
    clear_mark_ = mark.id;
    if (mark.state == ClearMark::kWrong) {
      new_clear_mark_ = clear_mark_ = MakeClearId();
    }
    contents_->set_applied_clear(*clear_mark_);
  }
  // The operations made these contents from nothing.
  taken_in_ = true;
  log_.Clear();
  ++reading_;
  return true;
}

UserHistoryStorage::ClearMark UserHistoryStorage::ReadClearMark() const {
  const FileReading reading = ReadStoredFile(clear_mark_file_, kClearMarkSize);
  switch (reading.result) {
    case FileReading::kMissing:
      return {.state = ClearMark::kNone};
    case FileReading::kUnavailable:
      return {.state = ClearMark::kUnavailable};
    case FileReading::kTooLarge:
      return {.state = ClearMark::kWrong};
    case FileReading::kRead:
      break;
  }
  uint64_t id = 0;
  if (reading.contents.size() != kClearMarkSize ||
      !absl::SimpleHexAtoi(reading.contents, &id) || id == 0) {
    return {.state = ClearMark::kWrong};
  }
  return {.state = ClearMark::kFound, .id = id};
}

bool UserHistoryStorage::WriteClearMark(uint64_t id) const {
  const absl::Status s =
      ReplaceStoredFile(clear_mark_file_, absl::StrFormat("%016x", id));
  if (!s.ok())
    LOG(ERROR) << "Cannot record that the learning is cleared: " << s;
  return s.ok();
}

void UserHistoryStorage::RemoveAppliedClearMark(uint64_t saved_clear) {
  auto lock = AcquireUniqueLock();
  if (clear_mark_ != saved_clear) return;
  // One that stays is ignored, as it has the same id.
  if (FileUtil::UnlinkIfExists(clear_mark_file_).ok()) clear_mark_.reset();
}

bool UserHistoryStorage::Save() {
  absl::MutexLock save_lock(save_mutex_);
  {
    auto lock = AcquireUniqueLock();
    // Preserve changes made after this snapshot for the next save.
    save_requested_ = false;
    if (!contents_->changed() && log_.empty() && !erase_again_) return true;
    if (IsUnreadable()) {
      if (log_.empty()) return true;
      save_requested_ = true;
      return false;
    }
  }
  // Only a file that is missing or looks broken is still to be read here.
  if (!TakeIn(/*start=*/false)) {
    LOG(ERROR) << "Not saved: the user history cannot be read";
    save_requested_ = true;
    return false;
  }

  user_history_predictor::UserHistory proto;
  std::optional<uint64_t> new_clear_mark;
  bool erase_again;
  {
    auto lock = AcquireUniqueLock();
    if (!contents_->changed() && !erase_again_) return true;
    contents_->set_changed(false);
    proto = contents_->ToProto();
    new_clear_mark = new_clear_mark_;
    erase_again = erase_again_;
  }
  const auto failed = [this] {
    auto lock = AcquireUniqueLock();
    contents_->set_changed(true);
    save_requested_ = true;
    return false;
  };

  // Before the contents: if the server stops in between, the next one clears
  // again only what was already cleared.
  if (new_clear_mark) {
    if (!WriteClearMark(*new_clear_mark)) return failed();
    auto lock = AcquireUniqueLock();
    new_clear_mark_.reset();
  }

  std::string output;
  if (!proto.AppendToString(&output)) {
    LOG(ERROR) << "AppendToString failed";
    return failed();
  }

  // Remove the storage file when proto is empty because
  // storing empty file causes an error.
  if (output.empty()) {
    if (!FileUtil::UnlinkIfExists(std::string(file_->filename())).ok()) {
      return failed();
    }
  } else if (!file_->Save(output)) {
    LOG(ERROR) << "Can't save user history data.";
    return failed();
  }
  RemoveAppliedClearMark(proto.applied_clear());

  if (erase_again) {
    if (!file_->EraseBroken()) return failed();
    auto lock = AcquireUniqueLock();
    erase_again_ = false;
  }
  return true;
}

bool UserHistoryStorage::Clear() {
  ConversionRevision::Change revision_change;
  canceled_ = true;
  task_manager_.Wait();
  canceled_ = false;
  // No save that has begun may bring the old contents back.
  absl::MutexLock save_lock(save_mutex_);
  auto lock = AcquireUniqueLock();
  const uint64_t generation = contents_->registration_generation();
  contents_ = std::make_unique<UserHistoryContents>();
  contents_->set_registration_generation(generation);
  ++contents_generation_;
  log_.Clear();
  DropSetAside([](const SetAside&) { return true; });

  // Whatever the file is, it is not wanted any more. A reading that has begun
  // is not used.
  ++reading_;
  taken_in_ = true;
  erase_again_ = !file_->Erase();
  const bool mark_removed =
      FileUtil::UnlinkIfExists(clear_mark_file_).ok() &&
      FileUtil::UnlinkIfExists(TemporaryFilePath(clear_mark_file_)).ok();
  if (mark_removed) {
    clear_mark_.reset();
    new_clear_mark_.reset();
  } else {
    // It must not clear what is learned from now on.
    if (!clear_mark_) new_clear_mark_ = clear_mark_ = MakeClearId();
    contents_->set_applied_clear(*clear_mark_);
  }
  const bool done = mark_removed && !erase_again_;
  contents_->set_changed(!done);
  return done;
}

bool UserHistoryStorage::ClearTypingCorrections() {
  ConversionRevision::Change revision_change;
  Wait();
  history_operation::ClearCorrections clear;
  {
    auto lock = AcquireUniqueLock();
    if (!taken_in_ && file_state_ != FileState::kMissing) {
      clear.id = MakeClearId();
      clear_mark_ = clear.id;
      new_clear_mark_.reset();
    }
    contents_->Apply(clear);
    Record(clear);
  }
  // Without a mark, the corrections are gone once the file is saved.
  bool done = clear.id == 0 ? Save() : WriteClearMark(clear.id);
  // Files that cannot be read may hold corrections too.
  done &= file_->EraseBroken();
  auto lock = AcquireUniqueLock();
  if (IsUnreadable()) StartReadingAgain(/*at_once=*/true);
  return done;
}

std::vector<UserHistoryStorage::CorrectionSpan>
UserHistoryStorage::LookupTypingCorrectionSpans(absl::string_view key) const {
  auto lock = AcquireUniqueLock();
  return contents_->LookupTypingCorrectionSpans(key);
}

std::optional<UserHistoryStorage::CorrectionMatch>
UserHistoryStorage::LookupTypingCorrection(absl::string_view key) const {
  auto lock = AcquireUniqueLock();
  return contents_->LookupTypingCorrection(key);
}

bool UserHistoryStorage::IsTypingCorrectionDeleted(
    absl::string_view before, absl::string_view key,
    absl::string_view value) const {
  auto lock = AcquireUniqueLock();
  return contents_->IsTypingCorrectionDeleted(before, key, value);
}

void UserHistoryStorage::Record(history_operation::Operation operation) {
  if (!taken_in_) log_.Add(std::move(operation));
}

void UserHistoryStorage::DropSetAside(
    absl::FunctionRef<bool(const SetAside&)> drops) {
  std::erase_if(set_aside_, [&](const std::weak_ptr<SetAside>& weak) {
    const std::shared_ptr<SetAside> aside = weak.lock();
    if (!aside) return true;
    aside->dropped |= drops(*aside);
    return aside->dropped;
  });
}

bool UserHistoryStorage::NeedsEveryPart() const {
  auto lock = AcquireUniqueLock();
  return !taken_in_;
}

bool UserHistoryStorage::Apply(const history_operation::CommitPart& part,
                               uint32_t correction_revision,
                               CommitReceipt& receipt) {
  ConversionRevision::Change revision_change;
  auto lock = AcquireUniqueLock();
  receipt.contents_generation = contents_generation_;
  const bool learned = contents_->Apply(part, correction_revision, receipt);
  // A choice made of an old candidate is not accepted. The revision cannot be
  // checked later.
  const auto* confirm =
      std::get_if<history_operation::ConfirmStoredCorrection>(&part);
  if (taken_in_) {
    // Nothing to apply again.
  } else if (!confirm) {
    log_.AddPart(correction_revision, part);
  } else if (receipt.typing_correction) {
    history_operation::ConfirmStoredCorrection accepted = *confirm;
    accepted.stem = contents_->GetCorrectedStem(confirm->origin.source);
    log_.AddPart(correction_revision, std::move(accepted));
  }
  DropSetAside([&receipt](const SetAside& aside) {
    return absl::c_any_of(receipt.entries, [&aside](const auto& entry) {
      const Entry& before = std::get<2>(entry);
      return absl::c_any_of(aside.words, [&before](const Entry& word) {
        return IsSameWord(word, before.key(), before.value());
      });
    });
  });
  return learned;
}

void UserHistoryStorage::Apply(const history_operation::AddWord& operation) {
  ConversionRevision::Change revision_change;
  auto lock = AcquireUniqueLock();
  contents_->Apply(operation);
  Record(operation);
  DropSetAside([&operation](const SetAside& aside) {
    return absl::c_any_of(aside.words, [&operation](const Entry& word) {
      return IsSameWord(word, operation.key, operation.value);
    });
  });
}

bool UserHistoryStorage::Apply(history_operation::DeleteWord operation) {
  ConversionRevision::Change revision_change;
  auto lock = AcquireUniqueLock();
  const Entry* entry = contents_->entries().LookupWithoutInsert(
      Fingerprint(operation.key, operation.value));
  operation.was_known = entry && !entry->removed();
  const bool deleted = contents_->Apply(operation);
  DropSetAside([&operation](const SetAside& aside) {
    // Deleting a word deletes the longer ones made of it too.
    return absl::c_any_of(aside.words, [&operation](Entry word) {
      return IsSameWord(word, operation.key, operation.value) ||
             UserHistoryContents::RemoveEntryWithInnerSegment(
                 operation.key, operation.value, word);
    });
  });
  Record(std::move(operation));
  return deleted;
}

void UserHistoryStorage::Apply(
    const history_operation::DeleteUnusedWords& operation) {
  ConversionRevision::Change revision_change;
  auto lock = AcquireUniqueLock();
  contents_->Apply(operation);
  Record(operation);
  DropSetAside([](const SetAside&) { return true; });
}

bool UserHistoryStorage::DeleteTypingCorrection(
    const converter::TypingCorrectionOrigin& origin) {
  ConversionRevision::Change revision_change;
  auto lock = AcquireUniqueLock();
  std::optional<history_operation::DeleteCorrection> operation =
      contents_->MakeDeleteCorrection(origin);
  if (!operation) return false;
  contents_->Apply(*operation);
  Record(*std::move(operation));
  return true;
}

UserHistoryStorage::CommitReceipt UserHistoryStorage::RevertCommit(
    const CommitReceipt& receipt, const EntryImages& committed,
    uint32_t correction_revision, EntryImages& reverted) {
  ConversionRevision::Change revision_change;
  auto lock = AcquireUniqueLock();
  CommitReceipt undone;
  undone.contents_generation = contents_generation_;
  undone.aside = std::make_shared<SetAside>();
  // The receipt compares with contents that are not used any more.
  if (receipt.contents_generation != contents_generation_) return undone;

  static_cast<UserHistoryContents::CommitReceipt&>(undone) =
      contents_->RevertCommit(receipt, committed, correction_revision,
                              reverted);
  SetAside& aside = *undone.aside;
  if (!taken_in_) {
    OperationLog::Kept kept;
    for (const auto& [unused_key, unused_value, before] : receipt.entries) {
      const uint64_t fp = Fingerprint(before);
      if (!reverted.contains(fp)) kept.words.insert(fp);
    }
    kept.link = receipt.history_entry &&
                !reverted.contains(Fingerprint(*receipt.history_entry));
    kept.correction = receipt.typing_correction && !undone.typing_correction;
    aside.entries = log_.Withdraw(correction_revision, kept);
  }
  for (const auto& [unused_key, unused_value, entry] : undone.entries) {
    aside.words.push_back(entry);
  }
  for (const auto& entry : aside.entries) {
    Entry& word = aside.words.emplace_back();
    word.set_key(entry.key);
    word.set_value(entry.value);
    word.mutable_inner_segment_boundary()->Assign(
        entry.inner_segment_boundary.begin(),
        entry.inner_segment_boundary.end());
  }
  set_aside_.push_back(undone.aside);
  return undone;
}

void UserHistoryStorage::RelearnRemaining(
    const CommitReceipt& undone, absl::Span<const RemainingEntry> remaining,
    const EntryImages& reverted, uint64_t registration_generation) {
  ConversionRevision::Change revision_change;
  auto lock = AcquireUniqueLock();
  if (!undone.aside || undone.aside->dropped) return;

  const bool same_contents = undone.contents_generation == contents_generation_;
  const bool count_existing =
      !same_contents ||
      registration_generation == contents_->registration_generation();
  if (same_contents) {
    if (!contents_->Equals(reverted)) return;
    contents_->RelearnRemaining(remaining, count_existing);
    if (taken_in_) return;
  }

  // For the history read later, or the one taken in since the undo.
  history_operation::RelearnRemaining operation{.count_existing =
                                                    count_existing};
  for (const RemainingEntry& entry : remaining) {
    if (const auto* cut = std::get_if<history_operation::AddCutWord>(&entry)) {
      operation.remaining.push_back(*cut);
      continue;
    }
    const Entry& whole = std::get<Entry>(entry);
    const auto it =
        absl::c_find_if(undone.aside->entries, [&whole](const auto& learned) {
          return learned.key == whole.key() && learned.value == whole.value();
        });
    if (it != undone.aside->entries.end()) operation.remaining.push_back(*it);
  }
  if (operation.remaining.empty()) return;
  if (taken_in_) {
    contents_->Apply(operation);
  } else {
    Record(std::move(operation));
  }
}

void UserHistoryStorage::ForEach(
    absl::FunctionRef<bool(uint64_t fp, const Entry& entry)> func) const {
  auto lock = AcquireUniqueLock();

  for (const UserHistoryContents::DicElement& elm : contents_->entries()) {
    if (!func(elm.key, elm.value)) {
      break;
    }
  }
}

UserHistoryStorage::ConstEntrySnapshot UserHistoryStorage::Lookup(
    uint64_t fp) const {
  auto lock = AcquireUniqueLock();
  return ConstEntrySnapshot(contents_->entries().LookupWithoutInsert(fp),
                            std::move(lock));
}

UserHistoryStorage::ConstEntrySnapshot UserHistoryStorage::Head() const {
  auto lock = AcquireUniqueLock();
  const UserHistoryContents::DicElement* elm = contents_->entries().Head();
  return ConstEntrySnapshot(elm ? &elm->value : nullptr, std::move(lock));
}

UserHistoryStorage::ConstEntrySnapshot UserHistoryStorage::HeadNext() const {
  auto lock = AcquireUniqueLock();
  const UserHistoryContents::DicElement* elm = contents_->entries().Head();
  return ConstEntrySnapshot((elm && elm->next) ? &elm->next->value : nullptr,
                            std::move(lock));
}

UserHistoryStorage::ConstEntrySnapshot UserHistoryStorage::NullEntry() const {
  auto lock = AcquireUniqueLock();
  return ConstEntrySnapshot(nullptr, std::move(lock));
}

UserHistoryStorage::ConstEntrySnapshot UserHistoryStorage::FindIf(
    absl::FunctionRef<bool(uint64_t, const Entry&)> func, int size) const {
  auto lock = AcquireUniqueLock();

  if (size < 0) size = contents_->entries().Size();

  for (const UserHistoryContents::DicElement& elm : contents_->entries()) {
    if (size-- <= 0) break;
    if (func(elm.key, elm.value)) {
      return ConstEntrySnapshot(&elm.value, std::move(lock));
    }
  }

  return ConstEntrySnapshot(nullptr, std::move(lock));
}

bool UserHistoryStorage::IsEmpty() const {
  auto lock = AcquireUniqueLock();
  return contents_->entries().empty();
}

}  // namespace mozc::prediction
