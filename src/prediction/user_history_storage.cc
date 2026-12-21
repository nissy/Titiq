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
#include <string>
#include <utility>

#include "absl/algorithm/container.h"
#include "absl/base/nullability.h"
#include "absl/container/flat_hash_map.h"
#include "absl/functional/function_ref.h"
#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/strings/escaping.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "base/config_file_stream.h"
#include "base/file_util.h"
#include "base/hash.h"
#include "base/strings/unicode.h"
#include "base/util.h"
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

// File name for the history
constexpr absl::string_view kFileName = "user://.history.db";
}  // namespace

UserHistoryStorage::UserHistoryStorage(absl::string_view filename)
    : dic_(std::make_unique<DicCache>(kLruCacheSize)), filename_(filename) {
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

bool UserHistoryStorage::Wait() const {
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

void UserHistoryStorage::Clear() {
  canceled_ = true;
  Wait();
  canceled_ = false;
  auto lock = AcquireUniqueLock();
  dic_ = std::make_unique<DicCache>(kLruCacheSize);
  typing_corrections_.Clear();
  needs_sync_ = true;
  Save();
}

bool UserHistoryStorage::Load() {
  storage::EncryptedStringStorage storage(filename());

  std::string input;
  if (!storage.Load(&input)) {
    auto lock = AcquireUniqueLock();
    dic_->Clear();
    typing_corrections_.Clear();
    needs_sync_ = false;
    LOG(ERROR) << "Can't load user history data.";
    return false;
  }

  user_history_predictor::UserHistory proto;
  if (!proto.ParseFromString(input)) {
    auto lock = AcquireUniqueLock();
    dic_->Clear();
    typing_corrections_.Clear();
    needs_sync_ = false;
    LOG(ERROR) << "ParseFromString failed. message looks broken";
    return false;
  }

  MigrateNextEntries(&proto);

  return Load(std::move(proto));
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

bool UserHistoryStorage::Save() const {
  user_history_predictor::UserHistory proto;
  {
    // Enters syncer's critical section.
    auto lock = AcquireUniqueLock();

    // Preserve changes made after this snapshot for the next save.
    save_requested_ = false;
    if (!needs_sync_.exchange(false)) return true;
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

  const auto failed = [this] {
    needs_sync_ = true;
    save_requested_ = true;
    return false;
  };
  std::string output;
  if (!proto.AppendToString(&output)) {
    LOG(ERROR) << "AppendToString failed";
    return failed();
  }

  // Remove the storage file when proto is empty because
  // storing empty file causes an error.
  if (output.empty()) {
    if (FileUtil::UnlinkIfExists(filename()).ok()) return true;
    return failed();
  }

  storage::EncryptedStringStorage storage(filename());
  if (!storage.Save(output)) {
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

void UserHistoryStorage::ForEach(
    absl::FunctionRef<bool(uint64_t fp, Entry& entry)> func) {
  auto lock = AcquireUniqueLock();

  for (DicElement& elm : *dic_) {
    if (!func(elm.key, elm.value)) {
      break;
    }
  }
}

UserHistoryStorage::EntrySnapshot UserHistoryStorage::Insert(
    uint64_t fp) const {
  auto lock = AcquireUniqueLock();
  needs_sync_ = true;

  ++registration_generation_;
  DicElement* elm = dic_->Insert(fp);
  return EntrySnapshot(elm ? &elm->value : nullptr, std::move(lock));
}

void UserHistoryStorage::Insert(Entry entry) const {
  const uint64_t fp = Fingerprint(entry);

  auto lock = AcquireUniqueLock();
  needs_sync_ = true;
  ++registration_generation_;
  dic_->Insert(fp, std::move(entry));
}

UserHistoryStorage::EntrySnapshot UserHistoryStorage::MutableLookup(
    uint64_t fp) const {
  auto lock = AcquireUniqueLock();
  needs_sync_ = true;
  return EntrySnapshot(dic_->MutableLookupWithoutInsert(fp), std::move(lock));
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

void UserHistoryStorage::Erase(absl::Span<const uint64_t> fps) const {
  if (fps.empty()) {
    return;
  }

  auto lock = AcquireUniqueLock();
  needs_sync_ = true;

  for (const uint64_t fp : fps) {
    dic_->Erase(fp);
  }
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
