// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// What the user learns, deletes and clears while the history file cannot be
// read must be in the file once it can be, and nothing else may change (#492).

#include <sys/stat.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iostream>
#include <map>
#include <memory>
#include <optional>
#include <random>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "absl/random/distributions.h"
#include "absl/strings/match.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/notification.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "base/clock.h"
#include "base/clock_mock.h"
#include "base/config_file_stream.h"
#include "base/file_util.h"
#include "base/stored_file.h"
#include "converter/inner_segment.h"
#include "converter/typing_correction_origin.h"
#include "prediction/user_history_contents.h"
#include "prediction/user_history_operation.h"
#include "prediction/user_history_predictor.pb.h"
#include "prediction/user_history_storage.h"
#include "storage/encrypted_string_storage.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"
#include "testing/test_peer.h"

namespace mozc::prediction {

using history_operation::AddCutWord;
using history_operation::AddWord;
using history_operation::CommitPart;
using history_operation::ConfirmStoredCorrection;
using history_operation::CountShown;
using history_operation::DeleteUnusedWords;
using history_operation::DeleteWord;
using history_operation::LearnedEntry;
using history_operation::LearnEntries;
using history_operation::LearnInferredCorrection;
using history_operation::PrecedingLink;
using history_operation::RecordManualCorrection;
using Entry = UserHistoryStorage::Entry;
using TypingCorrection = UserHistoryStorage::TypingCorrection;
using UserHistory = user_history_predictor::UserHistory;

class UserHistoryStorageTestPeer
    : public testing::TestPeer<UserHistoryStorage> {
 public:
  using testing::TestPeer<UserHistoryStorage>::TestPeer;

  void WaitForReader() { value_.reader_.Wait(); }
  bool IsTakenIn() {
    const auto lock = value_.AcquireUniqueLock();
    return value_.taken_in_;
  }
  size_t LogSize() {
    const auto lock = value_.AcquireUniqueLock();
    return value_.log_.operations().size();
  }
  UserHistoryContents& contents() { return *value_.contents_; }
  // `f` is called each time the operations were applied without the lock.
  void set_while_applying(std::function<void()> f) {
    value_.while_applying_for_test_ = std::move(f);
  }
};

namespace {

using Peer = UserHistoryStorageTestPeer;

uint64_t Fp(absl::string_view key, absl::string_view value) {
  return UserHistoryStorage::Fingerprint(key, value);
}

Entry Stored(absl::string_view key, absl::string_view value, int freq,
             bool removed = false) {
  Entry entry;
  entry.set_key(key);
  entry.set_value(value);
  entry.set_suggestion_freq(freq);
  entry.set_removed(removed);
  return entry;
}

LearnedEntry Learned(absl::string_view key, absl::string_view value,
                     int32_t key_begin = 0, int32_t value_begin = 0) {
  return {.key_begin = key_begin,
          .value_begin = value_begin,
          .key = std::string(key),
          .value = std::string(value),
          .last_access_time = 100};
}

LearnEntries Learn(std::vector<LearnedEntry> entries,
                   std::optional<PrecedingLink> link = std::nullopt) {
  return {.entries = std::move(entries), .link = std::move(link)};
}

struct Committed {
  UserHistoryStorage::CommitReceipt receipt;
  UserHistoryStorage::EntryImages images;
  uint32_t revision = 0;
  uint64_t generation = 0;
};

// As UserHistoryPredictor::Finish() does.
Committed Commit(UserHistoryStorage& storage, uint32_t revision,
                 const std::vector<CommitPart>& parts) {
  const auto lock = storage.AcquireLearningLock();
  Committed committed{.revision = revision};
  for (const CommitPart& part : parts) {
    storage.Apply(part, revision, committed.receipt);
  }
  const auto remember = [&](const Entry& before) {
    if (const auto after = storage.Lookup(before.key(), before.value())) {
      committed.images.try_emplace(Fp(before.key(), before.value()),
                                   after->SerializeAsString());
    }
  };
  for (const auto& [unused_key, unused_value, before] :
       committed.receipt.entries) {
    remember(before);
  }
  if (committed.receipt.history_entry) {
    remember(*committed.receipt.history_entry);
  }
  committed.generation = storage.registration_generation();
  return committed;
}

struct Undone {
  UserHistoryStorage::CommitReceipt receipt;
  UserHistoryStorage::EntryImages images;
  uint64_t generation = 0;
};

Undone Undo(UserHistoryStorage& storage, const Committed& committed) {
  Undone undone{.generation = committed.generation};
  undone.receipt = storage.RevertCommit(committed.receipt, committed.images,
                                        committed.revision, undone.images);
  return undone;
}

// The words of the commit whose texts are in `texts` remain.
void Relearn(UserHistoryStorage& storage, const Undone& undone,
             const std::vector<std::string>& texts,
             std::optional<AddCutWord> cut = std::nullopt) {
  std::vector<UserHistoryStorage::RemainingEntry> remaining;
  for (const auto& [unused_key, unused_value, entry] : undone.receipt.entries) {
    if (std::find(texts.begin(), texts.end(), entry.value()) != texts.end()) {
      remaining.push_back(entry);
    }
  }
  if (cut) remaining.push_back(*cut);
  storage.RelearnRemaining(undone.receipt, remaining, undone.images,
                           undone.generation);
}

void AddCorrection(UserHistory& history, absl::string_view source,
                   absl::string_view key, absl::string_view value,
                   TypingCorrection::Selection selection, uint32_t revision) {
  TypingCorrection* correction = history.add_typing_corrections();
  correction->set_source(Fp(source, ""));
  correction->set_source_bytes(source.size());
  correction->set_stem_selection(selection);
  correction->set_last_revert_id(revision);
  auto* target = correction->add_targets();
  target->set_fingerprint(Fp(key, value));
  target->set_key_suffix_bytes(0);
}

class UserHistoryReplayTest : public testing::TestWithTempUserProfile {
 protected:
  void SetUp() override { Clock::SetClockForUnitTest(&clock_); }
  void TearDown() override {
    Allow();
    StoredFileCalls::SetForUnitTest(nullptr);
    Clock::SetClockForUnitTest(nullptr);
  }

  static std::string Contents(const std::string& path) {
    return FileUtil::GetContents(path).value_or("(none)");
  }
  static void Write(const std::string& path, absl::string_view contents) {
    ASSERT_OK(FileUtil::UnlinkIfExists(path));
    ASSERT_OK(FileUtil::SetContents(path, contents));
  }
  void Seed(const UserHistory& history) {
    ASSERT_OK(FileUtil::UnlinkIfExists(file_));
    storage::EncryptedStringStorage file(file_);
    ASSERT_TRUE(file.Save(history.SerializeAsString()));
  }
  void Seed(const std::vector<Entry>& entries) {
    UserHistory history;
    for (const Entry& entry : entries) *history.add_entries() = entry;
    Seed(history);
  }
  void Block() { ASSERT_EQ(::chmod(file_.c_str(), 0), 0); }
  void Allow() { ::chmod(file_.c_str(), 0600); }

