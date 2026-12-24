// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_PREDICTION_USER_HISTORY_OPERATION_H_
#define MOZC_PREDICTION_USER_HISTORY_OPERATION_H_

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <utility>
#include <variant>
#include <vector>

#include "converter/typing_correction_origin.h"
#include "prediction/user_history_predictor.pb.h"

// What changes the user history. Every change is one of these values, made
// before looking at what the storage holds, and is applied by
// UserHistoryStorage::Apply(). What depends on the stored contents is decided
// there. An operation holds no request and no dictionary, so that it can be
// applied again to contents read later (#492).
namespace mozc::prediction::history_operation {

// One text learned by a commit.
struct LearnedEntry {
  // Byte offsets in the committed reading and text.
  int32_t key_begin = 0;
  int32_t value_begin = 0;
  std::string key;
  std::string value;
  std::string description;
  // Empty to keep the stored one.
  std::vector<uint32_t> inner_segment_boundary;
  std::vector<uint64_t> next_fps;
  bool allow_partial_match = false;
  uint64_t last_access_time = 0;
  uint32_t entry_flags = 0;
};

// Links the word before a commit to its first word.
struct PrecedingLink {
  uint64_t previous_fp = 0;
  std::vector<uint64_t> next_fps;
  // The first word after a space, learned when the previous word is known.
  std::optional<LearnedEntry> spaced;
};

// The parts of a commit, applied in the order UserHistoryPredictor::Finish()
// makes them. Automatic removal in CountShown comes last: a word it removes
// must not lose the correction recorded by the same commit.

// 1a. A stored correction was chosen.
struct ConfirmStoredCorrection {
  converter::TypingCorrectionOrigin origin;
  // Reading and text of the corrected word that was chosen, unless `origin`
  // names a compound. Set when the choice is accepted: the history read later
  // may correct the same reading to another word.
  std::optional<std::pair<std::string, std::string>> stem;
};

// 1b. An inferred correction was chosen. Without a record for `source`, the
// corrected text is learned and the correction recorded.
struct LearnInferredCorrection {
  std::string source;
  std::string key;
  std::string value;
  std::vector<LearnedEntry> entries;
  std::optional<PrecedingLink> link;
};

// 2. Stored corrections used in the committed text.
struct TouchCorrections {
  std::vector<converter::TypingCorrectionOrigin> origins;
};

// 3 and 4. The committed text, and its link from the word before.
struct LearnEntries {
  std::vector<LearnedEntry> entries;
  std::optional<PrecedingLink> link;
};

// 5. The user corrected the reading by hand. Recorded only when this commit
// learned a text and no other correction.
struct RecordManualCorrection {
  std::string source;
  std::string key;
  std::string value;
  size_t key_suffix_bytes = 0;
  std::optional<size_t> value_suffix_bytes;
};

// 6. The candidates shown at the commit.
struct CountShown {
  // Readings and texts.
  std::vector<std::pair<std::string, std::string>> shown;
};

using CommitPart =
    std::variant<ConfirmStoredCorrection, LearnInferredCorrection,
                 TouchCorrections, LearnEntries, RecordManualCorrection,
                 CountShown>;

// One commit.
struct Commit {
  uint32_t revision = 0;
  std::vector<CommitPart> parts;
};

// What the user registers by hand.
struct AddWord {
  std::string key;
  std::string value;
  uint64_t time = 0;
};

// A word cut short after a part of a commit was undone (京都 of 京都大学).
// Unlike LearnedEntry it never brings back a deleted word.
struct AddCutWord {
  // The committed entry with the key and value of the part that remains.
  user_history_predictor::UserHistory::Entry word;
  // 0 when no word precedes it.
  uint64_t previous_fp = 0;
};

// What remains of a commit after a part of it was undone.
struct RelearnRemaining {
  std::vector<std::variant<LearnedEntry, AddCutWord>> remaining;
  // Counts a cut word that is already stored.
  bool count_existing = false;
};

// The user deleted one history entry.
struct DeleteWord {
  std::string key;
  std::string value;
  // The word was in the history when the user deleted it.
  bool was_known = false;
};

struct DeleteUnusedWords {};

// The user deleted a typing correction. Holds all that a record of the
// deletion needs, as the history read later may not have the correction.
struct DeleteCorrection {
  // As it was before the deletion.
  user_history_predictor::UserHistory::TypingCorrection record;
  // Reading and text of the corrected word.
  std::optional<std::pair<std::string, std::string>> stem;
  // The fingerprint of the compound when only that was deleted.
  std::optional<uint64_t> compound;
};

// The user cleared the typing corrections.
struct ClearCorrections {
  // Saved with the contents, to tell whether they include a clear that was
  // recorded in its own file. 0 when it was not.
  uint64_t id = 0;
};

using Operation =
    std::variant<Commit, RelearnRemaining, AddWord, DeleteWord,
                 DeleteUnusedWords, DeleteCorrection, ClearCorrections>;

}  // namespace mozc::prediction::history_operation

#endif  // MOZC_PREDICTION_USER_HISTORY_OPERATION_H_
