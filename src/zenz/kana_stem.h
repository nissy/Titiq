// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_ZENZ_KANA_STEM_H_
#define MOZC_ZENZ_KANA_STEM_H_

#include <cstddef>
#include <optional>

#include "absl/strings/string_view.h"
#include "base/util.h"
#include "zenz/zenz_wire_protocol.h"

namespace mozc::zenz {

// The ending borrows the dictionary spelling. A matching form preserves
// the entire kana ending, not just its length or the last character.
struct HomophoneForm {
  size_t kanji;
  absl::string_view ending;

  bool IsKanjiPair() const { return kanji == 2 && ending.empty(); }
  bool MatchesReading(absl::string_view key) const {
    return ending.size() < key.size() && key.ends_with(ending);
  }
  bool operator==(const HomophoneForm&) const = default;

  static std::optional<HomophoneForm> Parse(absl::string_view word) {
    HomophoneForm form{};
    size_t length = 0;
    bool numeric = false;
    while (!word.empty()) {
      char32_t c;
      absl::string_view rest;
      if (++length > 6 || !Util::SplitFirstChar32(word, &c, &rest))
        return std::nullopt;
      if (form.ending.empty() && Util::GetScriptType(c) == Util::KANJI) {
        if (++form.kanji > 4) return std::nullopt;
        numeric |= kReviewNumberChars.find(c) != kReviewNumberChars.npos;
      } else {
        if (c < U'ぁ' || c > U'ゖ') return std::nullopt;
        if (form.ending.empty()) form.ending = word;
      }
      word = rest;
    }
    // Preserve the original two-kanji pool, including numeric spellings.
    if (!form.kanji || length < 2 || (numeric && !form.IsKanjiPair()))
      return std::nullopt;
    return form;
  }
};

inline bool NonNumericKanji(char32_t c) {
  return Util::GetScriptType(c) == Util::KANJI &&
         kReviewNumberChars.find(c) == kReviewNumberChars.npos;
}

// Check the stem at dictionary lookup and replay, and the whole spelling
// before scoring. At most one unchanged kana may precede the kanji. At
// least one unchanged kana must follow it within the checked span.
inline bool ChangesKanaStem(absl::string_view reading, absl::string_view word) {
  if (!Util::IsScriptType(reading, Util::HIRAGANA)) return false;
  for (int i = 0; i < 2; ++i) {
    char32_t before, after;
    if (!Util::SplitFirstChar32(reading, &before, &reading) ||
        !Util::SplitFirstChar32(word, &after, &word))
      return false;
    if (before != after)
      return NonNumericKanji(after) && !reading.empty() && reading == word;
  }
  return false;
}

}  // namespace mozc::zenz

#endif  // MOZC_ZENZ_KANA_STEM_H_
