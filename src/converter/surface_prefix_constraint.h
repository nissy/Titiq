// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_CONVERTER_SURFACE_PREFIX_CONSTRAINT_H_
#define MOZC_CONVERTER_SURFACE_PREFIX_CONSTRAINT_H_

#include <string>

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
};

enum class SurfacePrefixOutcome {
  kNotAsked,     // No constraint, or an empty prefix.
  kApplied,      // Converted along the best path with the prefix.
  kNoPath,       // No path has the prefix: converted as without it.
  kKeptWord,     // The best path with it was refused (keep_kanji_words).
  kUnsupported,  // Not a plain one-segment conversion: as without it.
};

}  // namespace mozc

#endif  // MOZC_CONVERTER_SURFACE_PREFIX_CONSTRAINT_H_