  static std::unique_ptr<UserHistoryStorage> Start() {
    auto storage = std::make_unique<UserHistoryStorage>();
    storage->Wait();
    return storage;
  }
  std::unique_ptr<UserHistoryStorage> StartUnreadable() {
    Block();
    return Start();
  }
  // The file can be read again when the next chance to save comes.
  void Recover(UserHistoryStorage& storage) {
    Allow();
    clock_.Advance(absl::Minutes(1));
    storage.AsyncSave();
    Peer(storage).WaitForReader();
    ASSERT_TRUE(Peer(storage).IsTakenIn());
    EXPECT_TRUE(storage.Wait());
  }

  static int Freq(const UserHistoryStorage& storage, absl::string_view key,
                  absl::string_view value) {
    const auto entry = storage.Lookup(key, value);
    return entry && !entry->removed()
               ? static_cast<int>(entry->suggestion_freq())
               : 0;
  }
  static bool IsLinked(const UserHistoryStorage& storage, absl::string_view key,
                       absl::string_view value, absl::string_view next_key,
                       absl::string_view next_value) {
    const auto entry = storage.Lookup(key, value);
    if (!entry) return false;
    const auto& next = entry->next_entry_fps();
    return std::find(next.begin(), next.end(), Fp(next_key, next_value)) !=
           next.end();
  }

  ClockMock clock_{absl::FromUnixSeconds(1000)};
  const std::string file_ = ConfigFileStream::GetFileName("user://.history.db");
  const std::string mark_ = file_ + ".cleared";
};

TEST_F(UserHistoryReplayTest, LearningIsAddedToTheFile) {
  Entry known = Stored("きょう", "今日", 50);
  known.set_allow_partial_match(true);
  known.add_inner_segment_boundary(7);
  known.add_next_entry_fps(Fp("は", "は"));
  Seed({known, Stored("むかし", "昔", 3)});
  auto storage = StartUnreadable();
  const std::string original = [&] {
    Allow();
    const std::string contents = Contents(file_);
    Block();
    return contents;
  }();

  Commit(*storage, 1, {Learn({Learned("きょう", "今日")})});
  storage->Apply(AddWord{.key = "あした", .value = "明日", .time = 100});
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 1);
  // SYNC_DATA: not saved.
  storage->AsyncSave();
  EXPECT_FALSE(storage->Wait());
  Peer(*storage).WaitForReader();
  Allow();
  EXPECT_EQ(Contents(file_), original);

  Recover(*storage);
  for (const bool restarted : {false, true}) {
    if (restarted) {
      storage.reset();
      storage = Start();
    }
    SCOPED_TRACE(restarted);
    EXPECT_EQ(Freq(*storage, "きょう", "今日"), 51);
    EXPECT_EQ(Freq(*storage, "あした", "明日"), 1);
    EXPECT_EQ(Freq(*storage, "むかし", "昔"), 3);
    const auto entry = storage->Lookup("きょう", "今日");
    ASSERT_TRUE(entry);
    EXPECT_TRUE(entry->allow_partial_match());
    EXPECT_EQ(entry->inner_segment_boundary_size(), 1);
    EXPECT_EQ(entry->next_entry_fps_size(), 1);
  }
}

TEST_F(UserHistoryReplayTest, FileIsReadOnceMoreAtTheEnd) {
  Seed({Stored("きょう", "今日", 50)});
  {
    auto storage = StartUnreadable();
    Commit(*storage, 1, {Learn({Learned("きょう", "今日")})});
    Allow();
  }
  EXPECT_EQ(Freq(*Start(), "きょう", "今日"), 51);

  // A file that looks broken for the first time then is left as it is.
  {
    auto storage = StartUnreadable();
    Commit(*storage, 1, {Learn({Learned("きょう", "今日")})});
    Write(file_, "broken");
  }
  EXPECT_EQ(Contents(file_), "broken");
  EXPECT_EQ(Contents(BrokenFilePath(file_)), "(none)");
}

TEST_F(UserHistoryReplayTest, UndoneCommitIsNotLearned) {
  Seed({Stored("きょう", "今日", 50), Stored("は", "は", 5)});
  auto storage = StartUnreadable();
  // The previous word is only in the file.
  const Committed committed =
      Commit(*storage, 1,
             {Learn({Learned("きょう", "今日")},
                    PrecedingLink{.previous_fp = Fp("は", "は"),
                                  .next_fps = {Fp("きょう", "今日")},
                                  .spaced = Learned("　きょう", "　今日")}),
              CountShown{{{"きょう", "今日"}}}});
  Undo(*storage, committed);
  EXPECT_EQ(Peer(*storage).LogSize(), 0);
  Recover(*storage);
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 50);
  EXPECT_EQ(storage->Lookup("きょう", "今日")->shown_freq(), 0);
  EXPECT_FALSE(IsLinked(*storage, "は", "は", "きょう", "今日"));
  EXPECT_FALSE(storage->Contains("　きょう", "　今日"));
}

TEST_F(UserHistoryReplayTest, CommitIsLinkedToAWordOnlyInTheFile) {
  Seed({Stored("は", "は", 5)});
  auto storage = StartUnreadable();
  Commit(*storage, 1,
         {Learn({Learned("きょう", "今日")},
                PrecedingLink{.previous_fp = Fp("は", "は"),
                              .next_fps = {Fp("きょう", "今日")}})});
  Recover(*storage);
  EXPECT_TRUE(IsLinked(*storage, "は", "は", "きょう", "今日"));
}

TEST_F(UserHistoryReplayTest, ShownWordIsRemovedByTheWholeCount) {
  Entry chosen = Stored("きょう", "今日", 50);
  chosen.set_shown_freq(100);
  Entry rarely = Stored("きょう", "京", 1);
  rarely.set_shown_freq(19);
  Seed({chosen, rarely});
  auto storage = StartUnreadable();
  for (int i = 0; i < 21; ++i) {
    std::vector<CommitPart> parts;
    if (i == 0) parts.push_back(Learn({Learned("きょう", "今日")}));
    parts.push_back(CountShown{{{"きょう", "今日"}, {"きょう", "京"}}});
    Commit(*storage, i + 1, parts);
  }
  Recover(*storage);
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 51);
  EXPECT_EQ(storage->Lookup("きょう", "今日")->shown_freq(), 121);
  EXPECT_EQ(Freq(*storage, "きょう", "京"), 0);
}

