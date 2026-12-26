// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/zenz_reading_correction.h"

#include <cstddef>
#include <optional>
#include <string>
#include <vector>

#include "absl/strings/string_view.h"
#include "base/util.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"

namespace mozc {
namespace session {
namespace {

bool IsCorrectedSegment(const commands::Preedit::Segment& segment) {
  return segment.has_corrected_reading() && !segment.is_pending_roman() &&
         !segment.key().empty() && !segment.value().empty() &&
         !segment.corrected_reading().empty() &&
         segment.key() != segment.corrected_reading() &&
         (segment.reading_correction_type() == commands::TYPING_CORRECTION ||
          segment.reading_correction_type() == commands::SPELLING_CORRECTION);
}

// Byte offsets of the non-overlapping occurrences of |needle|, left to right.
std::vector<size_t> FindOccurrences(absl::string_view text,
                                    absl::string_view needle) {
  std::vector<size_t> result;
  if (needle.empty()) {
    return result;
  }
  for (size_t pos = text.find(needle); pos != absl::string_view::npos;
       pos = text.find(needle, pos + needle.size())) {
    result.push_back(pos);
  }
  return result;
}

bool AddSegment(absl::string_view key, absl::string_view value,
                commands::Preedit::Segment::Annotation annotation,
                commands::Preedit* preedit) {
  if (key.empty() && value.empty()) {
    return true;
  }
  if (key.empty() || value.empty()) {
    return false;
  }
  commands::Preedit::Segment* segment = preedit->add_segment();
  segment->set_annotation(annotation);
  segment->set_key(std::string(key));
  segment->set_value(std::string(value));
  segment->set_value_length(Util::CharsLen(value));
  return true;
}

}  // namespace

std::optional<std::vector<ReadingCorrectionSpan>> ExtractReadingCorrectionSpans(
    const commands::Preedit& preedit, absl::string_view key,
    absl::string_view value) {
  std::vector<ReadingCorrectionSpan> spans;
  std::string joined_key;
  std::string joined_value;
  for (const commands::Preedit::Segment& segment : preedit.segment()) {
    if (IsCorrectedSegment(segment)) {
      ReadingCorrectionSpan span;
      span.key_offset = joined_key.size();
      span.key = segment.key();
      span.corrected_reading = segment.corrected_reading();
      span.value_offset = joined_value.size();
      span.value = segment.value();
      span.type = segment.reading_correction_type();
      span.shown = segment.shows_corrected_reading();
      spans.push_back(std::move(span));
    }
    joined_key += segment.key();
    joined_value += segment.value();
  }
  if (spans.empty()) {
    return spans;
  }
  if (joined_key != key || joined_value != value) {
    return std::nullopt;
  }
  return spans;
}

std::string ApplyReadingCorrections(
    absl::string_view key, const std::vector<ReadingCorrectionSpan>& spans) {
  std::string result;
  size_t cursor = 0;
  for (const ReadingCorrectionSpan& span : spans) {
    if (span.key_offset < cursor || span.key_offset > key.size() ||
        key.substr(span.key_offset, span.key.size()) != span.key) {
      return std::string(key);
    }
    result.append(key.substr(cursor, span.key_offset - cursor));
    result.append(span.corrected_reading);
    cursor = span.key_offset + span.key.size();
  }
  result.append(key.substr(cursor));
  return result;
}

std::optional<std::vector<size_t>> LocateReadingCorrections(
    absl::string_view mozc_value, absl::string_view zenz_value,
    const std::vector<ReadingCorrectionSpan>& spans) {
  std::vector<size_t> offsets;
  offsets.reserve(spans.size());
  size_t previous_end = 0;
  for (const ReadingCorrectionSpan& span : spans) {
    const std::vector<size_t> in_mozc = FindOccurrences(mozc_value, span.value);
    const std::vector<size_t> in_zenz = FindOccurrences(zenz_value, span.value);
    if (in_mozc.empty() || in_mozc.size() != in_zenz.size()) {
      return std::nullopt;
    }
    size_t index = 0;
    while (index < in_mozc.size() && in_mozc[index] != span.value_offset) {
      ++index;
    }
    if (index == in_mozc.size()) {
      return std::nullopt;
    }
    const size_t offset = in_zenz[index];
    if (offset < previous_end) {
      return std::nullopt;
    }
    offsets.push_back(offset);
    previous_end = offset + span.value.size();
  }
  return offsets;
}

bool BuildPreeditWithReadingCorrections(
    absl::string_view key, absl::string_view zenz_value,
    const std::vector<ReadingCorrectionSpan>& spans,
    const std::vector<size_t>& zenz_offsets,
    commands::Preedit::Segment::Annotation annotation,
    commands::Preedit* preedit) {
  if (spans.size() != zenz_offsets.size()) {
    return false;
  }
  commands::Preedit result;
  size_t key_cursor = 0;
  size_t value_cursor = 0;
  for (size_t i = 0; i < spans.size(); ++i) {
    const ReadingCorrectionSpan& span = spans[i];
    const size_t value_offset = zenz_offsets[i];
    if (span.key_offset < key_cursor || span.key_offset > key.size() ||
        key.substr(span.key_offset, span.key.size()) != span.key ||
        value_offset < value_cursor || value_offset > zenz_value.size() ||
        zenz_value.substr(value_offset, span.value.size()) != span.value) {
      return false;
    }
    if (!AddSegment(
            key.substr(key_cursor, span.key_offset - key_cursor),
            zenz_value.substr(value_cursor, value_offset - value_cursor),
            annotation, &result) ||
        !AddSegment(span.key, span.value, annotation, &result)) {
      return false;
    }
    commands::Preedit::Segment* corrected =
        result.mutable_segment(result.segment_size() - 1);
    corrected->set_corrected_reading(span.corrected_reading);
    corrected->set_reading_correction_type(span.type);
    if (span.shown) corrected->set_shows_corrected_reading(true);
    key_cursor = span.key_offset + span.key.size();
    value_cursor = value_offset + span.value.size();
  }
  if (!AddSegment(key.substr(key_cursor), zenz_value.substr(value_cursor),
                  annotation, &result)) {
    return false;
  }
  *preedit = std::move(result);
  return true;
}

bool OverlapsReadingCorrection(
    size_t key_offset, size_t key_length,
    const std::vector<ReadingCorrectionSpan>& spans) {
  for (const ReadingCorrectionSpan& span : spans) {
    if (key_offset < span.key_offset + span.key.size() &&
        span.key_offset < key_offset + key_length) {
      return true;
    }
  }
  return false;
}

}  // namespace session
}  // namespace mozc
