// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_ENGINE_ZENZ_REJECTION_STORE_H_
#define MOZC_ENGINE_ZENZ_REJECTION_STORE_H_

#include <compare>
#include <cstddef>
#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

namespace mozc::engine {

// A segment of a conversion, as its first candidate has it: the reading and
// the text, and of them the content word's (方 of 方が, read かた).
struct ZenzSegment {
  std::string key;
  std::string value;
  std::string content_key;
  std::string content_value;
};

// One change Zenz made to Mozc's text: the reading, Mozc's words and Zenz's
// words for it (かた: 方 → 肩 in 方がこる → 肩がこる).
struct ZenzChange {
  std::string reading;
  std::string mozc;
  std::string zenz;

  auto operator<=>(const ZenzChange& other) const = default;
};

// The changes between Mozc's conversion and Zenz's fix of it, in order. The
// two are matched where their readings split alike. A segment changed in its
// content word is the content word's change, whatever follows it (方が → 肩が
// and 方は → 肩は are both かた: 方 → 肩); a segment changed only in what
// follows the content word is the whole segment's (今日は → 今日が). Where
// the two split the same reading differently, the change covers that reading
// with all its segments on both sides.
std::vector<ZenzChange> ZenzChangesBetween(
    const std::vector<ZenzSegment>& mozc,
    const std::vector<ZenzSegment>& zenz);

// A change with where it is: the reading [begin, end) (bytes) of the segments
// it was found in. A content word's change has a shorter reading, at `begin`.
struct ZenzPlacedChange {
  ZenzChange change;
  size_t begin = 0;
  size_t end = 0;
};

// ZenzChangesBetween(), with where each change is.
std::vector<ZenzPlacedChange> ZenzPlacedChangesBetween(
    const std::vector<ZenzSegment>& mozc,
    const std::vector<ZenzSegment>& zenz);

// The changes of `placed`, without where they are.
std::vector<ZenzChange> ZenzChangesOf(
    const std::vector<ZenzPlacedChange>& placed);

// Whether `segments`, from the start of the reading, show `surface` (one
// side's text of `placed`) where `placed` is: the segments there cover its
// reading exactly and read `surface`, or for a content word's change begin
// with it. `other` is the other side's text. False where the segments end
// before it or split its reading differently.
bool ZenzSegmentsShow(const std::vector<ZenzSegment>& segments,
                      const ZenzPlacedChange& placed,
                      std::string_view surface, std::string_view other);

// The changes of Zenz's that the user turned down: the user brought back
// Mozc's text (Space with live conversion, the candidates without) and
// committed it as it was. Zenz does not make them again. At most kMaxEntries,
// the least recently turned down dropped first; kept in zenz_rejections.tsv in
// the user profile, cleared with the learning. The caller neither reads nor
// writes it in secret mode, and in input that is not recorded (private input)
// only reads it; password fields are not checked at all.
// A file that is there but cannot be read is never written over: the decisions
// made meanwhile are kept in memory, and join the file's once it can be read.
class ZenzRejectionStore final {
  struct UndoToken {};

 public:
  // Owned by the corresponding body Undo entry. Dropping it without Undo
  // leaves the decision in force; it cannot be taken back by an older receipt.
  using UndoReceipt = std::shared_ptr<const UndoToken>;

  static constexpr size_t kMaxEntries = 1000;

  // An empty path keeps nothing on disk.
  explicit ZenzRejectionStore(std::string path);
  ZenzRejectionStore(const ZenzRejectionStore&) = delete;
  ZenzRejectionStore& operator=(const ZenzRejectionStore&) = delete;

  // The store in the user profile.
  static ZenzRejectionStore& Instance();

  bool Contains(const ZenzChange& change);
  // Whether any of `changes` was turned down.
  bool ContainsAny(const std::vector<ZenzChange>& changes);
  // Records one commit's decisions, including reaffirmation of an unchanged
  // value. Lifting wins if different spans of this commit decide both ways.
  UndoReceipt Record(const std::vector<ZenzChange>& rejected,
                     const std::vector<ZenzChange>& lifted = {},
                     bool undoable = false);
  // Takes back only this commit's still-reversible decisions.
  void Undo(const UndoReceipt& receipt);
  // Drops all rejection records and invalidates all outstanding receipts.
  // Returns false if some may be left in the file, to be read again at the next
  // start.
  bool Clear();

 private:
  struct Entry {
    ZenzChange change;
    uint64_t revision;
  };

  struct Decision {
    // Zero means a lift; otherwise this is the ordering of the rejection.
    uint64_t rejection;
    std::weak_ptr<const UndoToken> owner;
  };

  struct ActiveDecisions {
    uint64_t baseline = 0;
    std::vector<Decision> decisions;
  };

  // A decision made while the file cannot be read.
  struct Pending {
    ZenzChange change;
    bool reject;
    // Empty or expired: it cannot be undone.
    std::weak_ptr<const UndoToken> owner;
  };

  enum class File { kUnread, kRead, kUnreadable };

  // Reads the file into entries_. False if it is there, or may be, but cannot
  // be read. Only a file known to be absent is an empty one.
  bool ReadLocked();
  // Reads the file unless it was read; one that could not be read only with
  // `retry`, so that looking a change up does not read the disk each time.
  // Returns whether decisions made meanwhile have joined it, to be saved.
  bool LoadLocked(bool retry);
  bool SaveLocked();
  // Makes one decision. Returns whether what is saved changes.
  bool DecideLocked(const ZenzChange& change, bool reject,
                    const UndoReceipt& owner);
  // Keeps one decision until the file can be read.
  void HoldLocked(const ZenzChange& change, bool reject,
                  const UndoReceipt& owner);
  // Drops the least recently turned down past kMaxEntries.
  void TrimLocked();
  // Only the reversible suffix needs individual owners. Its baseline is
  // the most recent decision which can no longer be undone.
  void SealExpiredLocked();
  uint64_t EffectiveLocked(const ZenzChange& change) const;
  bool SetEffectiveLocked(const ZenzChange& change, uint64_t rejection);

  std::string path_;
  std::mutex mu_;
  File file_ = File::kUnread;
  uint64_t revision_ = 0;
  // Least recently turned down first.
  std::vector<Entry> entries_;
  // In-memory only, with at most the decisions of live Undo entries.
  std::map<ZenzChange, ActiveDecisions> active_;
  // In the order they were made. Empty unless the file cannot be read, when
  // entries_ and active_ are.
  std::vector<Pending> pending_;
};

}  // namespace mozc::engine

#endif  // MOZC_ENGINE_ZENZ_REJECTION_STORE_H_
