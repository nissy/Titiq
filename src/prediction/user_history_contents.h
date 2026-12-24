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

#ifndef MOZC_PREDICTION_USER_HISTORY_CONTENTS_H_
#define MOZC_PREDICTION_USER_HISTORY_CONTENTS_H_

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "absl/base/nullability.h"
#include "absl/container/flat_hash_map.h"
#include "absl/functional/function_ref.h"
#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "converter/typing_correction_origin.h"
#include "prediction/user_history_operation.h"
#include "prediction/user_history_predictor.pb.h"
#include "storage/lru_cache.h"

namespace mozc::prediction {

// The words and the typing corrections that the user has learned, in memory.
// Not thread-safe. UserHistoryStorage guards it with its lock and decides
// when it is loaded and saved. It is changed only by applying operations, so
// that the changes made before the file can be read are applied to what is
// read later in the same way (#492).
class UserHistoryContents {
 public:
  UserHistoryContents();
  UserHistoryContents(const UserHistoryContents&) = delete;
  UserHistoryContents& operator=(const UserHistoryContents&) = delete;

  using Entry = user_history_predictor::UserHistory::Entry;

  using TypingCorrection =
      user_history_predictor::UserHistory::TypingCorrection;
  struct CorrectionChange {
    uint64_t source;
    std::optional<TypingCorrection> previous;
  };
  struct CorrectionMatch {
    std::string key;
    std::string value;
    // Empty after the mapping has been confirmed and can be ranked first.
    std::optional<uint32_t> pending_confirmation_id;
    // The committed word continued past this inferred boundary.
    bool from_entry_prefix = false;
    converter::TypingCorrectionOrigin origin{};
    size_t consumed_suffix = 0;
    // Matching kana that followed the stem in this history entry.
    size_t observed_literal_bytes = 0;
  };
  struct CorrectionSpan {
    size_t byte_offset;
    size_t byte_length;
    CorrectionMatch match;
  };

  // This field is serialized to user history storage.
  enum EntryFlag : uint32_t {
    ENTRY_FLAG_NONE = 0,
    // Set when this entry was committed immediately after a number.
    // This is the UserHistoryPredictor equivalent of the legacy
    // UserSegmentHistoryRewriter "LN" (Left Number) feature.
    ENTRY_FLAG_LEFT_NUMBER = 1 << 0,
    // The committed candidate carries a hard NO_TOP ranking constraint.
    ENTRY_FLAG_NO_TOP_RANK = 1 << 1,
  };

  // What one commit changed, so that it can be undone.
  struct CommitReceipt {
    std::optional<CorrectionChange> typing_correction;
    // The preceding word, whose link to the commit is undone.
    std::optional<Entry> history_entry;
    // The preceding word when it is not known.
    uint64_t unknown_previous_fp = 0;
    // [key_begin, value_begin, entry before the commit].
    std::vector<std::tuple<int32_t, int32_t, Entry>> entries;
  };
  // Serialized entries by fingerprint, to find what another field changed.
  using EntryImages = absl::flat_hash_map<uint64_t, std::string>;

  // Replaces the contents. Returns false when `canceled` stops it halfway.
  bool Load(user_history_predictor::UserHistory proto,
            absl::FunctionRef<bool()> canceled);
  user_history_predictor::UserHistory ToProto() const;
  void Clear();

  // Set by every change, for the next save.
  bool changed() const { return changed_; }
  void set_changed(bool changed) { changed_ = changed; }

  // The last ClearCorrections with an id that these contents include.
  uint64_t applied_clear() const { return applied_clear_; }
  void set_applied_clear(uint64_t id) { applied_clear_ = id; }

  // Counts registrations. A rollback only restores entries in place and does
  // not register words.
  uint64_t registration_generation() const { return registration_generation_; }
  void set_registration_generation(uint64_t generation) {
    registration_generation_ = generation;
  }

  // Applies one part of a commit and adds what it changed to `receipt`.
  // `correction_revision` marks the corrections this commit changes.
  // Returns true if LearnInferredCorrection learned its entries.
  bool Apply(const history_operation::CommitPart& part,
             uint32_t correction_revision, CommitReceipt& receipt);
  void Apply(const history_operation::Commit& operation);
  void Apply(const history_operation::RelearnRemaining& operation);
  void Apply(const history_operation::AddWord& operation);
  // Returns true if an entry or an N-gram link was removed.
  bool Apply(const history_operation::DeleteWord& operation);
  void Apply(const history_operation::DeleteUnusedWords& operation);
  void Apply(const history_operation::DeleteCorrection& operation);
  void Apply(const history_operation::ClearCorrections& operation);

  // The operation that deletes the correction of a candidate, or nullopt if
  // the correction has changed since the candidate was made.
  std::optional<history_operation::DeleteCorrection> MakeDeleteCorrection(
      const converter::TypingCorrectionOrigin& origin) const;

  // Undoes a commit. An entry that no longer equals its image in `committed`
  // was changed by another field and stays. Returns what was undone, with the
  // entries as they were after the commit. `reverted` gets the images of the
  // restored entries.
  CommitReceipt RevertCommit(const CommitReceipt& receipt,
                             const EntryImages& committed,
                             uint32_t correction_revision,
                             EntryImages& reverted);

  // An entry that remains whole after a partial undo, or a part of one.
  using RemainingEntry = std::variant<Entry, history_operation::AddCutWord>;
  // Learns again what remains of an undone commit. A cut word that is already
  // stored is counted only when `count_existing` is true.
  void RelearnRemaining(absl::Span<const RemainingEntry> remaining,
                        bool count_existing);
  // True if every entry still equals its image.
  bool Equals(const EntryImages& images) const;

