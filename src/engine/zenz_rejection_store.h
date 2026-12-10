// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_ENGINE_ZENZ_REJECTION_STORE_H_
#define MOZC_ENGINE_ZENZ_REJECTION_STORE_H_

#include <cstddef>
#include <mutex>
#include <string>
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

 private:
  void LoadLocked();
  void SaveLocked();

  std::string path_;
  std::mutex mu_;
  bool loaded_ = false;
  // Least recently turned down first.
  std::vector<ZenzChange> entries_;
};

}  // namespace mozc::engine

#endif  // MOZC_ENGINE_ZENZ_REJECTION_STORE_H_
