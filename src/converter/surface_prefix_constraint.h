// Copyright 2026 Titiq contributors.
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
  // An initial suggestion with a confirmed empty preceding context.
  // An omitted prompt or a later replay cannot establish this.
  bool initial_standalone = false;
  // Only a scored suggestion can relax the whole-expression split veto.
  // A speculative lookup must still pass the stricter check.
  bool strong_split_evidence = false;
};

// Exact dictionary replay required for a scored surface. A path has only
// one shape, shared by the proposed spelling and the final conversion.
enum class SegmentReplay {
  kStandard,
  kBoundaryShift,  // Verify all moved heads in place, without inserting any.
  kSingleKana,     // Replace a kana spelling on the original one-word path.
  kShortPair,      // One supported change on a verified two-segment path.
  kReplaceBoth,    // Replace both words of the original two-segment path.
  kJoinLastEdits,  // Join only the last two of three dictionary edits.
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