TEST_F(UserHistoryReplayTest, DeletedWordsAreDeletedInTheFile) {
  Entry start = Stored("とうきょう", "東京", 5);
  start.add_next_entry_fps(Fp("えき", "駅"));
  Entry phrase = Stored("おおさかに", "大阪に", 5);
  for (const auto& [key, value] :
       {std::pair{"おおさか", "大阪"}, std::pair{"に", "に"}}) {
    const uint32_t k = absl::string_view(key).size();
    const uint32_t v = absl::string_view(value).size();
    phrase.add_inner_segment_boundary(*converter::EncodeLengths(k, v, k, v));
  }
  Seed({Stored("きょう", "今日", 50), start, Stored("えき", "駅", 5), phrase});
  auto storage = StartUnreadable();
  storage->Apply(DeleteWord{.key = "きょう", .value = "今日"});
  storage->Apply(DeleteWord{.key = "とうきょうえき", .value = "東京駅"});
  Commit(*storage, 1, {Learn({Learned("あした", "明日")})});
  storage->Apply(DeleteWord{.key = "あした", .value = "明日"});
  storage->Apply(DeleteWord{.key = "あした", .value = "明日"});
  storage->Apply(DeleteWord{.key = "おおさか", .value = "大阪"});
  EXPECT_EQ(Peer(*storage).LogSize(), 5);
  Recover(*storage);
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 0);
  EXPECT_FALSE(IsLinked(*storage, "とうきょう", "東京", "えき", "駅"));
  EXPECT_EQ(Freq(*storage, "とうきょう", "東京"), 5);
  EXPECT_EQ(Freq(*storage, "おおさかに", "大阪に"), 0);
  EXPECT_EQ(Freq(*storage, "あした", "明日"), 0);

  // Used again after the deletion.
  storage.reset();
  Seed({Stored("きょう", "今日", 50), Stored("いま", "今", 0)});
  storage = StartUnreadable();
  storage->Apply(DeleteWord{.key = "きょう", .value = "今日"});
  Commit(*storage, 1, {Learn({Learned("きょう", "今日")})});
  Recover(*storage);
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 1);

  storage.reset();
  Seed({Stored("きょう", "今日", 50), Stored("いま", "今", 0)});
  storage = StartUnreadable();
  storage->Apply(DeleteWord{.key = "きょう", .value = "今日"});
  storage->Apply(DeleteUnusedWords{});
  Recover(*storage);
  EXPECT_FALSE(storage->Contains("きょう", "今日"));
  EXPECT_FALSE(storage->Contains("いま", "今"));
}

TEST_F(UserHistoryReplayTest, OldestLearningIsDroppedButNoDeletion) {
  Seed({Stored("きえた", "消えた", 50)});
  auto storage = StartUnreadable();
  storage->Apply(DeleteWord{.key = "きえた", .value = "消えた"});
  Commit(*storage, 1, {Learn({Learned("k0", "v0")})});
  storage->Apply(DeleteWord{.key = "k0", .value = "v0"});
  for (int i = 1; i <= 1000; ++i) {
    Commit(*storage, i + 1,
           {Learn({Learned(absl::StrCat("k", i), absl::StrCat("v", i))})});
  }
  EXPECT_EQ(Peer(*storage).LogSize(), 1002);
  Recover(*storage);
  EXPECT_EQ(Freq(*storage, "きえた", "消えた"), 0);
  // The mark of the deletion is there although the commit was dropped.
  ASSERT_TRUE(storage->Lookup("k0", "v0"));
  EXPECT_TRUE(storage->Lookup("k0", "v0")->removed());
  EXPECT_EQ(Freq(*storage, "k1", "v1"), 1);
  EXPECT_EQ(Freq(*storage, "k1000", "v1000"), 1);
}

TEST_F(UserHistoryReplayTest, WordChangedByAnotherFieldStaysAfterUndo) {
  Seed({Stored("きょう", "今日", 50), Stored("あした", "明日", 50)});
  auto storage = StartUnreadable();
  const Committed first =
      Commit(*storage, 1,
             {Learn({Learned("きょう", "今日"), Learned("あした", "明日")}),
              CountShown{{{"きょう", "今日"}, {"あした", "明日"}}}});
  Commit(*storage, 2, {Learn({Learned("きょう", "今日")})});
  Undo(*storage, first);
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 2);
  Recover(*storage);
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 52);
  EXPECT_EQ(storage->Lookup("きょう", "今日")->shown_freq(), 1);
  EXPECT_EQ(Freq(*storage, "あした", "明日"), 50);
  EXPECT_EQ(storage->Lookup("あした", "明日")->shown_freq(), 0);
}

TEST_F(UserHistoryReplayTest, UndoAfterTheFileWasReadKeepsTheFile) {
  UserHistory history;
  *history.add_entries() = Stored("きょう", "今日", 50);
  AddCorrection(history, "きよう", "きょう", "今日", TypingCorrection::SELECTED,
                9);
  Seed(history);
  auto storage = StartUnreadable();
  const Committed committed =
      Commit(*storage, 1,
             {Learn({Learned("きょう", "今日")}),
              RecordManualCorrection{
                  .source = "きよう", .key = "きょう", .value = "今日"}});
  ASSERT_TRUE(committed.receipt.typing_correction);
  Recover(*storage);
  Undone undone = Undo(*storage, committed);
  EXPECT_TRUE(undone.receipt.entries.empty());
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 51);
  const auto match = storage->LookupTypingCorrection("きよう");
  ASSERT_TRUE(match);
  EXPECT_FALSE(match->pending_confirmation_id);
}

TEST_F(UserHistoryReplayTest, PartThatRemainsIsLearned) {
  for (const bool read_before_relearning : {false, true}) {
    SCOPED_TRACE(read_before_relearning);
    Seed({Stored("きょう", "今日", 50), Stored("は", "は", 50)});
    auto storage = StartUnreadable();
    const Committed committed =
        Commit(*storage, 1,
               {Learn({Learned("きょう", "今日"), Learned("は", "は", 9, 6)})});
    const Undone undone = Undo(*storage, committed);
    if (read_before_relearning) {
      storage->Apply(AddWord{.key = "ほか", .value = "他", .time = 100});
      Recover(*storage);
      EXPECT_EQ(Freq(*storage, "きょう", "今日"), 50);
    }
    Relearn(*storage, undone, {"今日"});
    if (!read_before_relearning) Recover(*storage);
    EXPECT_EQ(Freq(*storage, "きょう", "今日"), 51);
    EXPECT_EQ(Freq(*storage, "は", "は"), 50);
  }
}

