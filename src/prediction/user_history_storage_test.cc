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

#include <sys/stat.h>

#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "base/config_file_stream.h"
#include "base/file/temp_dir.h"
#include "base/file_util.h"
#include "base/stored_file.h"
#include "base/thread.h"
#include "prediction/user_history_operation.h"
#include "storage/encrypted_string_storage.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"
#include "testing/test_peer.h"

namespace mozc::prediction {

using Entry = UserHistoryStorage::Entry;

Entry MakeEntry(int i) {
  Entry entry;
  entry.set_key(absl::StrCat("key", i));
  entry.set_value(absl::StrCat("value", i));
  return entry;
}

class UserHistoryStorageTest : public testing::TestWithTempUserProfile {};

class UserHistoryStorageTestPeer
    : public testing::TestPeer<UserHistoryStorage> {
 public:
  using testing::TestPeer<UserHistoryStorage>::TestPeer;

  PEER_METHOD(AsyncLoad);
  PEER_METHOD(Load);

  void Insert(Entry entry) {
    const auto lock = value_.AcquireUniqueLock();
    value_.contents_->Insert(std::move(entry));
  }
  void Erase(absl::Span<const uint64_t> fps) {
    const auto lock = value_.AcquireUniqueLock();
    value_.contents_->Erase(fps);
  }
  Entry* MutableLookup(uint64_t fp) {
    const auto lock = value_.AcquireUniqueLock();
    return value_.contents_->MutableLookup(fp);
  }
  UserHistoryContents& contents() { return *value_.contents_; }
};

// Changes the contents without an operation.
UserHistoryContents& Contents(UserHistoryStorage& storage) {
  return UserHistoryStorageTestPeer(storage).contents();
}

TEST_F(UserHistoryStorageTest, TypingCorrectionsPersistAndUndoIndependently) {
  UserHistoryStorage storage;
  storage.Wait();
  Entry entry;
  entry.set_key("ください");
  entry.set_value("下さい");
  entry.set_suggestion_freq(1);
  UserHistoryStorageTestPeer(storage).Insert(entry);
  const auto first = Contents(storage).RecordTypingCorrection(
      "くだしあ", "ください", "下さい", 1);
  ASSERT_TRUE(first);
  const auto checked = storage.LookupTypingCorrection("くだしあ");
  ASSERT_TRUE(checked.has_value());
  EXPECT_EQ(checked->pending_confirmation_id, 1);
  const auto second =
      Contents(storage).ConfirmTypingCorrection("くだしあ", "下さい", 1, 2);
  ASSERT_TRUE(second);
  Contents(storage).RevertTypingCorrection(
      *first, 1);  // A newer edit owns this mapping.
  ASSERT_TRUE(storage.Save());
  ASSERT_TRUE(UserHistoryStorageTestPeer(storage).Load());
  const auto match = storage.LookupTypingCorrection("くだしあ");
  ASSERT_TRUE(match);
  EXPECT_EQ(match->value, "下さい");
  EXPECT_FALSE(match->pending_confirmation_id.has_value());
  Contents(storage).RevertTypingCorrection(*second, 2);
  ASSERT_TRUE(storage.LookupTypingCorrection("くだしあ"));
  EXPECT_EQ(storage.LookupTypingCorrection("くだしあ")->pending_confirmation_id,
            1);
  Contents(storage).RevertTypingCorrection(*first, 1);
  EXPECT_FALSE(storage.LookupTypingCorrection("くだしあ"));
  ASSERT_TRUE(Contents(storage).RecordTypingCorrection("くだしあ", "ください",
                                                       "下さい", 3));
  storage.Clear();
  EXPECT_FALSE(storage.LookupTypingCorrection("くだしあ"));
}

TEST_F(UserHistoryStorageTest, DeletedTypingCorrectionStaysDeleted) {
  TempFile file(testing::MakeTempFileOrDie());
  UserHistoryStorage storage(file.path());
  storage.Wait();
  Entry entry;
  entry.set_key("ください");
  entry.set_value("下さい");
  entry.set_suggestion_freq(1);
  UserHistoryStorageTestPeer(storage).Insert(entry);
  ASSERT_TRUE(Contents(storage).RecordTypingCorrection("くだしあ", "ください",
                                                       "下さい", 1));
  EXPECT_FALSE(
      storage.IsTypingCorrectionDeleted("くだしあ", "ください", "下さい"));
  const auto match = storage.LookupTypingCorrection("くだしあ");
  ASSERT_TRUE(match);
  ASSERT_TRUE(storage.DeleteTypingCorrection(match->origin));
  EXPECT_FALSE(storage.LookupTypingCorrection("くだしあ"));
  // The history entry of the corrected spelling remains, but the deletion
  // must still be visible to inference, also after a reload.
  ASSERT_TRUE(storage.Lookup("ください", "下さい"));
  ASSERT_TRUE(storage.Save());
  ASSERT_TRUE(UserHistoryStorageTestPeer(storage).Load());
  EXPECT_TRUE(
      storage.IsTypingCorrectionDeleted("くだしあ", "ください", "下さい"));
  EXPECT_FALSE(
      storage.IsTypingCorrectionDeleted("くだしあ", "ください", "ください"));
  EXPECT_FALSE(
      storage.IsTypingCorrectionDeleted("くだしい", "ください", "下さい"));
  EXPECT_FALSE(storage.LookupTypingCorrection("くだしあ"));

  // Older clients only read the legacy fields. They must not see the
  // deleted mapping as a live one.
  storage::EncryptedStringStorage on_disk(file.path());
  std::string saved;
  ASSERT_TRUE(on_disk.Load(&saved));
  user_history_predictor::UserHistory proto;
  ASSERT_TRUE(proto.ParseFromString(saved));
  ASSERT_EQ(proto.typing_corrections_size(), 1);
  EXPECT_FALSE(proto.typing_corrections(0).has_target());
}

TEST_F(UserHistoryStorageTest, UsedTypingCorrectionDoesNotAgeOut) {
  UserHistoryStorage storage;
  storage.Wait();
  const auto record = [&](absl::string_view before, absl::string_view key,
                          absl::string_view value, uint32_t revert_id) {
    Entry entry;
    entry.set_key(key);
    entry.set_value(value);
    entry.set_suggestion_freq(1);
    UserHistoryStorageTestPeer(storage).Insert(entry);
    return Contents(storage).RecordTypingCorrection(before, key, value,
                                                    revert_id);
  };
  ASSERT_TRUE(record("くだしあ", "ください", "下さい", 1));
  const auto used = storage.LookupTypingCorrection("くだしあ");
  ASSERT_TRUE(used);
  // Many newer corrections fill the bounded cache. The one in use is
  // touched whenever it is committed, so it stays.
  for (int i = 0; i < 400; ++i) {
    ASSERT_TRUE(record(absl::StrCat("source", i), absl::StrCat("key", i),
                       absl::StrCat("value", i), i + 2));
    if (i % 100 == 0) Contents(storage).TouchTypingCorrection(used->origin);
  }
  EXPECT_TRUE(storage.LookupTypingCorrection("くだしあ"));
  // An untouched old one is evicted.
  EXPECT_FALSE(storage.LookupTypingCorrection("source0"));
}

TEST_F(UserHistoryStorageTest, OnlyConfirmsThePendingObservationOnce) {
  UserHistoryStorage storage;
  storage.Wait();
  Entry entry;
  entry.set_key("ください");
  entry.set_value("下さい");
  entry.set_suggestion_freq(1);
  UserHistoryStorageTestPeer(storage).Insert(entry);
  ASSERT_TRUE(Contents(storage).RecordTypingCorrection("くだしあ", "ください",
                                                       "下さい", 1));
  EXPECT_FALSE(
      Contents(storage).ConfirmTypingCorrection("くだしあ", "下さい", 9, 2));
  EXPECT_FALSE(
      Contents(storage).ConfirmTypingCorrection("くだしあ", "ください", 1, 2));
  const auto change =
      Contents(storage).ConfirmTypingCorrection("くだしあ", "下さい", 1, 2);
  ASSERT_TRUE(change);
  EXPECT_FALSE(
      Contents(storage).ConfirmTypingCorrection("くだしあ", "下さい", 1, 3));
  ASSERT_TRUE(storage.Save());
  ASSERT_TRUE(UserHistoryStorageTestPeer(storage).Load());
  const auto match = storage.LookupTypingCorrection("くだしあ");
  ASSERT_TRUE(match);
  EXPECT_FALSE(match->pending_confirmation_id.has_value());
  Contents(storage).RevertTypingCorrection(*change, 2);
  EXPECT_TRUE(
      Contents(storage).ConfirmTypingCorrection("くだしあ", "下さい", 1, 4));
}

TEST_F(UserHistoryStorageTest, OlderTypingCorrectionMatchesInsidePhrase) {
  user_history_predictor::UserHistory proto;
  auto* entry = proto.add_entries();
  entry->set_key("ください");
  entry->set_value("下さい");
  entry->set_suggestion_freq(1);
  auto* old = proto.add_typing_corrections();
  old->set_source(UserHistoryStorage::Fingerprint("くだしあ", ""));
  old->set_target(UserHistoryStorage::Fingerprint(*entry));
  old->set_observations(2);
  TempFile file(testing::MakeTempFileOrDie());
  ASSERT_OK(FileUtil::Unlink(file.path()));
  storage::EncryptedStringStorage on_disk(file.path());
  ASSERT_TRUE(on_disk.Save(proto.SerializeAsString()));
  UserHistoryStorage history(file.path());
  history.Wait();
  // Old profiles did not distinguish manual edits from explicit choices.
  const auto pending = history.LookupTypingCorrection("くだしあ");
  ASSERT_TRUE(pending && pending->pending_confirmation_id);
  EXPECT_TRUE(history.LookupTypingCorrectionSpans("おくってくだしあ").empty());
  ASSERT_TRUE(Contents(history).ConfirmTypingCorrection(pending->origin, 5));
  const auto matches = history.LookupTypingCorrectionSpans("おくってくだしあ");
  ASSERT_EQ(matches.size(), 1);
  EXPECT_EQ(matches.front().match.value, "下さい");
}

TEST_F(UserHistoryStorageTest, EmbeddedCorrectionTracksItsCommittedEntry) {
  UserHistoryStorage storage;
  storage.Wait();
  Entry entry;
  entry.set_key("くださいね");
  entry.set_value("下さいね");
  entry.set_suggestion_freq(1);
  UserHistoryStorageTestPeer(storage).Insert(entry);
  const size_t suffix = std::string("ね").size();
  ASSERT_TRUE(Contents(storage).RecordTypingCorrection(
      "くだしあ", entry.key(), entry.value(), 1, suffix));
  EXPECT_TRUE(
      storage.LookupTypingCorrectionSpans("おくってくだしあね").empty());
  ASSERT_TRUE(
      Contents(storage).ConfirmTypingCorrection("くだしあ", "下さい", 1, 2));
  ASSERT_TRUE(storage.Save());
  ASSERT_TRUE(UserHistoryStorageTestPeer(storage).Load());
  const auto spans = storage.LookupTypingCorrectionSpans("おくってくだしあね");
  ASSERT_EQ(spans.size(), 1);
  EXPECT_EQ(spans[0].byte_offset, std::string("おくって").size());
  EXPECT_EQ(spans[0].byte_length, std::string("くだしあ").size());
  EXPECT_EQ(spans[0].match.key, "ください");
  EXPECT_EQ(spans[0].match.value, "下さい");
  entry.set_removed(true);
  UserHistoryStorageTestPeer(storage).Insert(entry);
  EXPECT_TRUE(
      storage.LookupTypingCorrectionSpans("おくってくだしあね").empty());
}

TEST_F(UserHistoryStorageTest, OldSharedCompoundSelectionRequiresANewChoice) {
  user_history_predictor::UserHistory proto;
  auto* entry = proto.add_entries();
  entry->set_key("ほうがくぶ");
  entry->set_value("法学部");
  entry->set_suggestion_freq(1);
  auto* old = proto.add_typing_corrections();
  old->set_source(UserHistoryStorage::Fingerprint("こうがく", ""));
  old->set_explicitly_selected(true);
  auto* target = old->add_targets();
  target->set_fingerprint(UserHistoryStorage::Fingerprint(*entry));
  target->set_key_suffix_bytes(std::string("ぶ").size());
  target->set_value_suffix_bytes(std::string("部").size());
  TempFile file(testing::MakeTempFileOrDie());
  ASSERT_OK(FileUtil::Unlink(file.path()));
  storage::EncryptedStringStorage on_disk(file.path());
  ASSERT_TRUE(on_disk.Save(proto.SerializeAsString()));
  UserHistoryStorage history(file.path());
  history.Wait();
  const auto stem = history.LookupTypingCorrection("こうがく");
  ASSERT_TRUE(stem && stem->pending_confirmation_id);
  auto compound = history.LookupTypingCorrectionSpans("こうがくぶ");
  ASSERT_EQ(compound.size(), 1);
  ASSERT_TRUE(compound[0].match.pending_confirmation_id);
  const auto chosen =
      Contents(history).ConfirmTypingCorrection(compound[0].match.origin, 1);
  ASSERT_TRUE(chosen);
  Contents(history).RevertTypingCorrection(*chosen, 1);
  ASSERT_TRUE(Contents(history).ConfirmTypingCorrection(stem->origin, 2));
  compound = history.LookupTypingCorrectionSpans("こうがくぶ");
  ASSERT_EQ(compound.size(), 1);
  EXPECT_TRUE(compound[0].match.pending_confirmation_id);
  const auto both =
      Contents(history).ConfirmTypingCorrection(compound[0].match.origin, 3);
  ASSERT_TRUE(both);
  ASSERT_TRUE(history.Save());
  ASSERT_TRUE(UserHistoryStorageTestPeer(history).Load());
  const auto again = history.LookupTypingCorrection("こうがく");
  ASSERT_TRUE(again);
  EXPECT_FALSE(again->pending_confirmation_id);
  compound = history.LookupTypingCorrectionSpans("こうがくぶ");
  ASSERT_EQ(compound.size(), 1);
  EXPECT_FALSE(compound[0].match.pending_confirmation_id);
  ASSERT_TRUE(history.DeleteTypingCorrection(again->origin));
  Contents(history).RevertTypingCorrection(*both, 3);
  EXPECT_FALSE(history.LookupTypingCorrection("こうがく"));
  compound = history.LookupTypingCorrectionSpans("こうがくぶ");
  ASSERT_EQ(compound.size(), 1);
  EXPECT_EQ(compound[0].match.value, "法学部");
  EXPECT_FALSE(compound[0].match.pending_confirmation_id);
}

TEST_F(UserHistoryStorageTest, CompoundPrefixSurvivesReloadAndFollowsUndo) {
  UserHistoryStorage storage;
  storage.Wait();
  Entry entry;
  entry.set_key("にほんじん");
  entry.set_value("日本人");
  entry.set_suggestion_freq(1);
  UserHistoryStorageTestPeer(storage).Insert(entry);
  const size_t reading_suffix = std::string("じん").size();
  const size_t written_suffix = std::string("人").size();
  ASSERT_TRUE(Contents(storage).RecordTypingCorrection(
      "にほm", entry.key(), entry.value(), 1, reading_suffix, written_suffix));
  const auto confirmation =
      Contents(storage).ConfirmTypingCorrection("にほm", "日本", 1, 2);
  ASSERT_TRUE(confirmation);
  ASSERT_TRUE(storage.Save());
  ASSERT_TRUE(UserHistoryStorageTestPeer(storage).Load());
  const auto spans = storage.LookupTypingCorrectionSpans("にほmじん");
  ASSERT_EQ(spans.size(), 1);
  EXPECT_EQ(spans.front().match.value, "日本人");
  const auto prefix = storage.LookupTypingCorrection("にほm");
  ASSERT_TRUE(prefix);
  EXPECT_EQ(prefix->key, "にほん");
  EXPECT_EQ(prefix->value, "日本");
  Contents(storage).RevertTypingCorrection(*confirmation, 2);
  const auto reverted = storage.LookupTypingCorrectionSpans("にほmじん");
  ASSERT_EQ(reverted.size(), 1);
  EXPECT_TRUE(reverted.front().match.pending_confirmation_id.has_value());
  entry.set_removed(true);
  UserHistoryStorageTestPeer(storage).Insert(entry);
  EXPECT_FALSE(storage.LookupTypingCorrection("にほm"));
}

TEST_F(UserHistoryStorageTest, RemovedCompoundDoesNotBlockLaterManualEdits) {
  UserHistoryStorage history;
  history.Wait();
  Entry entry;
  entry.set_suggestion_freq(1);
  for (const auto& [suffix, word, id] :
       {std::tuple{"ご", "日本語", 1}, std::tuple{"じん", "日本人", 2}}) {
    entry.set_key(absl::StrCat("にほん", suffix));
    entry.set_value(word);
    UserHistoryStorageTestPeer(history).Insert(entry);
    ASSERT_TRUE(Contents(history).RecordTypingCorrection(
        "にほm", entry.key(), word, id, std::string(suffix).size(),
        std::string("人").size()));
  }
  const auto person = history.LookupTypingCorrectionSpans("にほmじん");
  ASSERT_EQ(person.size(), 1);
  ASSERT_TRUE(
      Contents(history).ConfirmTypingCorrection(person[0].match.origin, 3));
  entry.set_removed(true);
  UserHistoryStorageTestPeer(history).Insert(entry);
  entry.set_key("にほん");
  entry.set_value("二本");
  entry.set_removed(false);
  UserHistoryStorageTestPeer(history).Insert(entry);
  ASSERT_TRUE(
      Contents(history).RecordTypingCorrection("にほm", "にほん", "二本", 4));
  const auto next = history.LookupTypingCorrection("にほm");
  ASSERT_TRUE(next);
  EXPECT_EQ(next->value, "二本");
  EXPECT_TRUE(next->pending_confirmation_id);
}

TEST_F(UserHistoryStorageTest, CompoundDeletionAndUndoKeepOtherSpellings) {
  UserHistoryStorage history;
  history.Wait();
  const auto record = [&](absl::string_view suffix, absl::string_view kanji,
                          uint32_t id) {
    Entry entry;
    entry.set_key(absl::StrCat("にほん", suffix));
    entry.set_value(absl::StrCat("日本", kanji));
    entry.set_suggestion_freq(1);
    UserHistoryStorageTestPeer(history).Insert(entry);
    return Contents(history).RecordTypingCorrection(
        "にほm", entry.key(), entry.value(), id, suffix.size(), kanji.size());
  };
  ASSERT_TRUE(record("ご", "語", 1));
  ASSERT_TRUE(Contents(history).ConfirmTypingCorrection("にほm", "日本", 1, 2));
  const auto person = record("じん", "人", 3);
  ASSERT_TRUE(person);
  const auto stale = history.LookupTypingCorrectionSpans("にほmご");
  ASSERT_EQ(stale.size(), 1);
  Contents(history).RevertTypingCorrection(*person, 3);
  EXPECT_FALSE(history.DeleteTypingCorrection(stale.front().match.origin));
  auto previous = history.LookupTypingCorrectionSpans("にほmご");
  ASSERT_EQ(previous.size(), 1);
  EXPECT_EQ(previous.front().match.value, "日本語");
  ASSERT_TRUE(record("じん", "人", 4));
  const auto language = history.LookupTypingCorrectionSpans("にほmご");
  ASSERT_EQ(language.size(), 1);
  ASSERT_TRUE(history.DeleteTypingCorrection(language.front().match.origin));
  Contents(history).RevertTypingCorrection(*person, 3);
  ASSERT_TRUE(history.Save());
  ASSERT_TRUE(UserHistoryStorageTestPeer(history).Load());
  const auto remaining = history.LookupTypingCorrectionSpans("にほmじん");
  ASSERT_EQ(remaining.size(), 1);
  EXPECT_EQ(remaining.front().match.value, "日本人");
  const auto deleted = history.LookupTypingCorrectionSpans("にほmご");
  ASSERT_EQ(deleted.size(), 1);
  EXPECT_EQ(deleted.front().match.value, "日本");
  EXPECT_TRUE(history.Lookup("にほんご", "日本語"));
}

TEST_F(UserHistoryStorageTest, BasicTest) {
  UserHistoryStorage storage;
  storage.Wait();

  EXPECT_TRUE(storage.IsEmpty());
  EXPECT_FALSE(storage.Head());
  EXPECT_FALSE(storage.HeadNext());

  std::vector<Entry> entries;

  // Insert new entries.
  for (int i = 0; i < 100; ++i) {
    Entry entry = MakeEntry(i);
    entries.push_back(entry);
    UserHistoryStorageTestPeer(storage).Insert(std::move(entry));
  }

  EXPECT_FALSE(storage.IsEmpty());

  // Serialization.
  storage.AsyncSave();
  EXPECT_TRUE(storage.IsSyncerRunning());
  storage.Wait();
  EXPECT_FALSE(storage.IsSyncerRunning());

  UserHistoryStorageTestPeer(storage).AsyncLoad();
  EXPECT_TRUE(storage.IsSyncerRunning());
  storage.Wait();
  EXPECT_FALSE(storage.IsSyncerRunning());
  EXPECT_FALSE(storage.IsEmpty());

  // immutable lookup. LRU order is not updated.
  for (const Entry& entry : entries) {
    const uint64_t fp = UserHistoryStorage::Fingerprint(entry);
    EXPECT_TRUE(storage.Contains(fp));
    const auto snapshot = storage.Lookup(fp);
    EXPECT_TRUE(snapshot);
    EXPECT_EQ(snapshot->key(), entry.key());
    EXPECT_EQ(snapshot->value(), entry.value());
  }

  // mutable lookup. LRU order is not updated.
  for (const Entry& entry : entries) {
    const uint64_t fp = UserHistoryStorage::Fingerprint(entry);
    EXPECT_TRUE(storage.Contains(fp));
    auto snapshot = UserHistoryStorageTestPeer(storage).MutableLookup(fp);
    EXPECT_TRUE(snapshot);
    EXPECT_EQ(snapshot->key(), entry.key());
    EXPECT_EQ(snapshot->value(), entry.value());
    snapshot->set_removed(true);

    // const_snapshot refers to the same entry.
    const auto const_snapshot = storage.Lookup(fp);
    EXPECT_EQ(const_snapshot.get(), snapshot);
    EXPECT_TRUE(const_snapshot->removed());
    snapshot->set_removed(false);
    EXPECT_FALSE(const_snapshot->removed());
  }

  // Head
  {
    auto head = storage.Head();
    EXPECT_TRUE(head);
    EXPECT_EQ(head->key(), "key99");
    EXPECT_EQ(head->value(), "value99");

    auto head_next = storage.HeadNext();
    EXPECT_EQ(head_next->key(), "key98");
    EXPECT_EQ(head_next->value(), "value98");
  }

  // ForEach.
  {
    auto it = entries.rbegin();
    storage.ForEach([&](uint64_t fp, const Entry& entry) {
      EXPECT_TRUE(storage.Contains(fp));
      auto snapshot = UserHistoryStorageTestPeer(storage).MutableLookup(fp);
      EXPECT_EQ(snapshot->key(), it->key());
      EXPECT_EQ(snapshot->value(), it->value());
      ++it;
      return true;
    });

    int num_iterations = 0;
    storage.ForEach([&](uint64_t fp, const Entry& entry) {
      EXPECT_TRUE(storage.Contains(fp));
      return ++num_iterations < 10;
    });
    EXPECT_EQ(num_iterations, 10);
  }

  // FindIf
  {
    constexpr absl::string_view kValue = "value95";
    auto found_snapshot = storage.FindIf([&](uint64_t fp, const Entry& entry) {
      return entry.value() == kValue;
    });
    EXPECT_TRUE(found_snapshot);
    EXPECT_EQ(found_snapshot, storage.Lookup(*found_snapshot));
    EXPECT_EQ(found_snapshot->value(), kValue);

    auto not_found_snapshot =
        storage.FindIf([&](uint64_t fp, const Entry& entry) {
          return entry.value() == "NOT_FOUND";
        });
    EXPECT_FALSE(not_found_snapshot);

    for (int size = 0; size < 10; ++size) {
      auto snapshot = storage.FindIf(
          [&](uint64_t fp, const Entry& entry) {
            return entry.value() == kValue;
          },
          size);
      if (size >= 5) {
        EXPECT_TRUE(snapshot);
        EXPECT_EQ(snapshot, storage.Lookup(*snapshot));
        EXPECT_EQ(snapshot->value(), kValue);
      } else {
        EXPECT_FALSE(snapshot);
      }
    }
  }

  // Insert new entry.
  {
    const Entry entry = MakeEntry(10000);
    UserHistoryStorageTestPeer(storage).Insert(entry);
    auto head = storage.Head();
    EXPECT_EQ(entry.key(), head->key());
    EXPECT_EQ(entry.value(), head->value());
  }

  // Delete entries.
  {
    std::vector<uint64_t> fps;
    for (int i = 0; i < 50; ++i) {
      Entry entry = MakeEntry(i);
      fps.emplace_back(UserHistoryStorage::Fingerprint(entry));
    }

    UserHistoryStorageTestPeer(storage).Erase(fps);

    for (uint64_t fp : fps) {
      EXPECT_FALSE(storage.Contains(fp));
    }

    for (int i = 50; i < 100; ++i) {
      EXPECT_TRUE(storage.Contains(MakeEntry(i)));
    }
  }

  // Clears. empty data must be serialized.
  storage.Clear();
  EXPECT_TRUE(storage.IsEmpty());

  UserHistoryStorageTestPeer(storage).AsyncLoad();
  storage.Wait();
  EXPECT_TRUE(storage.IsEmpty());
}

TEST_F(UserHistoryStorageTest, MultiThreadsTest) {
  TempFile file(testing::MakeTempFileOrDie());
  UserHistoryStorage storage(file.path());

  std::vector<Thread> threads;

  constexpr int kNumThreads = 32;

  // Access the storage from multiple threads.
  for (int i = 0; i < kNumThreads; ++i) {
    threads.emplace_back(Thread([&, i] {
      for (int repeat = 0; repeat < 10; ++repeat) {
        storage.AsyncSave();

        for (int n = 0; n < 100; ++n) {
          Entry entry = MakeEntry(i * n);
          UserHistoryStorageTestPeer(storage).Insert(std::move(entry));
        }

        for (int n = 0; n < 100; ++n) {
          Entry entry = MakeEntry(i * n);
          const uint64_t fp = UserHistoryStorage::Fingerprint(entry);
          if (storage.Contains(fp)) {
            const auto snapshot = storage.Lookup(fp);
            if (snapshot) {
              EXPECT_EQ(entry.key(), snapshot->key());
              EXPECT_EQ(entry.value(), snapshot->value());
            }
          }
        }
      }

      storage.ForEach([&](uint64_t fp, const Entry& entry) {
        EXPECT_TRUE(storage.Contains(fp));
        return true;
      });
    }));
  }

  for (Thread& thread : threads) {
    thread.Join();
  }
}

TEST_F(UserHistoryStorageTest, UniqueLockTest) {
  UserHistoryStorage storage;

  std::vector<Thread> threads;

  constexpr int kNumThreads = 32;

  // Access the storage from multiple threads.
  std::string buffer;  // std::string is not thread-safe
  for (int i = 0; i < kNumThreads; ++i) {
    threads.emplace_back(Thread([&] {
      for (int n = 0; n < 1000; ++n) {
        auto lock = storage.AcquireUniqueLock();
        buffer += ' ';
      }
    }));
  }

  for (Thread& thread : threads) {
    thread.Join();
  }
}

TEST_F(UserHistoryStorageTest, SyncTest) {
  const TempFile file = testing::MakeTempFileOrDie();

  UserHistoryStorage storage(file.path());

  storage.Wait();
  UserHistoryStorageTestPeer(storage).Insert(MakeEntry(0));
  storage.Save();

  // Removes the file
  FileUtil::UnlinkIfExists(file.path()).IgnoreError();

  storage.Save();

  // File doesn't exist as no mutable operation is executed.
  EXPECT_FALSE(FileUtil::FileExists(file.path()).ok());

  // File is created.
  UserHistoryStorageTestPeer(storage).Insert(MakeEntry(1000));
  storage.Save();
  EXPECT_OK(FileUtil::FileExists(file.path()));

  // When cleared, file is removed.
  storage.Clear();
  EXPECT_FALSE(FileUtil::FileExists(file.path()).ok());
}

TEST_F(UserHistoryStorageTest, CancelTest) {
  const TempFile file = testing::MakeTempFileOrDie();

  {
    UserHistoryStorage storage(file.path());
    storage.Wait();
    for (int i = 0; i < 100; ++i) {
      Entry entry = MakeEntry(i);
      UserHistoryStorageTestPeer(storage).Insert(std::move(entry));
    }
  }

  EXPECT_OK(FileUtil::FileExists(file.path()));

  auto check_serialized_data = [&]() {
    UserHistoryStorage storage(file.path());
    storage.Wait();
    for (int i = 0; i < 100; ++i) {
      const Entry entry = MakeEntry(i);
      EXPECT_TRUE(storage.Contains(UserHistoryStorage::Fingerprint(entry)));
    }
  };

  check_serialized_data();

  {
    // destructor is called immediately via cancel operation.
    // The file must be kept.
    UserHistoryStorage storage(file.path());
  }

  EXPECT_OK(FileUtil::FileExists(file.path()));

  check_serialized_data();
}

TEST_F(UserHistoryStorageTest, MigrateNextEntriesTest) {
  mozc::user_history_predictor::UserHistory proto;

  for (int i = 0; i < 100; ++i) {
    Entry* entry = proto.add_entries();
    *entry = MakeEntry(i);
    for (int k = i + 1; k < i + 5 && k < 100; ++k) {
      const uint32_t fp = UserHistoryContents::FingerprintDepereated(
          absl::StrCat("key", k), absl::StrCat("value", k));
      entry->add_next_entries_deprecated()->set_entry_fp(fp);
    }
  }

  UserHistoryContents::MigrateNextEntries(&proto);

  for (int i = 0; i < 100; ++i) {
    const auto& entry = proto.entries(i);
    EXPECT_EQ(entry.next_entries_deprecated_size(), 0);
    int s = 0;
    for (int k = i + 1; k < i + 5 && k < 100; ++k) {
      const uint64_t fp = UserHistoryStorage::Fingerprint(
          absl::StrCat("key", k), absl::StrCat("value", k));
      EXPECT_EQ(entry.next_entry_fps(s++), fp);
    }
    EXPECT_EQ(entry.next_entry_fps_size(), s);
  }
}

TEST_F(UserHistoryStorageTest, UserHistoryStorageContainingInvalidEntries) {
  user_history_predictor::UserHistory history;

  // Invalid UTF8.
  for (const absl::string_view value : {
           "abc",  // valid
           "\xC2\xC2 ",
           "\xE0\xE0\xE0 ",
           "\xF0\xF0\xF0\xF0 ",
           "\xFF ",
           "\xFE ",
           "\xC0\xAF",
           "\xE0\x80\xAF",
           // Real-world examples from b/116826494.
           "\xEF",
           "\xBC\x91\xE5",
       }) {
    auto* entry = history.add_entries();
    entry->set_key("key");
    entry->set_value(value);
  }

  TempFile file(testing::MakeTempFileOrDie());
  // Write directly to the file to keep invalid entries for testing.
  ASSERT_OK(FileUtil::Unlink(file.path()));
  storage::EncryptedStringStorage file_storage(file.path());
  ASSERT_TRUE(file_storage.Save(history.SerializeAsString()));

  UserHistoryStorage storage(file.path());
  storage.Wait();

  int valid_num = 0;
  storage.ForEach(
      [&valid_num](uint64_t fp, const UserHistoryStorage::Entry& entry) {
        ++valid_num;
        return true;
      });

  EXPECT_EQ(valid_num, 1);
}

TEST_F(UserHistoryStorageTest, ClearWhileAsyncLoadAndSaveTest) {
  const TempFile file = testing::MakeTempFileOrDie();
  UserHistoryStorage storage(file.path());
  storage.Wait();

  for (int i = 0; i < 1000; ++i) {
    UserHistoryStorageTestPeer(storage).Insert(MakeEntry(i));
  }
  EXPECT_TRUE(storage.Save());
  EXPECT_OK(FileUtil::FileExists(file.path()));

  // Clear() while AsyncLoad() is in flight must wait for the background task
  // and leave both memory and disk cleared.
  UserHistoryStorageTestPeer(storage).AsyncLoad();
  storage.Clear();
  storage.Wait();
  EXPECT_TRUE(storage.IsEmpty());
  EXPECT_FALSE(FileUtil::FileExists(file.path()).ok());

  // Clear() while AsyncSave() is in flight must wait for the background task
  // and not allow the old snapshot to be written back to disk.
  for (int i = 0; i < 1000; ++i) {
    UserHistoryStorageTestPeer(storage).Insert(MakeEntry(i));
  }
  storage.AsyncSave();
  storage.Clear();
  storage.Wait();
  EXPECT_TRUE(storage.IsEmpty());
  EXPECT_FALSE(FileUtil::FileExists(file.path()).ok());
}

TEST_F(UserHistoryStorageTest, WaitDoesNotOverwriteExternalChangesWithoutAnotherSaveRequest) {
  const TempFile file = testing::MakeTempFileOrDie();
  UserHistoryStorage local(file.path());
  ASSERT_TRUE(local.Wait());
  UserHistoryStorageTestPeer(local).Insert(MakeEntry(1));
  local.AsyncSave();
  ASSERT_TRUE(local.Wait());

  UserHistoryStorageTestPeer(local).Insert(
      MakeEntry(2));  // No save requested for this edit.
  UserHistoryStorage external(file.path());
  ASSERT_TRUE(external.Wait());
  ASSERT_TRUE(external.Contains(MakeEntry(1)));
  UserHistoryStorageTestPeer(external).Insert(MakeEntry(3));
  ASSERT_TRUE(external.Save());

  ASSERT_TRUE(local.Wait());
  UserHistoryStorageTestPeer(local).AsyncLoad();
  ASSERT_TRUE(local.Wait());
  EXPECT_TRUE(local.Contains(MakeEntry(1)));
  EXPECT_FALSE(local.Contains(MakeEntry(2)));
  EXPECT_TRUE(local.Contains(MakeEntry(3)));
}

TEST_F(UserHistoryStorageTest, LoadClearsMemoryWhenFileRemovedTest) {
  const TempFile file = testing::MakeTempFileOrDie();
  UserHistoryStorage storage1(file.path());
  storage1.Wait();
  UserHistoryStorageTestPeer(storage1).Insert(MakeEntry(1));
  EXPECT_TRUE(storage1.Save());
  EXPECT_OK(FileUtil::FileExists(file.path()));

  // A second instance loads the saved history from disk.
  UserHistoryStorage storage2(file.path());
  storage2.Wait();
  EXPECT_FALSE(storage2.IsEmpty());

  // Clearing storage1 removes the file on disk.
  storage1.Clear();
  EXPECT_FALSE(FileUtil::FileExists(file.path()).ok());

  // Reloading storage2 when the backing file no longer exists must clear its
  // in-memory cache rather than retaining stale entries.
  UserHistoryStorageTestPeer(storage2).AsyncLoad();
  storage2.Wait();
  EXPECT_TRUE(storage2.IsEmpty());

  // If storage2 has unsaved in-memory entries and Load() fails due to a
  // corrupted storage file, both the in-memory cache and needs_sync_ must be
  // reset so a subsequent Save() does not unlink the backing file.
  UserHistoryStorageTestPeer(storage2).Insert(MakeEntry(2));
  EXPECT_FALSE(storage2.IsEmpty());
  ASSERT_OK(FileUtil::SetContents(file.path(), "corrupted_storage"));
  UserHistoryStorageTestPeer(storage2).AsyncLoad();
  storage2.Wait();
  EXPECT_TRUE(storage2.IsEmpty());
  EXPECT_TRUE(storage2.Save());
  EXPECT_OK(FileUtil::FileExists(file.path()));

  // Likewise, if EncryptedStringStorage succeeds but the decrypted payload is
  // not a valid UserHistory protobuf, Load() must clear the in-memory cache and
  // reset needs_sync_.
  UserHistoryStorageTestPeer(storage2).Insert(MakeEntry(3));
  EXPECT_FALSE(storage2.IsEmpty());
  // A broken file is not saved over.
  ASSERT_OK(FileUtil::Unlink(file.path()));
  storage::EncryptedStringStorage encrypted_storage(file.path());
  ASSERT_TRUE(encrypted_storage.Save("invalid_protobuf_payload"));
  UserHistoryStorageTestPeer(storage2).AsyncLoad();
  storage2.Wait();
  EXPECT_TRUE(storage2.IsEmpty());
  EXPECT_TRUE(storage2.Save());
  EXPECT_OK(FileUtil::FileExists(file.path()));
}

// The states of the file (#492).
class UserHistoryFileTest : public UserHistoryStorageTest {
 protected:
  static std::string Contents(const std::string& path) {
    return FileUtil::GetContents(path).value_or("(none)");
  }
  static void Write(const std::string& path, absl::string_view contents) {
    ASSERT_OK(FileUtil::UnlinkIfExists(path));
    ASSERT_OK(FileUtil::SetContents(path, contents));
  }
  static std::unique_ptr<UserHistoryStorage> Start() {
    auto storage = std::make_unique<UserHistoryStorage>();
    storage->Wait();
    return storage;
  }
  // As on a commit and SYNC_DATA after it.
  static bool LearnAndSync(UserHistoryStorage& storage, absl::string_view key,
                           absl::string_view value) {
    storage.Apply(history_operation::AddWord{
        .key = std::string(key), .value = std::string(value), .time = 100});
    storage.AsyncSave();
    return storage.Wait();
  }

