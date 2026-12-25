// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_CONVERTER_SURFACE_PREFIX_CONSTRAINT_H_
#define MOZC_CONVERTER_SURFACE_PREFIX_CONSTRAINT_H_

#include <cstddef>
#include <string>
#include <utility>
#include <vector>

namespace mozc {

// Asks a conversion to keep only the paths whose surface (the conversion
// segments' values, the history excluded) starts with `prefix`. Zenz's fixes
// (session/zenz_verify_fixer.h) use it: the result is still a path of Mozc's
// dictionary, with its parts of speech and segments.
struct SurfacePrefixConstraint {
  std::string prefix;
  // Refuse a path that puts kana, in nodes of its own, inside the reading of
  // a word of two or more Kanji on Mozc's own best path (特区|つ for 突厥).
  bool keep_kanji_words = false;

  // Where the reading (bytes, the history excluded) has katakana words that
  // the dictionary lacks (マクネーア): a path can take each as one noun.
  std::vector<std::pair<size_t, size_t>> katakana_words;
  // The last of them is only proposed. There is no path for it where the
  // dictionary, or the user's, has a word with that reading, however it is
  // written.
  bool proposes_katakana_word = false;

  // Only a newly proposed prefix is evidence for changing a compound.
  // Space may later replay the entire displayed sentence verbatim.
  enum class Purpose { kConvert, kCheckSuggestion };
  Purpose purpose = Purpose::kConvert;
  // The sentence under review, before applying the suggested prefix.
  std::string reviewed_value;
  // Full-sentence rescoring checks the whole reading. A single edit
  // also checks the word at the end of the proposed prefix.
  enum class SpellingCheck { kWholeReading, kWord, kBoth };
  SpellingCheck spelling_check = SpellingCheck::kWholeReading;
};

enum class SurfacePrefixOutcome {
  kNotAsked,      // No constraint, or an empty prefix.
  kApplied,       // Converted along the best path with the prefix.
  kNoPath,        // No path has the prefix: converted as without it.
  kKeptWord,      // Keep a compound or a word protected by keep_kanji_words.
  kKeepSpelling,  // Skip this kana respelling and check later words.
  kUnsupported,   // Not a plain one-segment conversion: as without it.
};

}  // namespace mozc

#endif  // MOZC_CONVERTER_SURFACE_PREFIX_CONSTRAINT_H_