TEST_F(UserHistoryReplayTest, NothingIsLearnedWithoutItsOwner) {
  Seed({Stored("きょう", "今日", 50)});
  auto storage = StartUnreadable();
  // The field ended, or the next commit came.
  Undo(*storage, Commit(*storage, 1, {Learn({Learned("きょう", "今日")})}));
  storage->Apply(AddWord{.key = "ほか", .value = "他", .time = 100});
  Recover(*storage);
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 50);
}

// A part of a commit is undone, the user deletes a word of it, and what
// remains is found afterwards.
TEST_F(UserHistoryReplayTest, DeletionWhileACommitIsSetAside) {
  enum When { kReadable, kUnreadable, kReadBetween };
  for (const When when : {kReadable, kUnreadable, kReadBetween}) {
    for (const bool known : {false, true}) {
      SCOPED_TRACE(absl::StrCat(when, " ", known));
      std::vector<Entry> entries = {Stored("ほか", "他", 1)};
      if (known) entries.push_back(Stored("きょう", "今日", 50));
      Allow();
      Seed(entries);
      auto storage = when == kReadable ? Start() : StartUnreadable();
      const Undone undone =
          Undo(*storage, Commit(*storage, 1,
                                {Learn({Learned("きょう", "今日"),
                                        Learned("は", "は", 9, 6)})}));
      if (when == kReadBetween) {
        storage->Apply(AddWord{.key = "いま", .value = "今", .time = 100});
        Recover(*storage);
      }
      storage->Apply(DeleteWord{.key = "きょう", .value = "今日"});
      Relearn(*storage, undone, {"今日", "は"});
      if (when == kUnreadable) Recover(*storage);
      EXPECT_EQ(Freq(*storage, "きょう", "今日"), 0);
      EXPECT_EQ(Freq(*storage, "は", "は"), 0);
    }
  }
}

// Deleting a word deletes the longer ones made of it too.
TEST_F(UserHistoryReplayTest, DeletionOfAPartWhileACommitIsSetAside) {
  for (const bool readable : {false, true}) {
    SCOPED_TRACE(readable);
    Allow();
    Seed({Stored("ほか", "他", 1)});
    auto storage = readable ? Start() : StartUnreadable();
    LearnedEntry phrase = Learned("おおさかに", "大阪に");
    phrase.inner_segment_boundary = {*converter::EncodeLengths(12, 6, 12, 6),
                                     *converter::EncodeLengths(3, 3, 3, 3)};
    const Undone undone =
        Undo(*storage, Commit(*storage, 1, {Learn({phrase})}));
    storage->Apply(DeleteWord{.key = "おおさか", .value = "大阪"});
    Relearn(*storage, undone, {"大阪に"});
    if (!readable) Recover(*storage);
    EXPECT_EQ(Freq(*storage, "おおさかに", "大阪に"), 0);
  }
}

TEST_F(UserHistoryReplayTest, CutWordDoesNotBringBackADeletedOne) {
  for (const bool removed : {true, false}) {
    SCOPED_TRACE(removed);
    Allow();
    Seed({Stored("きょうと", "京都", removed ? 0 : 50, removed),
          Stored("は", "は", 5)});
    auto storage = StartUnreadable();
    const Undone undone = Undo(
        *storage,
        Commit(*storage, 1,
               {Learn({Learned("きょうとだいがく", "京都大学")},
                      PrecedingLink{
                          .previous_fp = Fp("は", "は"),
                          .next_fps = {Fp("きょうとだいがく", "京都大学")}})}));
    EXPECT_EQ(undone.receipt.unknown_previous_fp, Fp("は", "は"));
    Relearn(*storage, undone, {},
            AddCutWord{.word = Stored("きょうと", "京都", 1),
                       .previous_fp = undone.receipt.unknown_previous_fp});
    Recover(*storage);
    EXPECT_EQ(Freq(*storage, "きょうと", "京都"), removed ? 0 : 51);
    EXPECT_EQ(IsLinked(*storage, "は", "は", "きょうと", "京都"), !removed);
    EXPECT_FALSE(storage->Contains("きょうとだいがく", "京都大学"));
  }
}

// Typing corrections.

class CorrectionReplayTest : public UserHistoryReplayTest {
 protected:
  // `selection` is the state of the correction of きよう in the file.
  void SeedCorrection(absl::string_view key, absl::string_view value,
                      TypingCorrection::Selection selection,
                      bool usable = true) {
    Allow();
    UserHistory history;
    *history.add_entries() =
        Stored(key, value, usable ? 5 : 0, /*removed=*/!usable);
    AddCorrection(history, "きよう", key, value, selection, 9);
    Seed(history);
  }
  static LearnInferredCorrection Inferred() {
    return {.source = "きよう",
            .key = "きょう",
            .value = "今日",
            .entries = {Learned("きょう", "今日")}};
  }
  static bool IsSelected(const UserHistoryStorage& storage,
                         absl::string_view value) {
    const auto match = storage.LookupTypingCorrection("きよう");
    return match && match->value == value && !match->pending_confirmation_id;
  }
};

TEST_F(CorrectionReplayTest, WeakObservationKeepsTheStateInTheFile) {
  const RecordManualCorrection manual = {
      .source = "きよう", .key = "きょう", .value = "今日"};
  SeedCorrection("きょう", "今日", TypingCorrection::DELETED);
  auto storage = StartUnreadable();
  Commit(*storage, 1, {Learn({Learned("きょう", "今日")}), manual});
  EXPECT_TRUE(storage->LookupTypingCorrection("きよう"));
  Recover(*storage);
  EXPECT_FALSE(storage->LookupTypingCorrection("きよう"));
  EXPECT_TRUE(storage->IsTypingCorrectionDeleted("きよう", "きょう", "今日"));

  storage.reset();
  SeedCorrection("きょう", "京", TypingCorrection::SELECTED);
  storage = StartUnreadable();
  Commit(*storage, 1, {Learn({Learned("きょう", "今日")}), manual});
  Recover(*storage);
  EXPECT_TRUE(IsSelected(*storage, "京"));
}

TEST_F(CorrectionReplayTest, ChoiceConfirmsTheObservationInTheFile) {
  SeedCorrection("きょう", "今日", TypingCorrection::SUGGESTED);
  auto storage = StartUnreadable();
  Commit(*storage, 1, {Inferred()});
  EXPECT_FALSE(IsSelected(*storage, "今日"));
  Recover(*storage);
  EXPECT_TRUE(IsSelected(*storage, "今日"));
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 5);
}

