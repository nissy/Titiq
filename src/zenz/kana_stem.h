// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_ZENZ_KANA_STEM_H_
#define MOZC_ZENZ_KANA_STEM_H_

#include "absl/strings/string_view.h"
#include "base/util.h"
#include "zenz/zenz_wire_protocol.h"

namespace mozc::zenz {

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
