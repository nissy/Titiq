// Copyright 2026, Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_SESSION_ZENZ_CHUNK_PLANNER_H_
#define MOZC_SESSION_ZENZ_CHUNK_PLANNER_H_

#include <cstddef>
#include <string>
#include <vector>

#include "absl/strings/string_view.h"
#include "session/zenz_segment_projection.h"

namespace mozc {
namespace session {

// Splits a long reading into chunks that Zenz converts one after another,
// each with the text before it as context. Zenz gets worse and may stop
// before the end when one request carries a long reading; chunks keep every
// request short.
//
// A chunk ends only where the visible Mozc conversion ends a segment
// (|segments|, whose keys must join to |key|), and holds as many whole
// segments as fit in |max_chunk_chars| characters.
//
// Returns the chunk readings in order; they join to |key|. Returns an empty
// vector when the reading is not split: it already fits in one chunk, the
// segments do not match |key|, or one segment alone is longer than a chunk.
std::vector<std::string> PlanZenzReadingChunks(
    const std::vector<ZenzBaselineSegment>& segments, absl::string_view key,
    size_t max_chunk_chars);

// The last |max_chars| characters of |context| followed by |converted|: the
// left context for the chunk that follows |converted|.
std::string BuildZenzChunkLeftContext(absl::string_view context,
                                      absl::string_view converted,
                                      size_t max_chars);

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_CHUNK_PLANNER_H_