// The user chose 今日 twice while the file, which has 京, was not readable.
TEST_F(CorrectionReplayTest, ChoiceDoesNotConfirmAnotherWordInTheFile) {
  SeedCorrection("きょう", "京", TypingCorrection::SUGGESTED);
  auto storage = StartUnreadable();
  Commit(*storage, 1, {Inferred()});
  const auto match = storage->LookupTypingCorrection("きよう");
  ASSERT_TRUE(match);
  ASSERT_EQ(match->value, "今日");
  Commit(*storage, 2, {ConfirmStoredCorrection{match->origin}});
  EXPECT_TRUE(IsSelected(*storage, "今日"));
  Recover(*storage);
  // As if the file had been readable.
  const auto found = storage->LookupTypingCorrection("きよう");
  ASSERT_TRUE(found);
  EXPECT_EQ(found->value, "京");
  EXPECT_TRUE(found->pending_confirmation_id);
}

TEST_F(CorrectionReplayTest, OldCandidateDoesNotConfirm) {
  SeedCorrection("きょう", "今日", TypingCorrection::SUGGESTED);
  auto storage = StartUnreadable();
  Commit(*storage, 1, {Inferred()});
  converter::TypingCorrectionOrigin origin =
      storage->LookupTypingCorrection("きよう")->origin;
  origin.revision = 77;
  Commit(*storage, 2, {ConfirmStoredCorrection{origin}});
  EXPECT_FALSE(IsSelected(*storage, "今日"));
  EXPECT_EQ(Peer(*storage).LogSize(), 1);
  // Accepted here, though the file has another revision.
  origin.revision = 1;
  Commit(*storage, 3, {ConfirmStoredCorrection{origin}});
  EXPECT_TRUE(IsSelected(*storage, "今日"));
  Recover(*storage);
  EXPECT_TRUE(IsSelected(*storage, "今日"));
}

TEST_F(CorrectionReplayTest, DeletedCorrectionDoesNotComeBack) {
  struct Case {
    absl::string_view value;
    TypingCorrection::Selection selection;
    bool usable;
    bool file_wins;
  };
  for (const Case& c : {
           Case{"今日", TypingCorrection::SUGGESTED, true, false},
           Case{"今日", TypingCorrection::SELECTED, true, false},
           Case{"京", TypingCorrection::SUGGESTED, true, false},
           Case{"京", TypingCorrection::DELETED, true, false},
           Case{"京", TypingCorrection::SELECTED, false, false},
           Case{"京", TypingCorrection::SELECTED, true, true},
       }) {
    SCOPED_TRACE(absl::StrCat(c.value, " ", c.selection, " ", c.usable));
    SeedCorrection("きょう", c.value, c.selection, c.usable);
    auto storage = StartUnreadable();
    const Committed committed = Commit(*storage, 1, {Inferred()});
    const auto match = storage->LookupTypingCorrection("きよう");
    ASSERT_TRUE(match);
    ASSERT_TRUE(storage->DeleteTypingCorrection(match->origin));
    EXPECT_FALSE(storage->DeleteTypingCorrection(match->origin));
    // Undo of the choice does not bring it back either.
    Undo(*storage, committed);
    Recover(*storage);
    const auto found = storage->LookupTypingCorrection("きよう");
    if (c.file_wins) {
      ASSERT_TRUE(found);
      EXPECT_EQ(found->value, "京");
    } else {
      EXPECT_FALSE(found);
      EXPECT_TRUE(
          storage->IsTypingCorrectionDeleted("きよう", "きょう", "今日"));
    }
  }
}

// Clearing.

TEST_F(CorrectionReplayTest, ClearLastsAfterARestart) {
  SeedCorrection("きょう", "今日", TypingCorrection::SELECTED);
  auto storage = StartUnreadable();
  EXPECT_TRUE(storage->ClearTypingCorrections());
  EXPECT_NE(Contents(mark_), "(none)");
  // Never readable until the end.
  storage.reset();
  Allow();

  storage = Start();
  EXPECT_FALSE(storage->LookupTypingCorrection("きよう"));
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 5);
  // The next change saves the clear. What is learned later stays.
  const std::string mark = Contents(mark_);
  Commit(*storage, 1, {Inferred()});
  ASSERT_TRUE(storage->Save());
  EXPECT_EQ(Contents(mark_), "(none)");
  Write(mark_, mark);  // As if it could not be removed.
  storage.reset();
  storage = Start();
  EXPECT_TRUE(storage->LookupTypingCorrection("きよう"));
}

TEST_F(CorrectionReplayTest, ClearIsAppliedOnceTheFileIsRead) {
  SeedCorrection("きょう", "今日", TypingCorrection::SELECTED);
  auto storage = StartUnreadable();
  EXPECT_TRUE(storage->ClearTypingCorrections());
  Peer(*storage).WaitForReader();
  Commit(*storage, 1, {Inferred()});
  Recover(*storage);
  EXPECT_TRUE(storage->LookupTypingCorrection("きよう"));
  EXPECT_FALSE(IsSelected(*storage, "今日"));
  EXPECT_EQ(Contents(mark_), "(none)");
}

TEST_F(CorrectionReplayTest, ClearOfAReadableFileLeavesNoMark) {
  SeedCorrection("きょう", "今日", TypingCorrection::SELECTED);
  Write(BrokenFilePath(file_), "earlier");
  auto storage = Start();
  EXPECT_TRUE(storage->ClearTypingCorrections());
  EXPECT_TRUE(storage->Save());
  EXPECT_EQ(Contents(mark_), "(none)");
  EXPECT_EQ(Contents(BrokenFilePath(file_)), "(none)");
  EXPECT_FALSE(Start()->LookupTypingCorrection("きよう"));
}

TEST_F(CorrectionReplayTest, ClearThatCannotBeSavedFails) {
  SeedCorrection("きょう", "今日", TypingCorrection::SELECTED);
  auto storage = Start();
  const std::string tmp = file_ + ".tmp";
  ASSERT_OK(FileUtil::CreateDirectory(tmp));
  EXPECT_FALSE(storage->ClearTypingCorrections());
  EXPECT_TRUE(Start()->LookupTypingCorrection("きよう"));
  ASSERT_OK(FileUtil::RemoveDirectory(tmp));
  EXPECT_TRUE(storage->ClearTypingCorrections());
  EXPECT_FALSE(Start()->LookupTypingCorrection("きよう"));
}

