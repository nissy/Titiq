// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_SESSION_ZENZ_READING_CORRECTION_H_
#define MOZC_SESSION_ZENZ_READING_CORRECTION_H_

#include <cstddef>
#include <optional>
#include <string>
#include <vector>

#include "absl/strings/string_view.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"

namespace mozc {
namespace session {

// A typing or spelling correction that was visible in the Mozc live
// conversion.  Offsets are UTF-8 byte offsets into the live key (the reading
// the user actually typed) and the Mozc value.  These spans are kept apart
// from ProtectedConversionSpan on purpose: they never use prompt placeholders
// or surface repair, and they change the reading given to Zenz.
struct ReadingCorrectionSpan {
  size_t key_offset = 0;
  std::string key;
  std::string corrected_reading;
  size_t value_offset = 0;
  std::string value;
  commands::CandidateAttribute type = commands::DEFAULT_ATTRIBUTE;
  // Preedit::Segment::shows_corrected_reading.
  bool shown = false;
};

// Returns the corrected spans of |preedit|.  An empty vector means that no
// correction is visible.  std::nullopt means that a correction is visible but
// its position cannot be proven against |key| and |value|; callers must not
// let Zenz rewrite such a conversion.
std::optional<std::vector<ReadingCorrectionSpan>> ExtractReadingCorrectionSpans(
    const commands::Preedit& preedit, absl::string_view key,
    absl::string_view value);

// Replaces each corrected span of |key| with its corrected reading.
std::string ApplyReadingCorrections(
    absl::string_view key, const std::vector<ReadingCorrectionSpan>& spans);

// Finds the byte offset of every corrected surface in |zenz_value|.  Each
// surface must occur in |zenz_value| exactly as often as in |mozc_value|, and
// the matching occurrences must keep their order without overlapping.
// Returns std::nullopt when Zenz did not keep a correction.
std::optional<std::vector<size_t>> LocateReadingCorrections(
    absl::string_view mozc_value, absl::string_view zenz_value,
    const std::vector<ReadingCorrectionSpan>& spans);

// Builds a preedit for |zenz_value| that splits at each corrected surface.
// Corrected segments keep the typed key and the corrected reading, and the
// other segments take the typed key between them.  Returns false, leaving
// |preedit| unchanged, if a segment would have an empty key or value.
bool BuildPreeditWithReadingCorrections(
    absl::string_view key, absl::string_view zenz_value,
    const std::vector<ReadingCorrectionSpan>& spans,
    const std::vector<size_t>& zenz_offsets,
    commands::Preedit::Segment::Annotation annotation,
    commands::Preedit* preedit);

// True if [key_offset, key_offset + key_length) shares a byte with a
// corrected key span.
bool OverlapsReadingCorrection(size_t key_offset, size_t key_length,
                               const std::vector<ReadingCorrectionSpan>& spans);

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_READING_CORRECTION_H_
