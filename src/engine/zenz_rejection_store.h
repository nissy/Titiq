// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_ENGINE_ZENZ_REJECTION_STORE_H_
#define MOZC_ENGINE_ZENZ_REJECTION_STORE_H_

#include <cstddef>
#include <cstdint>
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

  bool operator==(const ZenzChange& other) const {
    return reading == other.reading && mozc == other.mozc &&
           zenz == other.zenz;
  }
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
class ZenzRejectionStore final {
 public:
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
  // Adds or refreshes; returns the changes that were not there before. The
  // file is written only when this changes it.
  std::vector<ZenzChange> Add(const std::vector<ZenzChange>& changes);
  // Removes; returns the changes that were there.
  std::vector<ZenzChange> Remove(const std::vector<ZenzChange>& changes);
  void Clear();
  // Changes with each Clear(): what was taken out or added before it is not
  // written back or taken out by an Undo after it.
  uint64_t Generation();

 private:
  void LoadLocked();
  void SaveLocked();

  std::string path_;
  std::mutex mu_;
  bool loaded_ = false;
  uint64_t generation_ = 0;
  // Least recently turned down first.
  std::vector<ZenzChange> entries_;
};

}  // namespace mozc::engine

#endif  // MOZC_ENGINE_ZENZ_REJECTION_STORE_H_