TEST_F(CorrectionReplayTest, ClearRemovesAFileFoundBroken) {
  for (const bool broken_at_start : {true, false}) {
    SCOPED_TRACE(broken_at_start);
    SeedCorrection("きょう", "今日", TypingCorrection::SELECTED);
    if (broken_at_start) Write(file_, "broken");
    auto storage = broken_at_start ? Start() : StartUnreadable();
    EXPECT_TRUE(storage->ClearTypingCorrections());
    Peer(*storage).WaitForReader();
    if (!broken_at_start) {
      Allow();
      Write(file_, "broken");
      clock_.Advance(absl::Minutes(1));
      storage->AsyncSave();
      Peer(*storage).WaitForReader();
    }
    storage->AsyncSave();
    EXPECT_TRUE(storage->Wait());
    EXPECT_NE(Contents(file_), "broken");
    EXPECT_EQ(Contents(BrokenFilePath(file_)), "(none)");
    EXPECT_EQ(Contents(mark_), "(none)");
  }
}

TEST_F(CorrectionReplayTest, WrongMarkClearsOnce) {
  for (const absl::string_view wrong : {"", "wrong", "0000000000000000"}) {
    SCOPED_TRACE(wrong);
    SeedCorrection("きょう", "今日", TypingCorrection::SELECTED);
    Write(mark_, wrong);
    // A storage that is not used does not change it.
    Start().reset();
    EXPECT_EQ(Contents(mark_), wrong);
    auto storage = Start();
    EXPECT_FALSE(storage->LookupTypingCorrection("きよう"));
    Commit(*storage, 1, {Inferred()});
    storage.reset();
    EXPECT_TRUE(Start()->LookupTypingCorrection("きよう"));
  }
}

TEST_F(CorrectionReplayTest, MarkThatCannotBeReadHoldsUpTheHistory) {
  SeedCorrection("きょう", "今日", TypingCorrection::SELECTED);
  Write(mark_, "0000000000000001");
  ASSERT_EQ(::chmod(mark_.c_str(), 0), 0);
  auto storage = Start();
  EXPECT_FALSE(Peer(*storage).IsTakenIn());
  ASSERT_EQ(::chmod(mark_.c_str(), 0600), 0);
  Recover(*storage);
  EXPECT_FALSE(storage->LookupTypingCorrection("きよう"));
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 5);
}

TEST_F(CorrectionReplayTest, MarkWithoutAFile) {
  Write(mark_, "0000000000000001");
  auto storage = Start();
  Commit(*storage, 1, {Inferred()});
  storage.reset();
  EXPECT_TRUE(Start()->LookupTypingCorrection("きよう"));
}

class FailMark : public StoredFileCalls {
 public:
  FailMark() { SetForUnitTest(this); }
  ~FailMark() override { SetForUnitTest(nullptr); }
  int Rename(const char* from, const char* to) override {
    if (!absl::EndsWith(to, ".cleared"))
      return StoredFileCalls::Rename(from, to);
    errno = EIO;
    return -1;
  }
};

TEST_F(CorrectionReplayTest, ClearThatCannotBeRecordedFails) {
  SeedCorrection("きょう", "今日", TypingCorrection::SELECTED);
  auto storage = StartUnreadable();
  {
    FailMark fail;
    EXPECT_FALSE(storage->ClearTypingCorrections());
    Peer(*storage).WaitForReader();
  }
  // It works while the server runs.
  Recover(*storage);
  EXPECT_FALSE(storage->LookupTypingCorrection("きよう"));
}

TEST_F(CorrectionReplayTest, WholeHistoryIsClearedWithoutReadingIt) {
  SeedCorrection("きょう", "今日", TypingCorrection::SELECTED);
  auto storage = StartUnreadable();
  EXPECT_TRUE(storage->ClearTypingCorrections());
  Peer(*storage).WaitForReader();
  const Committed committed =
      Commit(*storage, 1, {Learn({Learned("きょう", "今日")})});
  const Undone undone = Undo(*storage, committed);
  EXPECT_TRUE(storage->Clear());
  EXPECT_EQ(Contents(file_), "(none)");
  EXPECT_EQ(Contents(mark_), "(none)");
  Relearn(*storage, undone, {"今日"});
  EXPECT_TRUE(storage->IsEmpty());

  storage->Apply(AddWord{.key = "あした", .value = "明日", .time = 100});
  storage->AsyncSave();
  EXPECT_TRUE(storage->Wait());
  storage.reset();
  storage = Start();
  EXPECT_EQ(Freq(*storage, "あした", "明日"), 1);
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 0);
}

#ifdef __APPLE__
TEST_F(CorrectionReplayTest, FileThatCannotBeRemovedIsReplacedLater) {
  SeedCorrection("きょう", "今日", TypingCorrection::SELECTED);
  auto storage = Start();
  ASSERT_EQ(::chflags(file_.c_str(), UF_IMMUTABLE), 0);
  EXPECT_FALSE(storage->Clear());
  EXPECT_TRUE(storage->IsEmpty());
  storage->AsyncSave();
  EXPECT_FALSE(storage->Wait());
  ASSERT_EQ(::chflags(file_.c_str(), 0), 0);
  storage->AsyncSave();
  EXPECT_TRUE(storage->Wait());
  EXPECT_EQ(Contents(file_), "(none)");
}
#endif  // __APPLE__

// When the file is read again.

class CountReads : public StoredFileCalls {
 public:
  explicit CountReads(std::string path) : path_(std::move(path)) {
    SetForUnitTest(this);
  }
  ~CountReads() override { SetForUnitTest(nullptr); }
  int Open(const char* path, int flags, mode_t mode) override {
    if (path_ == path) {
      ++count;
      if (hold) {
        held.Notify();
        release.WaitForNotification();
      }
    }
    return StoredFileCalls::Open(path, flags, mode);
  }
  std::atomic<int> count = 0;
  std::atomic<bool> hold = false;
  absl::Notification held;
  absl::Notification release;

 private:
  const std::string path_;
};

TEST_F(UserHistoryReplayTest, ReadingIsTriedEvery30Seconds) {
  Seed({Stored("きょう", "今日", 50)});
  auto storage = StartUnreadable();
  CountReads reads(file_);
  const auto save = [&] {
    storage->AsyncSave();
    Peer(*storage).WaitForReader();
    return reads.count.exchange(0);
  };
  EXPECT_EQ(save(), 1);
  EXPECT_EQ(save(), 0);
  clock_.Advance(absl::Seconds(29));
  EXPECT_EQ(save(), 0);
  // Nothing was learned, so nothing failed.
  EXPECT_TRUE(storage->Wait());
  clock_.Advance(absl::Seconds(1));
  EXPECT_EQ(save(), 1);
  // The user does not wait.
  storage->ClearTypingCorrections();
  Peer(*storage).WaitForReader();
  EXPECT_EQ(reads.count.exchange(0), 1);
  storage.reset();
  EXPECT_EQ(reads.count, 1);
}

