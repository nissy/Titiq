// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_ENGINE_ZENZ_REJECTION_STORE_H_
#define MOZC_ENGINE_ZENZ_REJECTION_STORE_H_

#include <cstddef>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "absl/strings/string_view.h"

namespace mozc::engine {

// One change Zenz made to Mozc's text: Mozc's words and Zenz's words in their
// place (方 → 肩 in 方がこる → 肩がこる).
struct ZenzChange {
  std::string mozc;
  std::string zenz;

  bool operator==(const ZenzChange& other) const {
    return mozc == other.mozc && zenz == other.zenz;
  }
};

// The changes between Mozc's text and Zenz's fix of it, in order. Each runs
// from one difference to the next unchanged character; a kanji or katakana
// word cut by a difference is taken whole on both sides (追究 → 追求, not
// 究 → 求), so that a change stands for words, not for single characters.
std::vector<ZenzChange> DiffZenzFix(absl::string_view mozc_value,
                                    absl::string_view zenz_value);

// The changes of Zenz's that the user turned down: Space brought back Mozc's
// text and the user committed it as it was. Zenz does not make them again.
// At most kMaxEntries, the least recently turned down dropped first; kept in
// zenz_rejections.tsv in the user profile, cleared with the learning. The
// caller keeps it out of incognito and password input.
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
  // Adds or refreshes; returns the changes that were not there before.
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