  const std::string file_ = ConfigFileStream::GetFileName("user://.history.db");
  const std::string key_ =
      ConfigFileStream::GetFileName("user://.encrypt_key.db");
};

TEST_F(UserHistoryFileTest, FirstWordIsSaved) {
  EXPECT_TRUE(LearnAndSync(*Start(), "きょう", "今日"));
  EXPECT_TRUE(Start()->Contains("きょう", "今日"));
  EXPECT_EQ(Contents(BrokenFilePath(file_)), "(none)");
}

TEST_F(UserHistoryFileTest, UnreadableFileIsNotReplaced) {
  ASSERT_TRUE(LearnAndSync(*Start(), "きょう", "今日"));
  const std::string original = Contents(file_);
  ASSERT_EQ(::chmod(file_.c_str(), 0), 0);
  EXPECT_FALSE(LearnAndSync(*Start(), "あした", "明日"));
  ASSERT_EQ(::chmod(file_.c_str(), 0600), 0);
  EXPECT_EQ(Contents(file_), original);
  EXPECT_TRUE(Start()->Contains("きょう", "今日"));
}

TEST_F(UserHistoryFileTest, BrokenFileIsKeptByTheFirstSave) {
  ASSERT_TRUE(LearnAndSync(*Start(), "きょう", "今日"));
  Write(file_, "broken");
  {
    auto storage = Start();
    EXPECT_EQ(Contents(file_), "broken");
    EXPECT_TRUE(LearnAndSync(*storage, "あした", "明日"));
  }
  EXPECT_EQ(Contents(BrokenFilePath(file_)), "broken");
  EXPECT_TRUE(Start()->Contains("あした", "明日"));

  // Only the latest broken file is kept. An empty one has nothing to keep.
  Write(file_, "broken again");
  EXPECT_TRUE(LearnAndSync(*Start(), "あした", "明日"));
  EXPECT_EQ(Contents(BrokenFilePath(file_)), "broken again");
  Write(file_, "");
  EXPECT_TRUE(LearnAndSync(*Start(), "あした", "明日"));
  EXPECT_EQ(Contents(BrokenFilePath(file_)), "broken again");
}

TEST_F(UserHistoryFileTest, BrokenKeyIsKeptByTheFirstSave) {
  Write(key_, "broken");
  EXPECT_TRUE(LearnAndSync(*Start(), "きょう", "今日"));
  EXPECT_EQ(Contents(BrokenFilePath(key_)), "broken");
  EXPECT_TRUE(Start()->Contains("きょう", "今日"));
}

// Another storage is made and dropped when the dictionary data is replaced.
TEST_F(UserHistoryFileTest, UnusedStorageDoesNotTouchABrokenFile) {
  Write(file_, "broken");
  Start().reset();
  Start().reset();
  EXPECT_EQ(Contents(file_), "broken");
  EXPECT_EQ(Contents(BrokenFilePath(file_)), "(none)");
}

TEST_F(UserHistoryFileTest, ClearRemovesABrokenFile) {
  ASSERT_TRUE(LearnAndSync(*Start(), "きょう", "今日"));
  Write(BrokenFilePath(file_), "earlier");
  Write(BrokenFilePath(key_), "earlier key");
  Write(file_, "broken");
  auto storage = Start();
  EXPECT_TRUE(storage->Clear());
  for (const std::string& path :
       {file_, BrokenFilePath(file_), BrokenFilePath(key_)}) {
    EXPECT_EQ(Contents(path), "(none)");
  }
  EXPECT_TRUE(LearnAndSync(*storage, "あした", "明日"));
  EXPECT_EQ(Contents(BrokenFilePath(file_)), "(none)");
  EXPECT_TRUE(Start()->Contains("あした", "明日"));
}

// Operations. The parts of a commit are applied as Finish makes them.

history_operation::LearnedEntry Learned(absl::string_view key,
                                        absl::string_view value,
                                        uint64_t time = 100) {
  return {.key = std::string(key),
          .value = std::string(value),
          .last_access_time = time};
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

// The same commit records a correction to a word and removes that word for
// being shown too often. Counting first would leave the correction out.
TEST_F(UserHistoryStorageTest, CorrectionIsRecordedBeforeShownRemovesItsWord) {
  UserHistoryStorage storage;
  storage.Wait();
  Entry often_shown = Stored("かいぎ", "会議", 1);
  often_shown.set_shown_freq(100);
  UserHistoryStorageTestPeer(storage).Insert(often_shown);

  UserHistoryStorage::CommitReceipt receipt;
  storage.Apply(history_operation::LearnEntries{{Learned("かいぎ", "会議")}}, 7,
                receipt);
  storage.Apply(
      history_operation::RecordManualCorrection{
          .source = "かいき", .key = "かいぎ", .value = "会議"},
      7, receipt);
  EXPECT_TRUE(receipt.typing_correction);
  storage.Apply(history_operation::CountShown{{{"かいぎ", "会議"}}}, 7,
                receipt);
  EXPECT_TRUE(storage.Lookup("かいぎ", "会議")->removed());
}

TEST_F(UserHistoryStorageTest, ManualCorrectionNeedsALearnedWord) {
  UserHistoryStorage storage;
  storage.Wait();
  UserHistoryStorageTestPeer(storage).Insert(Stored("かいぎ", "会議", 1));

  const history_operation::RecordManualCorrection correction = {
      .source = "かいき", .key = "かいぎ", .value = "会議"};
  UserHistoryStorage::CommitReceipt receipt;
  storage.Apply(correction, 7, receipt);
  EXPECT_FALSE(receipt.typing_correction);
  EXPECT_FALSE(storage.LookupTypingCorrection("かいき"));

  storage.Apply(history_operation::LearnEntries{{Learned("かいぎ", "会議")}}, 7,
                receipt);
  storage.Apply(correction, 7, receipt);
  EXPECT_TRUE(receipt.typing_correction);
  EXPECT_TRUE(storage.LookupTypingCorrection("かいき"));
}

TEST_F(UserHistoryStorageTest, ConfirmationWithAnOldRevisionIsRefused) {
  UserHistoryStorage storage;
  storage.Wait();
  UserHistoryStorageTestPeer(storage).Insert(Stored("かいぎ", "会議", 1));
  ASSERT_TRUE(
      Contents(storage).RecordTypingCorrection("かいき", "かいぎ", "会議", 1));
  auto origin = storage.LookupTypingCorrection("かいき")->origin;

  UserHistoryStorage::CommitReceipt receipt;
  origin.revision = 2;
  storage.Apply(history_operation::ConfirmStoredCorrection{origin}, 3, receipt);
  EXPECT_FALSE(receipt.typing_correction);

  origin.revision = 1;
  storage.Apply(history_operation::ConfirmStoredCorrection{origin}, 3, receipt);
  EXPECT_TRUE(receipt.typing_correction);
}

TEST_F(UserHistoryStorageTest, InferredCorrectionLearnsOnlyWithoutARecord) {
  UserHistoryStorage storage;
  storage.Wait();
  const history_operation::LearnInferredCorrection choice = {
      .source = "かいき",
      .key = "かいぎ",
      .value = "会議",
      .entries = {Learned("かいぎ", "会議")}};

  UserHistoryStorage::CommitReceipt first;
  EXPECT_TRUE(storage.Apply(choice, 1, first));
  EXPECT_TRUE(first.typing_correction);
  EXPECT_TRUE(
      storage.LookupTypingCorrection("かいき")->pending_confirmation_id);

  // The second choice confirms. It does not count the word again.
  UserHistoryStorage::CommitReceipt second;
  EXPECT_FALSE(storage.Apply(choice, 2, second));
  EXPECT_TRUE(second.typing_correction);
  EXPECT_TRUE(second.entries.empty());
  EXPECT_FALSE(
      storage.LookupTypingCorrection("かいき")->pending_confirmation_id);
  EXPECT_EQ(storage.Lookup("かいぎ", "会議")->suggestion_freq(), 1);
}

TEST_F(UserHistoryStorageTest, LinkIsLearnedOnlyAfterAKnownWord) {
  UserHistoryStorage storage;
  storage.Wait();
  const uint64_t previous = UserHistoryStorage::Fingerprint("らーめん", "麺");
  history_operation::LearnEntries learned;
  learned.link = history_operation::PrecedingLink{
      .previous_fp = previous,
      .next_fps = {UserHistoryStorage::Fingerprint("_しぶや", "_渋谷")},
      .spaced = Learned("_しぶや", "_渋谷")};

  UserHistoryStorage::CommitReceipt receipt;
  storage.Apply(learned, 1, receipt);
  EXPECT_FALSE(storage.Contains("_しぶや", "_渋谷"));

  UserHistoryStorageTestPeer(storage).Insert(Stored("らーめん", "麺", 1));
  storage.Apply(learned, 1, receipt);
  EXPECT_TRUE(storage.Contains("_しぶや", "_渋谷"));
  EXPECT_EQ(storage.Lookup(previous)->next_entry_fps_size(), 1);
  ASSERT_TRUE(receipt.history_entry);
  EXPECT_EQ(receipt.history_entry->next_entry_fps_size(), 0);
}

// 京都 remains after a part of 京都大学 was undone.
TEST_F(UserHistoryStorageTest, CutWordDoesNotBringBackADeletedWord) {
  UserHistoryStorage storage;
  storage.Wait();
  const history_operation::AddCutWord cut = {.word =
                                                 Stored("きょうと", "京都", 5)};
  UserHistoryStorage::EntryImages unused;
  const auto undone = storage.RevertCommit({}, {}, 1, unused);
  const auto relearn = [&](uint64_t generation) {
    storage.RelearnRemaining(undone, {cut}, {}, generation);
    return storage.Lookup("きょうと", "京都");
  };

  // Unknown: learned once, whatever the count of the word it was cut from.
  EXPECT_EQ(relearn(storage.registration_generation())->suggestion_freq(), 1);
  // Known: counted, unless something was registered since the commit.
  EXPECT_EQ(relearn(storage.registration_generation())->suggestion_freq(), 2);
  EXPECT_EQ(relearn(storage.registration_generation() - 1)->suggestion_freq(),
            2);
  // Deleted: stays deleted.
  EXPECT_TRUE(storage.Apply(
      history_operation::DeleteWord{.key = "きょうと", .value = "京都"}));
  EXPECT_TRUE(relearn(storage.registration_generation())->removed());
  EXPECT_EQ(relearn(storage.registration_generation())->suggestion_freq(), 0);
}

// Undo leaves the word that another field changed, and only that word.
TEST_F(UserHistoryStorageTest, RevertCommitKeepsWhatAnotherFieldChanged) {
  UserHistoryStorage storage;
  storage.Wait();
  UserHistoryStorage::CommitReceipt receipt;
  storage.Apply(history_operation::LearnEntries{{Learned("あ", "亜"),
                                                 Learned("い", "井")}},
                1, receipt);
  UserHistoryStorage::EntryImages committed;
  for (const auto& [key, value] :
       {std::pair("あ", "亜"), std::pair("い", "井")}) {
    committed[UserHistoryStorage::Fingerprint(key, value)] =
        storage.Lookup(key, value)->SerializeAsString();
  }
  storage.Apply(history_operation::AddWord{.key = "い", .value = "井"});

  UserHistoryStorage::EntryImages reverted;
  const auto undone = storage.RevertCommit(receipt, committed, 1, reverted);
  EXPECT_EQ(undone.entries.size(), 1);
  EXPECT_EQ(reverted.size(), 1);
  EXPECT_TRUE(storage.Lookup("あ", "亜")->removed());
  EXPECT_EQ(storage.Lookup("い", "井")->suggestion_freq(), 2);
}

}  // namespace mozc::prediction