TEST_F(UserHistoryReplayTest, TypingGoesOnWhileTheDiskDoesNotRespond) {
  Seed({Stored("きょう", "今日", 50)});
  auto storage = StartUnreadable();
  Allow();
  CountReads reads(file_);
  reads.hold = true;
  storage->AsyncSave();
  reads.held.WaitForNotification();
  reads.hold = false;
  Commit(*storage, 1, {Learn({Learned("きょう", "今日")})});
  storage->AsyncSave();
  EXPECT_FALSE(storage->Wait());
  // The contents read before the clear are not used.
  EXPECT_TRUE(storage->Clear());
  storage->Apply(AddWord{.key = "あした", .value = "明日", .time = 100});
  EXPECT_TRUE(storage->Save());
  reads.release.Notify();
  Peer(*storage).WaitForReader();
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 0);
  storage.reset();
  storage = Start();
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 0);
  EXPECT_EQ(Freq(*storage, "あした", "明日"), 1);
}

TEST_F(UserHistoryReplayTest, FileThatLookedBrokenOnceIsTakenIn) {
  Seed({Stored("きょう", "今日", 50)});
  const std::string original = Contents(file_);
  Write(file_, original.substr(0, 40));
  auto storage = Start();
  Commit(*storage, 1, {Learn({Learned("きょう", "今日")})});
  Write(file_, original);
  storage->AsyncSave();
  EXPECT_TRUE(storage->Wait());
  EXPECT_EQ(Freq(*storage, "きょう", "今日"), 51);
  EXPECT_EQ(Contents(BrokenFilePath(file_)), "(none)");
}

TEST_F(UserHistoryReplayTest, FileThatLookedBrokenOnceIsReadWithoutLearning) {
  Seed({Stored("きょう", "今日", 50)});
  const std::string original = Contents(file_);
  for (const bool save : {false, true}) {
    SCOPED_TRACE(save);
    Write(file_, original.substr(0, 40));
    auto storage = Start();
    EXPECT_EQ(Freq(*storage, "きょう", "今日"), 0);
    Write(file_, original);
    if (save) {
      storage->AsyncSave();
    } else {
      storage->RetryReading();
    }
    Peer(*storage).WaitForReader();
    EXPECT_EQ(Freq(*storage, "きょう", "今日"), 50);
    EXPECT_EQ(Contents(file_), original);
  }

  // A broken one is put aside only for something to save.
  Write(file_, "broken");
  auto storage = Start();
  for (int i = 0; i < 3; ++i) {
    storage->AsyncSave();
    Peer(*storage).WaitForReader();
    EXPECT_TRUE(storage->Wait());
    clock_.Advance(absl::Minutes(1));
  }
  EXPECT_EQ(Contents(file_), "broken");
  EXPECT_EQ(Contents(BrokenFilePath(file_)), "(none)");
  Commit(*storage, 1, {Learn({Learned("あした", "明日")})});
  storage->AsyncSave();
  EXPECT_TRUE(storage->Wait());
  EXPECT_EQ(Contents(BrokenFilePath(file_)), "broken");
  storage.reset();
  EXPECT_EQ(Freq(*Start(), "あした", "明日"), 1);
}

// Only the mark of a clear was not readable, and then the history was lost.
TEST_F(UserHistoryReplayTest, NewHistoryIsSavedAfterOnlyTheMarkWasUnreadable) {
  for (const bool broken : {false, true}) {
    SCOPED_TRACE(broken);
    Seed({Stored("きょう", "今日", 50)});
    Write(mark_, "mark");
    ASSERT_EQ(::chmod(mark_.c_str(), 0), 0);
    auto storage = Start();
    EXPECT_EQ(Freq(*storage, "きょう", "今日"), 0);  // Not taken in.
    ASSERT_OK(FileUtil::Unlink(mark_));
    ASSERT_OK(FileUtil::Unlink(file_));
    if (broken) Write(file_, "broken");
    Commit(*storage, 1, {Learn({Learned("あした", "明日")})});
    for (int i = 0; i < 3; ++i) {
      clock_.Advance(absl::Minutes(1));
      storage->AsyncSave();
      Peer(*storage).WaitForReader();
      storage->Wait();
    }
    EXPECT_TRUE(Peer(*storage).IsTakenIn());
    storage.reset();
    EXPECT_EQ(Freq(*Start(), "あした", "明日"), 1);
  }
}

