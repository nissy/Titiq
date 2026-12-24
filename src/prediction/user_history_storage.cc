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

#include <algorithm>
#include <atomic>
#include <bitset>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <variant>
#include <vector>

#include "absl/algorithm/container.h"
#include "absl/base/nullability.h"
#include "absl/container/flat_hash_map.h"
#include "absl/container/flat_hash_set.h"
#include "absl/functional/any_invocable.h"
#include "absl/functional/function_ref.h"
#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/strings/escaping.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_join.h"
#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "base/config_file_stream.h"
#include "base/file_util.h"
#include "base/hash.h"
#include "base/strings/unicode.h"
#include "base/util.h"
#include "converter/inner_segment.h"
#include "converter/typing_correction_origin.h"
#include "prediction/user_history_operation.h"
#include "prediction/user_history_predictor.pb.h"
#include "storage/encrypted_string_storage.h"
#include "storage/lru_cache.h"

namespace mozc::prediction {

namespace {

// Uses '\t' as a key/value delimiter
constexpr absl::string_view kDelimiter = "\t";

// On-memory LRU cache size.
// Typically memory/storage footprint becomes kLruCacheSize * 70 bytes.
// Note that actual entries serialized to the disk may be smaller
// than this size.
constexpr size_t kLruCacheSize = 10000;

// Maximum size of next_entries
constexpr size_t kMaxNextEntriesSize = 6;

// File name for the history
constexpr absl::string_view kFileName = "user://.history.db";
}  // namespace

UserHistoryStorage::UserHistoryStorage(absl::string_view filename)
    : dic_(std::make_unique<DicCache>(kLruCacheSize)), file_(filename) {
  AsyncLoad();
}

UserHistoryStorage::UserHistoryStorage()
    : UserHistoryStorage::UserHistoryStorage(
          ConfigFileStream::GetFileName(kFileName)) {}

UserHistoryStorage::~UserHistoryStorage() {
  if (IsSyncerRunning()) {
    // Stops the loading thread immediately.
    canceled_ = true;
    Wait();
  }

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

UserHistoryStorage::UniqueLock UserHistoryStorage::AcquireLearningLock() const {
  if (IsLoading()) return {};
  // Save releases this lock before serialization, encryption and disk I/O.
  return AcquireUniqueLock();
}

void UserHistoryStorage::AsyncSave() {
  {
    auto lock = AcquireLearningLock();
    if (!lock || !needs_sync_) return;
    // Coalesce requests until the next snapshot includes their changes.
    save_requested_ = true;
  }
  if (!IsSyncerRunning()) {
    task_manager_.Schedule([this] { Save(); });
  }
}

void UserHistoryStorage::AsyncLoad() {
  if (IsSyncerRunning() || loading_.exchange(true)) return;
  task_manager_.Schedule([this] {
    Load();
    loading_ = false;
  });
}

bool UserHistoryStorage::Clear() {
  canceled_ = true;
  Wait();
  canceled_ = false;
  auto lock = AcquireUniqueLock();
  dic_ = std::make_unique<DicCache>(kLruCacheSize);
  typing_corrections_.Clear();
  // Whatever the file is, it is not wanted any more.
  const bool erased = file_.Erase();
  file_ready_ = true;
  needs_sync_ = !erased;
  return erased;
}

bool UserHistoryStorage::Load() {
  {
    auto lock = AcquireUniqueLock();
    dic_->Clear();
    typing_corrections_.Clear();
    needs_sync_ = false;
    file_ready_ = false;
  }
  user_history_predictor::UserHistory proto;
  std::string input;
  if (file_.Read(&input, [&proto](absl::string_view contents) {
        return proto.ParseFromString(contents);
      }) != storage::EncryptedStringStorage::State::kLoaded) {
    LOG(ERROR) << "Can't load user history data.";
    return false;
  }

  MigrateNextEntries(&proto);

  file_ready_ = Load(std::move(proto));
  return file_ready_;
}

bool UserHistoryStorage::PrepareFile() {
  if (file_ready_) return true;
  using State = storage::EncryptedStringStorage::State;
  std::string unused;
  const State state = file_.Read(&unused, [](absl::string_view contents) {
    return user_history_predictor::UserHistory().ParseFromString(contents);
  });
  if ((state != State::kMissing && state != State::kBroken) ||
      !file_.PrepareForNew()) {
    LOG(ERROR) << "Not saved: the user history was not loaded";
    return false;
  }
  file_ready_ = true;
  return true;
}

bool UserHistoryStorage::Load(user_history_predictor::UserHistory&& proto) {
  // Enters syncer's critical section.
  auto lock = AcquireUniqueLock();

  ++registration_generation_;
  dic_->Clear();
  typing_corrections_.Clear();
  for (TypingCorrection& correction : *proto.mutable_typing_corrections()) {
    if (correction.targets().empty() && correction.has_target()) {
      auto* target = correction.add_targets();
      target->set_fingerprint(correction.target());
      target->set_key_suffix_bytes(correction.literal_suffix_bytes());
      if (correction.has_value_suffix_bytes())
        target->set_value_suffix_bytes(correction.value_suffix_bytes());
      // Legacy observations counted repeated manual edits as confirmations.
    }
    correction.clear_target();
    correction.clear_value_suffix_bytes();
    correction.clear_literal_suffix_bytes();
    correction.clear_observations();
    if (!correction.has_stem_selection()) {
      // A legacy compound and its stem shared one flag. The selected spelling
      // can only be recovered when there was no independently selectable
      // suffix.
      const bool ambiguous = std::any_of(
          correction.targets().begin(), correction.targets().end(),
          [](const auto& target) { return target.has_value_suffix_bytes(); });
      correction.set_stem_selection(correction.explicitly_selected() &&
                                            !ambiguous
                                        ? TypingCorrection::SELECTED
                                        : TypingCorrection::SUGGESTED);
    }
    correction.clear_explicitly_selected();
    typing_corrections_.Insert(correction.source(), correction);
  }

  // 1) After loading `dic_` no need to sync.
  // 2) When AsyncLoad is canceled, `dic_` has incomplete data,
  //    so must not be synced.
  needs_sync_ = false;

  for (Entry& entry : *proto.mutable_entries()) {
    if (canceled_) {
      LOG(ERROR) << "Loading thread is canceled";
      return false;
    }

    if (entry.value().empty() || entry.key().empty()) {
      continue;
    }
    // Workaround for b/116826494: Some garbled characters are suggested
    // from user history. This filters such entries.
    if (!Util::IsValidUtf8(entry.value())) {
      LOG(ERROR) << "Invalid UTF8 found in user history: "
                 << absl::BytesToHexString(entry.value());
      continue;
    }
    // conversion_freq is migrated to suggestion_freq.
    entry.set_suggestion_freq(
        std::max(entry.suggestion_freq(), entry.conversion_freq_deprecated()));
    entry.clear_conversion_freq_deprecated();
    // Avoid std::move() is called before Fingerprint.

    const uint64_t fp = Fingerprint(entry);
    dic_->Insert(fp, std::move(entry));
  }

  return true;
}

bool UserHistoryStorage::Save() {
  user_history_predictor::UserHistory proto;
  {
    // Enters syncer's critical section.
    auto lock = AcquireUniqueLock();

    // Preserve changes made after this snapshot for the next save.
    save_requested_ = false;
    if (!needs_sync_.exchange(false)) return true;
  }
  const auto failed = [this] {
    needs_sync_ = true;
    save_requested_ = true;
    return false;
  };
  if (!PrepareFile()) return failed();
  {
    auto lock = AcquireUniqueLock();
    needs_sync_ = false;
    for (const auto& item : typing_corrections_) {
      auto* saved = proto.add_typing_corrections();
      *saved = item.value;
      // Older clients can still read the preferred target. They would read a
      // deleted mapping as a live one, so omit it from the legacy fields.
      if (!saved->targets().empty() &&
          saved->stem_selection() != TypingCorrection::DELETED) {
        const auto& first = saved->targets(0);
        saved->set_target(first.fingerprint());
        saved->set_literal_suffix_bytes(first.key_suffix_bytes());
        if (first.has_value_suffix_bytes())
          saved->set_value_suffix_bytes(first.value_suffix_bytes());
        const bool selected =
            saved->stem_selection() == TypingCorrection::SELECTED;
        saved->set_explicitly_selected(selected);
        saved->set_observations(selected ? 2 : 1);
      }
    }
    absl::c_reverse(*proto.mutable_typing_corrections());
    proto.mutable_entries()->Reserve(dic_->Size());

    for (const DicElement& elm : *dic_) {
      if (proto.entries_size() >= kLruCacheSize) {
        break;
      }
      *proto.add_entries() = elm.value;
    }
  }

  // Reverse the contents to keep the LRU order when loading.
  absl::c_reverse(*proto.mutable_entries());

  std::string output;
  if (!proto.AppendToString(&output)) {
    LOG(ERROR) << "AppendToString failed";
    return failed();
  }

  // Remove the storage file when proto is empty because
  // storing empty file causes an error.
  if (output.empty()) {
    if (FileUtil::UnlinkIfExists(std::string(file_.filename())).ok())
      return true;
    return failed();
  }

  if (!file_.Save(output)) {
    LOG(ERROR) << "Can't save user history data.";
    return failed();
  }

  return true;
}

std::optional<UserHistoryStorage::CorrectionChange>
UserHistoryStorage::RecordTypingCorrection(
    absl::string_view before, absl::string_view key, absl::string_view value,
    uint32_t revert_id, size_t key_suffix_bytes,
    std::optional<size_t> value_suffix_bytes, bool explicitly_selected) {
  auto lock = AcquireUniqueLock();
  const uint64_t target = Fingerprint(key, value);
  const Entry* entry = dic_->LookupWithoutInsert(target);
  if (!entry || entry->removed() || entry->suggestion_freq() == 0)
    return std::nullopt;
  const uint64_t source = Fingerprint(before, "");
  const TypingCorrection* previous =
      typing_corrections_.LookupWithoutInsert(source);
  CorrectionChange change{source, std::nullopt};
  TypingCorrection correction;
  if (previous) change.previous = *previous;
  correction.set_source(source);
  auto* committed = correction.add_targets();
  committed->set_fingerprint(target);
  committed->set_key_suffix_bytes(key_suffix_bytes);
  if (value_suffix_bytes)
    committed->set_value_suffix_bytes(*value_suffix_bytes);
  correction.set_source_bytes(before.size());
  correction.set_stem_selection(explicitly_selected
                                    ? TypingCorrection::SELECTED
                                    : TypingCorrection::SUGGESTED);
  const auto current = ResolveTypingCorrection(correction);
  if (!current) return std::nullopt;
  // Compare stems even if the user hid the stem and retained its compounds.
  auto old = previous ? ResolveTypingCorrection(*previous) : std::nullopt;
  if (previous && previous->stem_selection() == TypingCorrection::DELETED) {
    TypingCorrection visible = *previous;
    visible.set_stem_selection(TypingCorrection::SUGGESTED);
    old = ResolveTypingCorrection(visible);
  }
  if (old && old->key == current->key && old->value == current->value) {
    if (!explicitly_selected)
      correction.set_stem_selection(previous->stem_selection());
    // Keep earlier spellings of this same corrected stem. Each still depends
    // on its live history entry, so removing an entry also removes its effect.
    for (const auto& other : previous->targets()) {
      const Entry* existing = dic_->LookupWithoutInsert(other.fingerprint());
      if (other.fingerprint() == target) {
        committed->set_compound_selection(other.compound_selection());
      } else if (existing && !existing->removed() &&
                 existing->suggestion_freq() != 0) {
        *correction.add_targets() = other;
      }
    }
  } else if (old && !explicitly_selected) {
    // A manual edit to a homophone is ordinary history for that spelling.
    if (!old->pending_confirmation_id) return std::nullopt;
    for (const auto& other : previous->targets()) {
      if (other.compound_selection() != TypingCorrection::SELECTED) continue;
      const Entry* entry = dic_->LookupWithoutInsert(other.fingerprint());
      if (entry && !entry->removed() && entry->suggestion_freq() != 0)
        return std::nullopt;
    }
  }
  correction.set_last_revert_id(revert_id);
  typing_corrections_.Insert(source, std::move(correction));
  needs_sync_ = true;
  return change;
}

std::optional<UserHistoryStorage::CorrectionMatch>
UserHistoryStorage::LookupTypingCorrection(absl::string_view key) const {
  auto lock = AcquireUniqueLock();
  if (typing_corrections_.empty()) return std::nullopt;
  const TypingCorrection* correction =
      typing_corrections_.LookupWithoutInsert(Fingerprint(key, ""));
  return correction ? ResolveTypingCorrection(*correction) : std::nullopt;
}

std::optional<UserHistoryStorage::CorrectionMatch>
UserHistoryStorage::ResolveTypingCorrection(const TypingCorrection& correction,
                                            absl::string_view continuation,
                                            bool incomplete_romaji) const {
  std::optional<CorrectionMatch> best;
  for (const auto& target : correction.targets()) {
    const Entry* entry = dic_->LookupWithoutInsert(target.fingerprint());
    if (!entry || entry->removed() || entry->suggestion_freq() == 0) continue;
    const absl::string_view key = entry->key();
    const absl::string_view value = entry->value();
    const size_t suffix = target.key_suffix_bytes();
    const size_t value_suffix =
        target.has_value_suffix_bytes() ? target.value_suffix_bytes() : suffix;
    if (suffix >= key.size() || value_suffix >= value.size() ||
        (suffix == 0) != (value_suffix == 0))
      continue;
    const auto key_tail = key.substr(key.size() - suffix);
    const auto value_tail = value.substr(value.size() - value_suffix);
    if ((!target.has_value_suffix_bytes() && key_tail != value_tail) ||
        (suffix &&
         (!Util::IsValidUtf8(key_tail) || !Util::IsValidUtf8(value_tail))))
      continue;
    const bool compound =
        target.compound_selection() != TypingCorrection::DELETED &&
        target.has_value_suffix_bytes() && suffix &&
        continuation.starts_with(key_tail);
    if (!compound && correction.stem_selection() == TypingCorrection::DELETED)
      continue;
    const size_t consumed = compound ? suffix : 0;
    const size_t observed = !compound && key_tail == value_tail &&
                                    continuation.starts_with(key_tail)
                                ? suffix
                                : 0;
    if (best && (best->consumed_suffix > consumed ||
                 (best->consumed_suffix == consumed &&
                  best->observed_literal_bytes >= observed)))
      continue;
    const bool stem_selected =
        correction.stem_selection() == TypingCorrection::SELECTED;
    const bool selected =
        compound ? target.compound_selection() == TypingCorrection::SELECTED ||
                       (incomplete_romaji && stem_selected)
                 : stem_selected;
    best = CorrectionMatch{
        std::string(compound ? key : key.substr(0, key.size() - suffix)),
        std::string(compound ? value
                             : value.substr(0, value.size() - value_suffix)),
        selected ? std::nullopt : std::optional(correction.last_revert_id()),
        suffix != 0 && !compound,
        {correction.source(), correction.last_revert_id(),
         compound ? std::optional(target.fingerprint()) : std::nullopt},
        consumed,
        observed};
    if (consumed == continuation.size()) break;
  }
  return best;
}

std::vector<UserHistoryStorage::CorrectionSpan>
UserHistoryStorage::LookupTypingCorrectionSpans(absl::string_view key) const {
  auto lock = AcquireUniqueLock();
  std::vector<CorrectionSpan> spans;
  if (typing_corrections_.empty()) return spans;
  // Only hash lengths actually present in the cache. Older profiles have no
  // length metadata and still support exact and embedded matches.
  constexpr size_t kMaxSourceBytes = 48 * 3;
  std::bitset<kMaxSourceBytes + 1> lengths;
  for (const auto& item : typing_corrections_) {
    if (!item.value.has_source_bytes()) {
      lengths.set();
      break;
    }
    if (item.value.source_bytes() <= kMaxSourceBytes) {
      lengths.set(item.value.source_bytes());
    }
  }
  for (size_t begin = 0; begin < key.size();) {
    size_t length = std::min(kMaxSourceBytes, key.size() - begin);
    for (; length > 0; --length) {
      if (!lengths[length]) continue;
      const size_t end = begin + length;
      if (end < key.size() && (static_cast<uint8_t>(key[end]) & 0xc0) == 0x80)
        continue;
      const auto* correction = typing_corrections_.LookupWithoutInsert(
          Fingerprint(key.substr(begin, length), ""));
      if (!correction) continue;
      if (auto match = ResolveTypingCorrection(
              *correction, key.substr(end),
              Util::ContainsScriptType(key.substr(begin, length),
                                       Util::ALPHABET))) {
        const size_t covered = length + match->consumed_suffix;
        if (covered != key.size() &&
            (match->pending_confirmation_id ||
             Util::CharsLen(key.substr(begin, length)) < 2))
          continue;
        length = covered;
        spans.push_back({begin, length, *std::move(match)});
        break;
      }
    }
    if (length) {
      begin += length;
    } else {
      begin += strings::OneCharLen(key.data() + begin);
    }
  }
  return spans;
}

std::optional<UserHistoryStorage::CorrectionChange>
UserHistoryStorage::ConfirmTypingCorrection(absl::string_view before,
                                            absl::string_view value,
                                            uint32_t observation_id,
                                            uint32_t revert_id) {
  auto lock = AcquireUniqueLock();
  const uint64_t source = Fingerprint(before, "");
  TypingCorrection* correction =
      typing_corrections_.MutableLookupWithoutInsert(source);
  if (!correction || correction->last_revert_id() != observation_id) {
    return std::nullopt;
  }
  const auto match = ResolveTypingCorrection(*correction);
  if (!match || match->value != value) {
    return std::nullopt;
  }
  return ConfirmTypingCorrection(match->origin, revert_id);
}

std::optional<UserHistoryStorage::CorrectionChange>
UserHistoryStorage::ConfirmTypingCorrection(
    const converter::TypingCorrectionOrigin& origin, uint32_t revert_id) {
  auto lock = AcquireUniqueLock();
  TypingCorrection* correction =
      typing_corrections_.MutableLookupWithoutInsert(origin.source);
  if (!correction || correction->last_revert_id() != origin.revision)
    return std::nullopt;
  CorrectionChange change{origin.source, *correction};
  if (origin.compound) {
    const auto* target = dic_->LookupWithoutInsert(*origin.compound);
    if (!target || target->removed() || target->suggestion_freq() == 0)
      return std::nullopt;
    auto* targets = correction->mutable_targets();
    auto it = std::find_if(
        targets->begin(), targets->end(),
        [&](const auto& t) { return t.fingerprint() == *origin.compound; });
    if (it == targets->end() ||
        it->compound_selection() != TypingCorrection::SUGGESTED)
      return std::nullopt;
    it->set_compound_selection(TypingCorrection::SELECTED);
  } else {
    if (correction->stem_selection() != TypingCorrection::SUGGESTED ||
        !ResolveTypingCorrection(*correction))
      return std::nullopt;
    correction->set_stem_selection(TypingCorrection::SELECTED);
  }
  correction->set_last_revert_id(revert_id);
  needs_sync_ = true;
  return change;
}

bool UserHistoryStorage::DeleteTypingCorrection(
    const converter::TypingCorrectionOrigin& origin) {
  auto lock = AcquireUniqueLock();
  auto* correction =
      typing_corrections_.MutableLookupWithoutInsert(origin.source);
  if (!correction || correction->last_revert_id() != origin.revision)
    return false;
  if (origin.compound) {
    auto* targets = correction->mutable_targets();
    auto it =
        std::find_if(targets->begin(), targets->end(), [&](const auto& target) {
          return target.fingerprint() == *origin.compound;
        });
    if (it == targets->end() ||
        it->compound_selection() == TypingCorrection::DELETED)
      return false;
    it->set_compound_selection(TypingCorrection::DELETED);
  } else {
    if (correction->stem_selection() == TypingCorrection::DELETED) return false;
    correction->set_stem_selection(TypingCorrection::DELETED);
  }
  // Undo of an earlier observation must not restore a deleted spelling.
  // The record stays as a tombstone so that inference cannot offer the
  // same correction again from the history it left behind.
  correction->clear_last_revert_id();
  needs_sync_ = true;
  return true;
}

void UserHistoryStorage::TouchTypingCorrection(
    const converter::TypingCorrectionOrigin& origin) {
  auto lock = AcquireUniqueLock();
  // MutableLookup moves the element to the head of each LRU list.
  const TypingCorrection* correction =
      typing_corrections_.MutableLookup(origin.source);
  if (!correction) return;
  for (const auto& target : correction->targets()) {
    dic_->MutableLookup(target.fingerprint());
  }
  needs_sync_ = true;
}

bool UserHistoryStorage::IsTypingCorrectionDeleted(
    absl::string_view before, absl::string_view key,
    absl::string_view value) const {
  auto lock = AcquireUniqueLock();
  if (typing_corrections_.empty()) return false;
  const TypingCorrection* correction =
      typing_corrections_.LookupWithoutInsert(Fingerprint(before, ""));
  if (!correction || correction->stem_selection() != TypingCorrection::DELETED)
    return false;
  const uint64_t target = Fingerprint(key, value);
  return std::any_of(correction->targets().begin(), correction->targets().end(),
                     [&](const auto& t) {
                       return t.fingerprint() == target &&
                              t.key_suffix_bytes() == 0 &&
                              !t.has_value_suffix_bytes();
                     });
}

void UserHistoryStorage::ClearTypingCorrections() {
  Wait();
  auto lock = AcquireUniqueLock();
  if (!typing_corrections_.empty()) {
    typing_corrections_.Clear();
    needs_sync_ = true;
  }
}

void UserHistoryStorage::RevertTypingCorrection(const CorrectionChange& change,
                                                uint32_t revert_id) {
  auto lock = AcquireUniqueLock();
  const TypingCorrection* current =
      typing_corrections_.LookupWithoutInsert(change.source);
  if (!current || !current->has_last_revert_id() ||
      current->last_revert_id() != revert_id)
    return;
  if (change.previous) {
    typing_corrections_.Insert(change.source, *change.previous);
  } else {
    typing_corrections_.Erase(change.source);
  }
  needs_sync_ = true;
}

UserHistoryStorage::UniqueLock UserHistoryStorage::AcquireUniqueLock() const {
  return UniqueLock(mutex_);
}

void UserHistoryStorage::ForEach(
    absl::FunctionRef<bool(uint64_t fp, const Entry& entry)> func) const {
  auto lock = AcquireUniqueLock();

  for (const DicElement& elm : *dic_) {
    if (!func(elm.key, elm.value)) {
      break;
    }
  }
}

UserHistoryStorage::Entry& UserHistoryStorage::Insert(uint64_t fp) {
  needs_sync_ = true;
  ++registration_generation_;
  return dic_->Insert(fp)->value;
}

void UserHistoryStorage::Insert(Entry entry) {
  Insert(Fingerprint(entry)) = std::move(entry);
}

UserHistoryStorage::Entry* absl_nullable UserHistoryStorage::MutableLookup(
    uint64_t fp) {
  needs_sync_ = true;
  return dic_->MutableLookupWithoutInsert(fp);
}

void UserHistoryStorage::Erase(absl::Span<const uint64_t> fps) {
  if (fps.empty()) return;
  needs_sync_ = true;
  for (const uint64_t fp : fps) {
    dic_->Erase(fp);
  }
}

bool UserHistoryStorage::Apply(const history_operation::CommitPart& part,
                               uint32_t correction_revision,
                               CommitReceipt& receipt) {
  auto lock = AcquireUniqueLock();
  return std::visit(
      [&](const auto& p) { return ApplyPart(p, correction_revision, receipt); },
      part);
}

bool UserHistoryStorage::ApplyPart(
    const history_operation::ConfirmStoredCorrection& part,
    uint32_t correction_revision, CommitReceipt& receipt) {
  receipt.typing_correction =
      ConfirmTypingCorrection(part.origin, correction_revision);
  return false;
}

bool UserHistoryStorage::ApplyPart(
    const history_operation::LearnInferredCorrection& part,
    uint32_t correction_revision, CommitReceipt& receipt) {
  if (const auto existing = LookupTypingCorrection(part.source)) {
    if (existing->pending_confirmation_id && existing->key == part.key &&
        existing->value == part.value) {
      receipt.typing_correction =
          ConfirmTypingCorrection(existing->origin, correction_revision);
    }
    return false;
  }
  // Learn the corrected reading. Undo covers the entry and the alias.
  for (const auto& entry : part.entries) Learn(entry, receipt);
  if (part.link) Link(*part.link, receipt);
  if (!receipt.entries.empty()) {
    receipt.typing_correction = RecordTypingCorrection(
        part.source, part.key, part.value, correction_revision);
  }
  return true;
}

bool UserHistoryStorage::ApplyPart(
    const history_operation::TouchCorrections& part,
    uint32_t correction_revision, CommitReceipt& receipt) {
  for (const auto& origin : part.origins) TouchTypingCorrection(origin);
  return false;
}

bool UserHistoryStorage::ApplyPart(const history_operation::LearnEntries& part,
                                   uint32_t correction_revision,
                                   CommitReceipt& receipt) {
  for (const auto& entry : part.entries) Learn(entry, receipt);
  if (part.link) Link(*part.link, receipt);
  return false;
}

bool UserHistoryStorage::ApplyPart(
    const history_operation::RecordManualCorrection& part,
    uint32_t correction_revision, CommitReceipt& receipt) {
  if (receipt.typing_correction || receipt.entries.empty()) return false;
  receipt.typing_correction = RecordTypingCorrection(
      part.source, part.key, part.value, correction_revision,
      part.key_suffix_bytes, part.value_suffix_bytes);
  return false;
}

// Removes history entries when the selected ratio is under the threshold.
// Selected ratio:
//  (# of candidate committed) / (# of candidate shown on commit event)
bool UserHistoryStorage::ApplyPart(const history_operation::CountShown& part,
                                   uint32_t correction_revision,
                                   CommitReceipt& receipt) {
  static constexpr float kMinSelectedRatio = 0.05;

  for (const auto& [key, value] : part.shown) {
    Entry* entry = MutableLookup(Fingerprint(key, value));
    if (!entry) {
      continue;
    }
    // Note(b/339742825): For now shown freq is only used here and it's OK to
    // increment the value here.
    entry->set_shown_freq(entry->shown_freq() + 1);

    const float selected_ratio =
        1.0 * entry->suggestion_freq() / entry->shown_freq();

    if (selected_ratio < kMinSelectedRatio) {
      Entry before = *entry;
      before.set_shown_freq(std::max<int>(0, entry->shown_freq() - 1));
      receipt.entries.emplace_back(0, 0, std::move(before));

      entry->set_suggestion_freq(0);
      entry->set_shown_freq(0);
      entry->set_removed(true);
    }
  }
  return false;
}

void UserHistoryStorage::Learn(const history_operation::LearnedEntry& learned,
                               CommitReceipt& receipt) {
  const uint64_t fp = Fingerprint(learned.key, learned.value);

  // One commit learns a text once (the text before a punctuation can also be
  // a word of the same commit): the first record keeps what Revert restores.
  for (const auto& [unused_key_begin, unused_value_begin, before] :
       receipt.entries) {
    if (before.key() == learned.key && before.value() == learned.value) {
      if (Entry* entry = MutableLookup(fp)) {
        for (const uint64_t next_fp : learned.next_fps) {
          InsertNextEntry(next_fp, *entry);
        }
      }
      return;
    }
  }

  const bool has_fp = dic_->HasKey(fp);
  Entry& entry = Insert(fp);

  Entry before;
  if (has_fp) {
    // Roll back to the entry state before this commit.
    before = entry;
  } else {
    // This entry did not exist before this commit.
    //
    // After Revert, it must not remain as an active zero-frequency entry.
    // Such an entry can still participate in prediction chaining even though
    // the commit itself was reverted.
    before.set_key(learned.key);
    before.set_value(learned.value);
    before.set_removed(true);
    before.set_suggestion_freq(0);
    before.set_shown_freq(0);
    // `entry` might be reused from the heap, so explicitly clear.
    entry.Clear();
  }

  entry.set_key(learned.key);
  entry.set_value(learned.value);
  entry.set_removed(false);
  entry.clear_attributes();
  // NO_TOP reflects the semantic provenance of the latest committed form, so
  // unlike accumulated context flags it must also be clearable when the same
  // key/value is later committed from an unconstrained source.
  entry.set_entry_flags((entry.entry_flags() & ~ENTRY_FLAG_NO_TOP_RANK) |
                        learned.entry_flags);

  if (learned.allow_partial_match) entry.set_allow_partial_match(true);

  if (learned.description.empty()) {
    entry.clear_description();
  } else {
    entry.set_description(learned.description);
  }

  if (!learned.inner_segment_boundary.empty()) {
    entry.mutable_inner_segment_boundary()->Assign(
        learned.inner_segment_boundary.begin(),
        learned.inner_segment_boundary.end());
  }
  receipt.entries.emplace_back(learned.key_begin, learned.value_begin,
                               std::move(before));
  entry.set_last_access_time(learned.last_access_time);
  entry.set_suggestion_freq(entry.suggestion_freq() + 1);

  for (const uint64_t next_fp : learned.next_fps) {
    InsertNextEntry(next_fp, entry);
  }
}

void UserHistoryStorage::Link(const history_operation::PrecedingLink& link,
                              CommitReceipt& receipt) {
  Entry* previous = MutableLookup(link.previous_fp);
  if (!previous) return;
  receipt.history_entry = *previous;
  if (link.spaced) {
    Learn(*link.spaced, receipt);
    // A full cache may have dropped the previous word for the new one.
    previous = MutableLookup(link.previous_fp);
    if (!previous) return;
  }
  for (const uint64_t next_fp : link.next_fps) {
    InsertNextEntry(next_fp, *previous);
  }
}

void UserHistoryStorage::Apply(const history_operation::AddWord& operation) {
  auto lock = AcquireUniqueLock();
  Entry& entry = Insert(Fingerprint(operation.key, operation.value));
  entry.set_key(operation.key);
  entry.set_value(operation.value);
  entry.set_removed(false);
  entry.set_suggestion_freq(entry.suggestion_freq() + 1);
  entry.set_last_access_time(operation.time);
}

bool UserHistoryStorage::Apply(const history_operation::DeleteWord& operation) {
  auto lock = AcquireUniqueLock();
  const absl::string_view key = operation.key;
  const absl::string_view value = operation.value;
  bool deleted = false;

  // Finds the history entry that has the exactly same key and value and has
  // not been removed yet. If exists, remove it.
  if (Entry* entry = MutableLookup(Fingerprint(key, value));
      entry && !entry->removed()) {
    entry->set_suggestion_freq(0);
    entry->set_shown_freq(0);
    entry->set_removed(true);
    // We don't clear entry->next_entries() so that we can generate prediction
    // by chaining.
    deleted = true;
  }

  // Two case
  // 1) Finds a chain of history entries that produces key and value.
  //   If exists, remove the link so that N-gram history prediction never
  //   generates this key value pair.
  // 2) key/value are the substring of entry.
  for (DicElement& element : *dic_) {
    Entry& entry = element.value;
    // Removed entries may still be part of an N-gram chain. Only count
    // an inner-segment removal when the entry has not already been removed.
    if (RemoveNgramChain(key, value, entry) ||
        (!entry.removed() && RemoveEntryWithInnerSegment(key, value, entry))) {
      deleted = true;
    }
  }
  return deleted;
}

void UserHistoryStorage::Apply(const history_operation::DeleteUnusedWords&) {
  auto lock = AcquireUniqueLock();
  std::vector<uint64_t> unused;
  for (const DicElement& element : *dic_) {
    if (element.value.suggestion_freq() == 0) unused.push_back(element.key);
  }
  Erase(unused);
}

UserHistoryStorage::CommitReceipt UserHistoryStorage::RevertCommit(
    const CommitReceipt& receipt, const EntryImages& committed,
    uint32_t correction_revision, EntryImages& reverted) {
  auto lock = AcquireUniqueLock();
  CommitReceipt undone;
  if (receipt.typing_correction) {
    RevertTypingCorrection(*receipt.typing_correction, correction_revision);
    if (receipt.entries.empty()) return undone;
  }

  // Check every touched entry before applying any inverse. The preceding
  // word can also be one of the conversion entries. If another session has
  // changed an entry, its effects cannot safely be separated from ours by
  // replacing the entry with an old snapshot.
  absl::flat_hash_set<uint64_t> unchanged;
  for (const auto& [fp, expected] : committed) {
    if (const Entry* current = dic_->LookupWithoutInsert(fp);
        current && current->SerializeAsString() == expected) {
      unchanged.insert(fp);
    }
  }
  const std::optional<uint64_t> history_fp =
      receipt.history_entry
          ? std::make_optional(Fingerprint(*receipt.history_entry))
          : std::nullopt;
  for (const auto& [key_begin, value_begin, before] : receipt.entries) {
    // We do not explicitly remove the entry from the `dic_`, but simply
    // rollback to the previous entry. This behavior is consistent with the
    // partial-revert operation. Entry with zero frequency is not suggested in
    // the first place.
    const uint64_t fp = Fingerprint(before);
    if (unchanged.erase(fp) == 0) continue;
    Entry* entry = MutableLookup(fp);
    if (!entry) continue;
    // Stores the entries after the commit so we can redo the commit
    // operations after Revert().
    undone.entries.emplace_back(key_begin, value_begin, *entry);
    if (history_fp == fp) undone.history_entry = *entry;
    *entry = before;
    reverted.emplace(fp, before.SerializeAsString());
  }

  // The conversion entries were recorded before the preceding-word link.
  // If both refer to the same word, the first snapshot above has already
  // restored its frequency and its links. Do not restore the intermediate
  // state captured after learning that word but before adding the link.
  if (history_fp && unchanged.erase(*history_fp) != 0) {
    if (Entry* entry = MutableLookup(*history_fp)) {
      undone.history_entry = *entry;
      *entry = *receipt.history_entry;
      reverted.emplace(*history_fp, receipt.history_entry->SerializeAsString());
    }
  }
  return undone;
}

void UserHistoryStorage::RelearnRemaining(
    absl::Span<const RemainingEntry> remaining, const EntryImages& reverted,
    uint64_t registration_generation) {
  auto lock = AcquireUniqueLock();
  const bool registrations_unchanged =
      registration_generation == registration_generation_;
  for (const auto& [fp, expected] : reverted) {
    const Entry* current = dic_->LookupWithoutInsert(fp);
    if (!current || current->SerializeAsString() != expected) return;
  }
  for (const RemainingEntry& entry : remaining) {
    if (const Entry* whole = std::get_if<Entry>(&entry)) {
      if (Entry* stored = MutableLookup(Fingerprint(*whole))) *stored = *whole;
    } else {
      AddRemaining(std::get<history_operation::AddCutWord>(entry),
                   registrations_unchanged);
    }
  }
}

void UserHistoryStorage::AddRemaining(const history_operation::AddCutWord& cut,
                                      bool count_existing) {
  const uint64_t fp = Fingerprint(cut.word);
  // A derived prefix (京都 of 京都大学) may have no snapshot in the
  // original commit. A later registration may own an existing word.
  const Entry* saved = dic_->LookupWithoutInsert(fp);
  if (saved && (saved->removed() || !count_existing)) return;
  const uint32_t freq = saved ? saved->suggestion_freq() + 1 : 1;

  Entry& entry = Insert(fp);
  // An existing word keeps its description and other fields.
  if (!saved) entry = cut.word;
  entry.set_suggestion_freq(freq);
  entry.set_last_access_time(cut.word.last_access_time());

  if (cut.previous_fp == 0) return;
  if (Entry* previous = MutableLookup(cut.previous_fp)) {
    InsertNextEntry(fp, *previous);
  }
}

// static
// Erases all the next_entries whose entry_fp field equals |fp|.
void UserHistoryStorage::EraseNextEntries(uint64_t fp, Entry& entry) {
  auto& next_fps = *entry.mutable_next_entry_fps();
  auto new_end = std::remove(next_fps.begin(), next_fps.end(), fp);
  next_fps.erase(new_end, next_fps.end());
}

// Recursively finds the Ngram history that produces |target_key| and
// |target_value| and removes the last link. For example, if there exists a
// chain like
//    ("aaa", "AAA") -- ("bbb", "BBB") -- ("ccc", "CCC"),
// and if target_key == "aaabbbccc" and target_value == "AAABBBCCC", the link
// from ("bbb", "BBB") to ("ccc", "CCC") is removed.
// return true if a link was removed.
bool UserHistoryStorage::RemoveNgramChain(absl::string_view target_key,
                                          absl::string_view target_value,
                                          Entry& entry) {
  if (!target_key.starts_with(entry.key()) ||
      !target_value.starts_with(entry.value())) {
    return false;
  }

  // Returns value of RemoveNgramChain() method. See the comments in
  // implementation.
  enum RemoveNgramChainResult {
    DONE,
    TAIL,
    NOT_FOUND,
  };

  constexpr size_t kMaxNgramChainDepth = 32;
  absl::flat_hash_set<std::pair<uint64_t, size_t>> seen;
  std::vector<absl::string_view> key_ngrams, value_ngrams;
  absl::AnyInvocable<RemoveNgramChainResult(Entry&, size_t, size_t)>
      remove_ngram_chain_internal =
          [&](Entry& entry, size_t key_ngrams_len,
              size_t value_ngrams_len) -> RemoveNgramChainResult {
    if (key_ngrams.size() >= kMaxNgramChainDepth) {
      return NOT_FOUND;
    }

    // Prune branches that do not match the prefix of remaining target
    // key/value.
    if (!target_key.substr(key_ngrams_len).starts_with(entry.key()) ||
        !target_value.substr(value_ngrams_len).starts_with(entry.value())) {
      return NOT_FOUND;
    }

    // Memoize visited state (entry fingerprint and key offset) to prevent
    // redundant searches and cycles without needing to erase on backtracking.
    const uint64_t current_fp = Fingerprint(entry);
    if (!seen.insert({current_fp, key_ngrams_len}).second) {
      return NOT_FOUND;
    }

    // Updates the lengths with the current entry node.
    key_ngrams_len += entry.key().size();
    value_ngrams_len += entry.value().size();

    // This is the case where ngram key and value are shorter than the target
    // key and value, respectively. In this case, we need to find further
    // entries to concatenate in order to make |target_key| and |target_value|.
    if (key_ngrams_len < target_key.size() &&
        value_ngrams_len < target_value.size()) {
      key_ngrams.push_back(entry.key());
      value_ngrams.push_back(entry.value());
      for (const uint64_t fp : entry.next_entry_fps()) {
        Entry* e = MutableLookup(fp);
        if (!e) {
          continue;
        }
        switch (
            remove_ngram_chain_internal(*e, key_ngrams_len, value_ngrams_len)) {
          case DONE:
            return DONE;
          case TAIL:
            // |entry| is the second-to-the-last node. So cut the link to the
            // child entry.
            EraseNextEntries(fp, entry);
            return DONE;
          default:
            break;
        }
      }
      // Recovers the state.
      key_ngrams.pop_back();
      value_ngrams.pop_back();
      return NOT_FOUND;
    }

    // This is the case where the current ngram key and value have the same
    // lengths as those of |target_key| and |target_value|, respectively.
    if (key_ngrams_len == target_key.size() &&
        value_ngrams_len == target_value.size()) {
      key_ngrams.push_back(entry.key());
      value_ngrams.push_back(entry.value());
      const std::string ngram_key = absl::StrJoin(key_ngrams, "");
      const std::string ngram_value = absl::StrJoin(value_ngrams, "");
      if (ngram_key == target_key && ngram_value == target_value) {
        // |entry| is the last node. So return TAIL to tell the caller so that
        // it can remove the link to this last node.
        return TAIL;
      }
      key_ngrams.pop_back();
      value_ngrams.pop_back();
      return NOT_FOUND;
    }

    return NOT_FOUND;
  };

  return remove_ngram_chain_internal(entry, 0, 0) == DONE;
}

// static
bool UserHistoryStorage::RemoveEntryWithInnerSegment(absl::string_view key,
                                                     absl::string_view value,
                                                     Entry& entry) {
  if (entry.inner_segment_boundary_size() == 0) {
    return false;
  }

  // TODO(taku): Support multiple matches.

  // Checks from value as value is less likely matched.
  const auto value_start = absl::string_view(entry.value()).find(value);
  if (value_start == absl::string_view::npos) return false;

  const auto key_start = absl::string_view(entry.key()).find(key);
  if (key_start == absl::string_view::npos) return false;

  const converter::InnerSegments inner_segments(entry.key(), entry.value(),
                                                entry.inner_segment_boundary());

  const uint32_t key_end = key_start + key.size();
  const uint32_t value_end = value_start + value.size();

  uint32_t key_len = 0;
  uint32_t value_len = 0;
  bool start_match = false;

  for (const auto& it : inner_segments) {
    if (key_len == key_start && value_len == value_start) {
      start_match = true;
    }

    // Ends at the key/value or content_key/value boundary.
    if ((key_len + it.GetKey().size() == key_end &&
         value_len + it.GetValue().size() == value_end) ||
        (key_len + it.GetContentKey().size() == key_end &&
         value_len + it.GetContentValue().size() == value_end)) {
      if (start_match) {
        entry.set_suggestion_freq(0);
        entry.set_shown_freq(0);
        entry.set_removed(true);
        return true;
      }
      return false;
    }

    key_len += it.GetKey().size();
    value_len += it.GetValue().size();

    // Exceeds the boundary.
    if (!start_match && (key_len > key_start || value_len > value_start)) {
      return false;
    }
  }

  return false;
}

// static
void UserHistoryStorage::InsertNextEntry(uint64_t fp, Entry& entry) {
  if (fp == 0) {
    return;
  }

  auto& next_fps = *(entry.mutable_next_entry_fps());

  // Emulates LRU. next_fps.back() is the latest fp.
  // Here we remove all elements equal to `fp` to de-dup the next_fps.
  next_fps.erase(std::remove(next_fps.begin(), next_fps.end(), fp),
                 next_fps.end());
  next_fps.Add(fp);  // always push to the last.

  // Removes the older items when the size exceeds the capacity.
  // The top elements are older.
  if (next_fps.size() > kMaxNextEntriesSize) {
    next_fps.erase(next_fps.begin(),
                   next_fps.begin() + next_fps.size() - kMaxNextEntriesSize);
  }
}

UserHistoryStorage::ConstEntrySnapshot UserHistoryStorage::Lookup(
    uint64_t fp) const {
  auto lock = AcquireUniqueLock();
  return ConstEntrySnapshot(dic_->LookupWithoutInsert(fp), std::move(lock));
}

UserHistoryStorage::ConstEntrySnapshot UserHistoryStorage::Head() const {
  auto lock = AcquireUniqueLock();
  const DicElement* elm = dic_->Head();
  return ConstEntrySnapshot(elm ? &elm->value : nullptr, std::move(lock));
}

UserHistoryStorage::ConstEntrySnapshot UserHistoryStorage::HeadNext() const {
  auto lock = AcquireUniqueLock();
  const DicElement* elm = dic_->Head();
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

  if (size < 0) size = dic_->Size();

  for (const DicElement& elm : *dic_) {
    if (size-- <= 0) break;
    if (func(elm.key, elm.value)) {
      return ConstEntrySnapshot(&elm.value, std::move(lock));
    }
  }

  return ConstEntrySnapshot(nullptr, std::move(lock));
}

bool UserHistoryStorage::IsEmpty() const {
  auto lock = AcquireUniqueLock();
  return dic_->empty();
}

// static
uint64_t UserHistoryStorage::Fingerprint(const absl::string_view key,
                                         const absl::string_view value) {
  return CityFingerprint(absl::StrCat(key, kDelimiter, value));
}

// static
uint32_t UserHistoryStorage::FingerprintDepereated(
    const absl::string_view key, const absl::string_view value) {
  return LegacyFingerprint32(absl::StrCat(key, kDelimiter, value));
}

// static
uint64_t UserHistoryStorage::Fingerprint(const Entry& entry) {
  return Fingerprint(entry.key(), entry.value());
}

// static
void UserHistoryStorage::MigrateNextEntries(
    mozc::user_history_predictor::UserHistory* absl_nonnull proto) {
  DCHECK(proto);

  bool migrated = true;
  for (const auto& entry : proto->entries()) {
    if (entry.next_entries_deprecated_size() > 0) {
      migrated = false;
      break;
    }
  }

  if (migrated) {
    return;
  }

  absl::flat_hash_map<uint32_t, uint64_t> old2new_fp;
  for (const auto& entry : proto->entries()) {
    const uint32_t old_fp = FingerprintDepereated(entry.key(), entry.value());
    const uint64_t new_fp = Fingerprint(entry.key(), entry.value());
    old2new_fp[old_fp] = new_fp;
  }

  for (auto& entry : *proto->mutable_entries()) {
    for (const auto& next_entry : entry.next_entries_deprecated()) {
      if (const auto it = old2new_fp.find(next_entry.entry_fp());
          it != old2new_fp.end()) {
        entry.add_next_entry_fps(it->second);
      }
    }
    entry.clear_next_entries_deprecated();
  }
}

}  // namespace mozc::prediction
