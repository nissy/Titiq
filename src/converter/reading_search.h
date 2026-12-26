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
#include <functional>
#include <map>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/functional/function_ref.h"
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
  // A key was left out or is one too many, not another key in its place.
  bool changes_length = false;
  // The segments of the text shown where it differs first and last.
  size_t segment = 0;
  size_t last_segment = 0;

  bool operator==(const ReadingEdit&) const = default;
};

// Which keys of `raw` made which part of `key`, its reading.
class KeyAlignment {
 public:
  // Keys that made kana with the default romaji table, or were typed as they
  // are: capitals, digits, symbols, and what was typed in ASCII input.
  struct Part {
    size_t raw_begin = 0;
    size_t raw_end = 0;
    size_t key_begin = 0;
    size_t key_end = 0;
    bool kana = false;
  };

  KeyAlignment(absl::string_view raw, absl::string_view key);

  // Empty when `key` is not the reading of `raw` with the default table.
  const std::vector<Part>& parts() const { return parts_; }

  // Letters that no kana came of. Three or more in a row are a word in
  // letters (pdf), and not among them.
  bool HasUnfinished() const { return unfinished_begin_ < unfinished_end_; }
  // From the first to the last of them, in `key`.
  size_t unfinished_begin() const { return unfinished_begin_; }
  size_t unfinished_end() const { return unfinished_end_; }
  // Whether the part of `key` is in a word in letters, or typed as it is. An
  // empty part is what is next to it, too.
  bool TouchesLetters(size_t begin, size_t end) const;

  // The part of `key` with its unfinished word as the letters typed: macを
  // for まcを. Empty without such a word.
  std::string AsTyped(size_t begin, size_t end) const;

 private:
  const std::string raw_;
  const std::string key_;
  std::vector<Part> parts_;
  // Offsets in `key` with the ones in `raw`, where a syllable begins.
  std::map<size_t, size_t> raw_at_;
  std::vector<std::pair<size_t, size_t>> letters_;
  size_t unfinished_begin_ = 0;
  size_t unfinished_end_ = 0;
};

// The readings one edit of the keys away from `key` that leave no unfinished
// romaji, each once: one of each segment in turn, the shortest segment first.
// `segment_keys` are the readings of the segments shown; those that are
// `locked` (none, when empty) stay as they are.
std::vector<ReadingEdit> EditReadings(
    absl::string_view raw, absl::string_view key,
    const std::vector<std::string>& segment_keys,
    const std::vector<bool>& locked = {});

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
  // The number of segments of the whole corrected conversion.
  size_t conversion_segments = 0;
  // Whether letters are among what the edit replaced: the reading typed is no
  // word of any text.
  bool replaces_letters = false;
  bool changes_length = false;
  // The segments it replaces with the letters typed (macを for まcを), where
  // letters are left in them.
  std::string typed_value;
  // Language cost above that of the reading as typed, the penalty included.
  int cost = 0;
};

// A segment shown with another particle.
struct ParticleChange {
  size_t segment = 0;
  size_t segment_count = 1;
  std::string source;
  std::string reading;
  std::string value;
  // Language cost above that of the particle shown.
  int cost = 0;
};

// What the search may not change or propose.
struct SearchLimits {
  // The segments shown that stay as they are. None, when empty.
  std::vector<bool> locked;
  // Whether a reading and its text may take the place of the one typed.
  std::function<bool(absl::string_view source, absl::string_view reading,
                     absl::string_view value)>
      allows;
};

// The likeliest first. `shown` is the conversion on screen, with the
// candidates shown at the top. `goes_on` is asked before each conversion: once
// it is false, there are none.
std::vector<ParticleChange> FindParticleChanges(
    const Segments& shown, const ConversionOptions& options,
    const ImmutableConverterInterface& converter, const Connector& connector,
    const SearchLimits& limits, absl::FunctionRef<bool()> goes_on);

// Of more keys than this no reading or particle is looked for.
inline constexpr size_t kMaxSearchedKeys = 48;

// Searches in steps of one conversion, so that the caller can look after
// something else in between.
class ReadingSearch {
 public:
  // `shown` is the conversion on screen, with the candidates shown at the top.
  // `converter` and `connector` must outlive the search.
  ReadingSearch(absl::string_view raw, const Segments& shown,
                const ConversionOptions& options,
                const ImmutableConverterInterface& converter,
                const Connector& connector, SearchLimits limits = {});

  // Converts once. False when nothing is left to do.
  bool Step();

  // The best first. Empty until Step() returned false.
  std::vector<ReadingCorrection> Take();

  // As many readings are looked at, and converted as a whole.
  static constexpr size_t kMaxReadings = 192;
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
  bool IsLocked(size_t segment) const;
  bool StepInWindow();
  bool StepWhole();

  const ConversionOptions options_;
  const ImmutableConverterInterface& converter_;
  const Connector& connector_;
  // The segments shown with their top candidate only, after the history.
  Segments shown_;
  std::vector<std::string> segment_keys_;
  std::vector<size_t> ends_;
  // Whether a candidate shown begins there; one can cover several segments.
  std::vector<bool> heads_;
  std::string key_;
  const KeyAlignment keys_;
  const SearchLimits limits_;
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
