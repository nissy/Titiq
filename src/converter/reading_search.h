// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// The readings the retry key proposes for a mistyped text: every text one
// key away from the keys typed, narrowed by the cost of its conversion.
// Unlike the automatic correction (romaji_typing_correction.h) it also edits
// keys that form known words, as the user has said that the text is wrong.

#ifndef MOZC_CONVERTER_READING_SEARCH_H_
#define MOZC_CONVERTER_READING_SEARCH_H_

#include <cstddef>
#include <map>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/strings/string_view.h"
#include "converter/connector.h"
#include "converter/immutable_converter_interface.h"
#include "converter/segments.h"
#include "request/options.h"

namespace mozc::converter {

struct ReadingEdit {
  std::string reading;
  // Language cost the edit must save.
  int penalty = 0;
  // The segments of the text shown where it differs first and last.
  size_t segment = 0;
  size_t last_segment = 0;

  bool operator==(const ReadingEdit&) const = default;
};

// The readings one edit of `raw` away from `key`, the reading of `raw`, that
// leave no unfinished romaji, each once. First those at or next to a letter
// left in `segment_keys` (the readings of the segments shown), then one of
// each other segment in turn, the shortest segment first. Empty when `raw`
// was not typed with the default romaji table.
std::vector<ReadingEdit> EditReadings(
    absl::string_view raw, absl::string_view key,
    const std::vector<std::string>& segment_keys);

struct ReadingCorrection {
  // The whole reading, and its conversion.
  std::string reading;
  std::string value;
  // The segments shown that the correction replaces: the fewest that hold
  // the edit and end where the corrected conversion has a boundary, too.
  size_t segment = 0;
  size_t segment_count = 0;
  std::string source;
  std::string corrected_reading;
  std::string corrected_value;
  // Language cost above that of the reading as typed, the penalty included.
  int cost = 0;
};

// Searches in steps of one conversion, so that the caller can look after
// something else in between.
class ReadingSearch {
 public:
  // `shown` is the conversion on screen. `converter` and `connector` must
  // outlive the search.
  ReadingSearch(absl::string_view raw, const Segments& shown,
                const ConversionOptions& options,
                const ImmutableConverterInterface& converter,
                const Connector& connector);

  // Converts once. False when nothing is left to do.
  bool Step();

  // The best first. Empty until Step() returned false.
  std::vector<ReadingCorrection> Take();

  // As many readings are looked at, and converted as a whole.
  static constexpr size_t kMaxReadings = 128;
  static constexpr size_t kMaxWholeReadings = 8;

 private:
  struct Scored {
    int cost;
    size_t edit;
  };
  // The edited segments with their neighbours.
  struct Window {
    size_t first = 0;
    size_t begin = 0;
    size_t end = 0;
    std::optional<int> literal_cost;
  };

  std::optional<int> ConvertCost(size_t first, absl::string_view reading);
  bool StepInWindow();
  bool StepWhole();

  const ConversionOptions options_;
  const ImmutableConverterInterface& converter_;
  const Connector& connector_;
  // The segments shown with their top candidate only, after the history.
  Segments shown_;
  std::vector<std::string> segment_keys_;
  std::vector<size_t> ends_;
  std::string key_;
  std::vector<ReadingEdit> edits_;
  // By the first and the last segment edited.
  std::map<std::pair<size_t, size_t>, Window> windows_;
  Segments probe_;
  size_t next_ = 0;
  std::vector<Scored> scored_;
  bool in_window_ = true;
  std::optional<int> literal_cost_;
  size_t next_whole_ = 0;
  std::vector<ReadingCorrection> found_;
  bool done_ = false;
};

}  // namespace mozc::converter

#endif  // MOZC_CONVERTER_READING_SEARCH_H_
