// Copyright 2026, Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/zenz_chunk_planner.h"

#include <cstddef>
#include <string>
#include <utility>
#include <vector>

#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "base/util.h"

namespace mozc {
namespace session {

std::vector<std::string> PlanZenzReadingChunks(
    const std::vector<ZenzBaselineSegment>& segments,
    const absl::string_view key, const size_t max_chunk_chars) {
  if (max_chunk_chars == 0 || Util::CharsLen(key) <= max_chunk_chars) {
    return {};
  }

  std::string joined;
  for (const ZenzBaselineSegment& segment : segments) {
    if (segment.key.empty() ||
        Util::CharsLen(segment.key) > max_chunk_chars) {
      return {};
    }
    joined.append(segment.key);
  }
  if (joined != key) {
    return {};
  }

  std::vector<std::string> chunks;
  std::string current;
  size_t current_chars = 0;
  for (const ZenzBaselineSegment& segment : segments) {
    const size_t chars = Util::CharsLen(segment.key);
    if (!current.empty() && current_chars + chars > max_chunk_chars) {
      chunks.push_back(std::move(current));
      current.clear();
      current_chars = 0;
    }
    current.append(segment.key);
    current_chars += chars;
  }
  if (!current.empty()) {
    chunks.push_back(std::move(current));
  }
  return chunks;
}

std::string BuildZenzChunkLeftContext(const absl::string_view context,
                                      const absl::string_view converted,
                                      const size_t max_chars) {
  const std::string joined = absl::StrCat(context, converted);
  const size_t chars = Util::CharsLen(joined);
  if (chars <= max_chars) {
    return joined;
  }
  return std::string(Util::Utf8SubString(joined, chars - max_chars));
}

}  // namespace session
}  // namespace mozc