  std::optional<CorrectionChange> RecordTypingCorrection(
      absl::string_view before, absl::string_view key, absl::string_view value,
      uint32_t revert_id, size_t key_suffix_bytes = 0,
      std::optional<size_t> value_suffix_bytes = std::nullopt,
      bool explicitly_selected = false);
  std::optional<CorrectionChange> ConfirmTypingCorrection(
      absl::string_view before, absl::string_view value,
      uint32_t observation_id, uint32_t revert_id);
  // Reading and text that the correction of `source` leads to, also when it was
  // deleted.
  std::optional<std::pair<std::string, std::string>> GetCorrectedStem(
      uint64_t source) const;
  std::optional<CorrectionChange> ConfirmTypingCorrection(
      const converter::TypingCorrectionOrigin& origin, uint32_t revert_id);
  // Marks a stored correction, and the history entries it resolves to, as
  // recently used. Revisions and selections are unchanged.
  void TouchTypingCorrection(const converter::TypingCorrectionOrigin& origin);
  // Returns false if the correction was changed after `change`.
  bool RevertTypingCorrection(const CorrectionChange& change,
                              uint32_t revert_id);

  std::vector<CorrectionSpan> LookupTypingCorrectionSpans(
      absl::string_view key) const;
  std::optional<CorrectionMatch> LookupTypingCorrection(
      absl::string_view key) const;
  // True when the user deleted this correction. Inference must not offer it
  // again, even though history for the corrected spelling remains.
  bool IsTypingCorrectionDeleted(absl::string_view before,
                                 absl::string_view key,
                                 absl::string_view value) const;

  using DicCache = storage::LruCache<uint64_t, Entry>;
  using DicElement = DicCache::Element;
  // In LRU order.
  const DicCache& entries() const { return dic_; }

  // Inserts or finds the entry associated with `fp`. LRU order is updated.
  // The contents are those of an unrelated entry when `fp` is new.
  Entry& Insert(uint64_t fp);
  // Inserts new `entry` and update LRU order.
  void Insert(Entry entry);
  // Lookup the mutable entry associated with `fp`. LRU order is not updated.
  Entry* absl_nullable MutableLookup(uint64_t fp);
  // Erases `fps` from the storage.
  void Erase(absl::Span<const uint64_t> fps);

  // Returns fingerprints from various object.
  static uint64_t Fingerprint(absl::string_view key, absl::string_view value);
  static uint64_t Fingerprint(const Entry& entry);

  // Inserts a new |fp| into |entry|.
  // it makes a bigram connection from entry to next_entry.
  static void InsertNextEntry(uint64_t fp, Entry& entry);
  // Erases all the next_entries whose entry_fp field equals |fp|.
  static void EraseNextEntries(uint64_t fp, Entry& entry);

  // Recursively finds the N-gram history that produces |target_key| and
  // |target_value| and removes the last link.
  // Returns true if a link was removed.
  bool RemoveNgramChain(absl::string_view target_key,
                        absl::string_view target_value, Entry& entry);

  // Removes entry when key/value are the prefix of entry with
  // the inner boundary constraint. entry->removed() gets true when removed.
  static bool RemoveEntryWithInnerSegment(absl::string_view key,
                                          absl::string_view value,
                                          Entry& entry);

  // Migrate old 32bit Fingerprint to 64bit Fingerprint.
  static uint32_t FingerprintDepereated(absl::string_view key,
                                        absl::string_view value);

  static void MigrateNextEntries(
      user_history_predictor::UserHistory* absl_nonnull proto);

 private:
  using Spelling = std::pair<std::string, std::string>;

  std::optional<CorrectionMatch> ResolveTypingCorrection(
      const TypingCorrection& correction, absl::string_view continuation = {},
      bool incomplete_romaji = false) const;
  // The reading and text of the corrected word, deleted or not.
  std::optional<Spelling> GetStem(const TypingCorrection& correction) const;
  bool IsUsable(uint64_t fp) const;

  bool ApplyPart(const history_operation::ConfirmStoredCorrection& part,
                 uint32_t correction_revision, CommitReceipt& receipt);
  bool ApplyPart(const history_operation::LearnInferredCorrection& part,
                 uint32_t correction_revision, CommitReceipt& receipt);
  bool ApplyPart(const history_operation::TouchCorrections& part,
                 uint32_t correction_revision, CommitReceipt& receipt);
  bool ApplyPart(const history_operation::LearnEntries& part,
                 uint32_t correction_revision, CommitReceipt& receipt);
  bool ApplyPart(const history_operation::RecordManualCorrection& part,
                 uint32_t correction_revision, CommitReceipt& receipt);
  bool ApplyPart(const history_operation::CountShown& part,
                 uint32_t correction_revision, CommitReceipt& receipt);

  void Learn(const history_operation::LearnedEntry& learned,
             CommitReceipt& receipt);
  void Link(const history_operation::PrecedingLink& link,
            CommitReceipt& receipt);
  void AddRemaining(const history_operation::AddCutWord& cut,
                    bool count_existing);

  DicCache dic_;
  storage::LruCache<uint64_t, TypingCorrection> typing_corrections_{256};
  uint64_t registration_generation_ = 0;
  uint64_t applied_clear_ = 0;
  bool changed_ = false;
};

}  // namespace mozc::prediction

#endif  // MOZC_PREDICTION_USER_HISTORY_CONTENTS_H_