// The same random operations give the same history whether the file was
// readable or not.
TEST_F(UserHistoryReplayTest, SameResultAsWithAReadableFile) {
  constexpr absl::string_view kWords[] = {"あ", "い", "う", "え", "お", "か"};
  // The differences that are allowed appear only with some operations:
  // - A deletion leaves a mark even if the word was already dropped from the
  //   file, as one shown too often and then deleted with the unused ones.
  // - A new word that was undone leaves a mark only in a readable history.
  // Words committed after a mark are linked to it.
  enum Kind { kPlain, kDeletesUnused, kUndoes, kKinds };
  const auto describe = [&](UserHistoryStorage& storage, Kind kind) {
    std::map<std::string, std::string> result;
    storage.ForEach([&](uint64_t, const Entry& entry) {
      if (kind != kPlain && entry.removed()) return true;
      Entry compared = entry;
      if (kind != kPlain) compared.clear_next_entry_fps();
      // Unset is the same as 0.
      compared.set_suggestion_freq(entry.suggestion_freq());
      compared.set_shown_freq(entry.shown_freq());
      result[entry.key()] = compared.ShortDebugString();
      return true;
    });
    for (const absl::string_view word : kWords) {
      std::string& correction = result[absl::StrCat("correction ", word)];
      if (const auto match = storage.LookupTypingCorrection(word)) {
        absl::StrAppend(&correction, match->value, " ",
                        match->pending_confirmation_id.has_value());
      }
      for (const absl::string_view target : kWords) {
        if (storage.IsTypingCorrectionDeleted(word, target, target)) {
          absl::StrAppend(&correction, " not ", target);
        }
      }
    }
    return result;
  };
  const std::string readable_file = file_ + ".readable";
  int choices = 0, deletions = 0, undone = 0;
  for (int seed = 0; seed < 600; ++seed) {
    SCOPED_TRACE(seed);
    const Kind kind = static_cast<Kind>(seed % kKinds);
    std::seed_seq seq{seed};
    std::mt19937 random(seq);  // The same in every run.
    const auto word = [&] {
      return std::string(kWords[absl::Uniform(random, 0, 6)]);
    };
    UserHistory history;
    for (const absl::string_view w : kWords) {
      if (absl::Bernoulli(random, 0.5)) {
        Entry entry = Stored(w, w, absl::Uniform(random, 1, 60));
        entry.set_shown_freq(absl::Uniform(random, 0, 100));
        *history.add_entries() = entry;
      }
    }
    if (history.entries().empty()) continue;  // Nothing to be read.
    for (const absl::string_view w : kWords) {
      const std::string target = word();
      if (w == target || absl::Bernoulli(random, 0.5)) continue;
      AddCorrection(
          history, w, target, target,
          static_cast<TypingCorrection::Selection>(absl::Uniform(random, 0, 3)),
          1);
    }
    Allow();
    Seed(history);
    ASSERT_OK(FileUtil::UnlinkIfExists(readable_file));
    ASSERT_OK(FileUtil::CopyFile(file_, readable_file));
    auto readable = std::make_unique<UserHistoryStorage>(readable_file);
    readable->Wait();
    auto unreadable = StartUnreadable();
    UserHistoryStorage* const storages[] = {readable.get(), unreadable.get()};

    std::optional<Committed> last[2];
    for (int i = 0; i < 40; ++i) {
      const uint32_t revision = i + 100;
      const int operation = absl::Uniform(random, 0, 14);
      const std::string a = word(), b = word(), c = word();
      std::vector<CommitPart> parts[2];
      const auto add_part = [&parts](const CommitPart& part) {
        for (auto& p : parts) p.push_back(part);
      };
      if (operation == 0) {
        for (auto* storage : storages) {
          storage->Apply(DeleteWord{.key = a, .value = a});
        }
        continue;
      }
      if (operation == 1) {
        for (auto* storage : storages) {
          storage->Apply(AddWord{.key = a, .value = a, .time = 100});
        }
        continue;
      }
      if (operation == 2 && kind == kDeletesUnused) {
        for (auto* storage : storages) storage->Apply(DeleteUnusedWords{});
        continue;
      }
      if (operation <= 4 && kind == kUndoes) {
        if (!last[0]) continue;
        ++undone;
        for (int k = 0; k < 2; ++k) {
          const Undone undo = Undo(*storages[k], *last[k]);
          if (operation == 4) Relearn(*storages[k], undo, {a, b});
          last[k].reset();
        }
        continue;
      }
      // What the user sees is what is in memory.
      const auto seen = unreadable->LookupTypingCorrection(a);
      const auto stored = readable->LookupTypingCorrection(a);
      const bool same = seen && stored && seen->value == stored->value;
      if (operation == 5) {
        if (!same) continue;
        ++deletions;
        EXPECT_TRUE(readable->DeleteTypingCorrection(stored->origin));
        EXPECT_TRUE(unreadable->DeleteTypingCorrection(seen->origin));
        continue;
      }
      std::string learned = b;
      if (operation <= 7 && seen && seen->pending_confirmation_id) {
        // The stored correction was chosen. With another one in the file, the
        // choice would have been an inferred one, which changes nothing.
        ++choices;
        learned = seen->value;
        parts[1].push_back(ConfirmStoredCorrection{seen->origin});
        if (same && stored->pending_confirmation_id) {
          parts[0].push_back(ConfirmStoredCorrection{stored->origin});
        }
      } else if (operation == 8 && a != b) {
        add_part(LearnInferredCorrection{
            .source = a, .key = b, .value = b, .entries = {Learned(b, b)}});
      }
      std::vector<LearnedEntry> entries = {Learned(learned, learned)};
      if (operation == 9 && c != learned)
        entries.push_back(Learned(c, c, 3, 3));
      add_part(
          Learn(entries, PrecedingLink{.previous_fp = Fp(c, c),
                                       .next_fps = {Fp(learned, learned)}}));
      if (operation == 10 && a != b) {
        add_part(RecordManualCorrection{.source = a, .key = b, .value = b});
      }
      // How often a word was shown is not undone.
      if (kind != kUndoes) add_part(CountShown{{{a, a}, {b, b}}});
      for (int k = 0; k < 2; ++k) {
        last[k] = Commit(*storages[k], revision, parts[k]);
      }
    }
    Recover(*unreadable);
    EXPECT_EQ(describe(*unreadable, kind), describe(*readable, kind));
    if (HasFailure()) return;
  }
  EXPECT_GT(choices, 100);
  EXPECT_GT(deletions, 100);
  EXPECT_GT(undone, 100);
}

// The operations change while they are applied to the file.
TEST_F(UserHistoryReplayTest, UndoWhileTakingIn) {
  // Once, or every time until the lock is held.
  for (const int changes : {1, 100}) {
    SCOPED_TRACE(changes);
    Allow();
    Seed({Stored("きょう", "今日", 50), Stored("あした", "明日", 50)});
    auto storage = StartUnreadable();
    Commit(*storage, 1, {Learn({Learned("あした", "明日")})});
    Committed last = Commit(*storage, 2, {Learn({Learned("きょう", "今日")})});
    int calls = 0;
    Peer(*storage).set_while_applying([&] {
      if (++calls > changes) return;
      Undo(*storage, last);
      last = Commit(*storage, calls + 2, {Learn({Learned("きょう", "今日")})});
    });
    Recover(*storage);
    EXPECT_EQ(calls, changes == 1 ? 2 : 3);
    EXPECT_EQ(Freq(*storage, "きょう", "今日"), 51);
    EXPECT_EQ(Freq(*storage, "あした", "明日"), 51);
  }
}

TEST_F(UserHistoryReplayTest, ManyOperationsAreAppliedQuickly) {
  std::vector<Entry> entries;
  for (int i = 0; i < 10000; ++i) {
    entries.push_back(Stored(absl::StrCat("k", i), absl::StrCat("v", i), 5));
  }
  Seed(entries);
  auto storage = StartUnreadable();
  for (int i = 0; i < 1000; ++i) {
    Commit(*storage, i + 1,
           {Learn({Learned(absl::StrCat("k", i), absl::StrCat("v", i))})});
    if (i % 10 == 0) {
      storage->Apply(DeleteWord{.key = absl::StrCat("k", i + 5000),
                                .value = absl::StrCat("v", i + 5000)});
    }
  }
  const absl::Time start = absl::Now();
  Recover(*storage);
  const absl::Duration elapsed = absl::Now() - start;
  RecordProperty("take_in_and_save_ms",
                 static_cast<int>(absl::ToInt64Milliseconds(elapsed)));
  std::cout << "taken in and saved in " << elapsed << std::endl;
  EXPECT_EQ(Freq(*storage, "k0", "v0"), 6);
  EXPECT_EQ(Freq(*storage, "k5000", "v5000"), 0);
}

}  // namespace
}  // namespace mozc::prediction
