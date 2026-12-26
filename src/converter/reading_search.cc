// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "converter/reading_search.h"

#include <algorithm>
#include <cstddef>
#include <map>
#include <optional>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "absl/container/flat_hash_map.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "base/strings/japanese.h"
#include "base/util.h"
#include "converter/candidate.h"
#include "converter/connector.h"
#include "converter/immutable_converter_interface.h"
#include "converter/segments.h"
#include "request/options.h"

namespace mozc::converter {
namespace {

constexpr absl::string_view kLetters = "abcdefghijklmnopqrstuvwxyz";
constexpr size_t kMinKeys = 4;
constexpr size_t kMaxKeys = 48;

// In the order they are looked at in one segment.
enum class Edit { kTransposition, kSubstitution, kInsertion, kDeletion };

constexpr int Penalty(const Edit edit) {
  switch (edit) {
    case Edit::kTransposition:
      return 900;
    case Edit::kSubstitution:
    case Edit::kInsertion:
      return 1000;
    case Edit::kDeletion:
      return 1300;
  }
  return 1000;
}

bool IsEditable(const char c) { return c == '-' || (c >= 'a' && c <= 'z'); }

// As a conversion reads the keys: an n at the end is ん.
std::string ReadingOf(const absl::string_view keys) {
  std::string reading = japanese::RomanjiToHiragana(keys);
  if (reading.ends_with('n')) {
    reading.pop_back();
    reading.append("ん");
  }
  return reading;
}

bool HasLetter(const absl::string_view text) {
  return text.find_first_of(kLetters) != text.npos;
}

// The keys next to `key` on a staggered desktop QWERTY keyboard, and the
// keys of the same kana with another voicing.
std::string KeysNear(const char key) {
  static constexpr struct {
    absl::string_view keys;
    int offset;  // In quarters of a key.
  } kRows[] = {{"qwertyuiop-", 0}, {"asdfghjkl", 1}, {"zxcvbnm", 3}};
  std::string near;
  for (int row = 0; row < 3; ++row) {
    const size_t column = kRows[row].keys.find(key);
    if (column == absl::string_view::npos) continue;
    const int x = static_cast<int>(column) * 4 + kRows[row].offset;
    for (int other = std::max(0, row - 1); other <= std::min(2, row + 1);
         ++other) {
      for (size_t i = 0; i < kRows[other].keys.size(); ++i) {
        const int distance = static_cast<int>(i) * 4 + kRows[other].offset - x;
        if (kRows[other].keys[i] != key && distance >= -4 && distance <= 4) {
          near.push_back(kRows[other].keys[i]);
        }
      }
    }
  }
  for (const absl::string_view voicing : {"kg", "sz", "td", "hbp"}) {
    if (voicing.find(key) == voicing.npos) continue;
    for (const char other : voicing) {
      if (near.find(other) == near.npos && other != key) near.push_back(other);
    }
  }
  return near;
}

// Bytes the two share from the start and, of the rest, from the end; never a
// part of a character.
std::pair<size_t, size_t> SharedEnds(const absl::string_view a,
                                     const absl::string_view b) {
  const std::vector<std::string> x = Util::SplitStringToUtf8Chars(a);
  const std::vector<std::string> y = Util::SplitStringToUtf8Chars(b);
  const size_t size = std::min(x.size(), y.size());
  size_t head = 0, head_bytes = 0;
  while (head < size && x[head] == y[head]) head_bytes += x[head++].size();
  size_t tail = 0, tail_bytes = 0;
  while (tail < size - head &&
         x[x.size() - 1 - tail] == y[y.size() - 1 - tail]) {
    tail_bytes += x[x.size() - 1 - tail++].size();
  }
  return {head_bytes, tail_bytes};
}

std::vector<size_t> Ends(const std::vector<std::string>& keys) {
  std::vector<size_t> ends;
  size_t end = 0;
  for (const std::string& key : keys) ends.push_back(end += key.size());
  return ends;
}

// The first segment that holds the byte at `offset`, or the last one.
size_t SegmentAt(const std::vector<size_t>& ends, const size_t offset) {
  const size_t segment =
      std::upper_bound(ends.begin(), ends.end(), offset) - ends.begin();
  return std::min(segment, ends.size() - 1);
}

// Of the top path: the word costs, which include the transitions inside a
// segment, and each boundary once, from the segment before to the end. A word
// of the user's dictionary counts as any other: it is in both readings
// compared, or it is what the user means.
std::optional<int> PathCost(const Segments& segments,
                            const Connector& connector) {
  int cost = 0;
  int rid = 0;
  if (const size_t size = segments.history_segments_size(); size > 0) {
    const Segment& last = segments.history_segment(size - 1);
    if (last.candidates_size() > 0) rid = last.candidate(0).rid;
  }
  for (const Segment& segment : segments.conversion_segments()) {
    if (segment.candidates_size() == 0) return std::nullopt;
    const Candidate& candidate = segment.candidate(0);
    cost += connector.GetTransitionCost(rid, candidate.lid) + candidate.wcost;
    rid = candidate.rid;
  }
  return cost + connector.GetTransitionCost(rid, 0);
}

}  // namespace

std::vector<ReadingEdit> EditReadings(
    const absl::string_view raw, const absl::string_view key,
    const std::vector<std::string>& segment_keys) {
  if (raw.size() < kMinKeys || raw.size() > kMaxKeys || segment_keys.empty() ||
      !std::all_of(raw.begin(), raw.end(), IsEditable) ||
      ReadingOf(raw) != key) {
    return {};
  }
  struct Found {
    Edit edit;
    size_t at;
    size_t last_segment;
    std::string reading;
  };
  const std::vector<size_t> ends = Ends(segment_keys);
  // Of a reading made in two ways, the cheaper edit counts.
  absl::flat_hash_map<std::string, Edit> best;
  const auto add = [&](const std::string& edited, const Edit edit) {
    std::string reading = ReadingOf(edited);
    if (reading.empty() || reading == key || HasLetter(reading)) return;
    const auto [it, inserted] = best.try_emplace(std::move(reading), edit);
    if (!inserted) it->second = std::min(it->second, edit);
  };
  const std::string typed(raw);
  for (size_t i = 0; i < typed.size(); ++i) {
    if (i + 1 < typed.size() && typed[i] != typed[i + 1]) {
      std::string edited = typed;
      std::swap(edited[i], edited[i + 1]);
      add(edited, Edit::kTransposition);
    }
    for (const char near : KeysNear(typed[i])) {
      std::string edited = typed;
      edited[i] = near;
      add(edited, Edit::kSubstitution);
    }
    for (const char missing : absl::string_view("aiueon")) {
      add(std::string(typed).insert(i, 1, missing), Edit::kInsertion);
    }
    add(std::string(typed).erase(i, 1), Edit::kDeletion);
  }
  for (const char missing : absl::string_view("aiueon")) {
    add(typed + missing, Edit::kInsertion);
  }

  std::vector<std::vector<Found>> by_segment(segment_keys.size());
  for (auto& [reading, edit] : best) {
    const auto [head, tail] = SharedEnds(key, reading);
    const size_t end = key.size() - tail;
    by_segment[SegmentAt(ends, head)].push_back(
        {edit, head, SegmentAt(ends, end > head ? end - 1 : head), reading});
  }
  for (std::vector<Found>& found : by_segment) {
    std::sort(found.begin(), found.end(), [](const Found& a, const Found& b) {
      return std::tie(a.edit, a.at, a.reading) <
             std::tie(b.edit, b.at, b.reading);
    });
  }
  std::vector<ReadingEdit> result;
  const auto take = [&](const size_t segment, const size_t i) {
    Found& found = by_segment[segment][i];
    result.push_back({std::move(found.reading), Penalty(found.edit), segment,
                      found.last_segment});
  };
  std::vector<size_t> others;
  for (size_t i = 0; i < segment_keys.size(); ++i) {
    if (HasLetter(segment_keys[i]) ||
        (i > 0 && HasLetter(segment_keys[i - 1])) ||
        (i + 1 < segment_keys.size() && HasLetter(segment_keys[i + 1]))) {
      for (size_t j = 0; j < by_segment[i].size(); ++j) take(i, j);
    } else {
      others.push_back(i);
    }
  }
  std::stable_sort(others.begin(), others.end(),
                   [&](const size_t a, const size_t b) {
                     return segment_keys[a].size() < segment_keys[b].size();
                   });
  bool left = true;
  for (size_t round = 0; left; ++round) {
    left = false;
    for (const size_t segment : others) {
      if (round >= by_segment[segment].size()) continue;
      take(segment, round);
      left = true;
    }
  }
  return result;
}

ReadingSearch::ReadingSearch(const absl::string_view raw, const Segments& shown,
                             const ConversionOptions& options,
                             const ImmutableConverterInterface& converter,
                             const Connector& connector)
    : options_([&] {
        ConversionOptions one = options;
        one.max_conversion_candidates_size = 1;
        return one;
      }()),
      converter_(converter),
      connector_(connector) {
  for (const Segment& segment : shown.all()) {
    if (segment.candidates_size() == 0) {
      done_ = true;
      return;
    }
    Segment* const copy = shown_.add_segment();
    copy->set_key(segment.key());
    copy->set_segment_type(segment.segment_type());
    *copy->add_candidate() = segment.candidate(0);
  }
  for (const Segment& segment : shown_.conversion_segments()) {
    segment_keys_.emplace_back(segment.key());
    absl::StrAppend(&key_, segment.key());
  }
  ends_ = Ends(segment_keys_);
  edits_ = EditReadings(raw, key_, segment_keys_);
  if (edits_.size() > kMaxReadings) edits_.resize(kMaxReadings);
  done_ = edits_.empty();
}

// Of `reading` in the place of the segments from `first` on.
std::optional<int> ReadingSearch::ConvertCost(const size_t first,
                                              const absl::string_view reading) {
  probe_.Clear();
  if (first == 0) {
    for (const Segment& segment : shown_.history_segments()) {
      *probe_.add_segment() = segment;
    }
  } else {
    Segment* const before = probe_.add_segment();
    *before = shown_.conversion_segment(first - 1);
    before->set_segment_type(Segment::HISTORY);
  }
  probe_.InitForConvert(reading);
  if (!converter_.Convert(options_, &probe_)) return std::nullopt;
  return PathCost(probe_, connector_);
}

bool ReadingSearch::Step() {
  if (done_) return false;
  if (in_window_) {
    if (StepInWindow()) return true;
    std::stable_sort(
        scored_.begin(), scored_.end(),
        [](const Scored& a, const Scored& b) { return a.cost < b.cost; });
    if (scored_.size() > kMaxWholeReadings) scored_.resize(kMaxWholeReadings);
    in_window_ = false;
  }
  if (StepWhole()) return true;
  std::stable_sort(found_.begin(), found_.end(),
                   [](const ReadingCorrection& a, const ReadingCorrection& b) {
                     return a.cost < b.cost;
                   });
  done_ = true;
  return false;
}

bool ReadingSearch::StepInWindow() {
  if (next_ >= edits_.size()) return false;
  const ReadingEdit& edit = edits_[next_];
  const auto [it, added] =
      windows_.try_emplace({edit.segment, edit.last_segment});
  Window& window = it->second;
  if (added) {
    window.first = edit.segment == 0 ? 0 : edit.segment - 1;
    window.begin = window.first == 0 ? 0 : ends_[window.first - 1];
    window.end = ends_[std::min(edit.last_segment + 1, ends_.size() - 1)];
    window.literal_cost =
        ConvertCost(window.first, absl::string_view(key_).substr(
                                      window.begin, window.end - window.begin));
    return true;
  }
  ++next_;
  // Around the window everything is as typed.
  const size_t after = key_.size() - window.end;
  if (!window.literal_cost) return true;
  const absl::string_view reading =
      absl::string_view(edit.reading)
          .substr(window.begin, edit.reading.size() - window.begin - after);
  if (reading.empty()) return true;
  if (const std::optional<int> cost = ConvertCost(window.first, reading)) {
    scored_.push_back({*cost - *window.literal_cost + edit.penalty, next_ - 1});
  }
  return true;
}

bool ReadingSearch::StepWhole() {
  if (scored_.empty() || next_whole_ > scored_.size()) return false;
  if (next_whole_ == 0) {
    ++next_whole_;
    literal_cost_ = ConvertCost(0, key_);
    if (!literal_cost_) next_whole_ = scored_.size() + 1;
    return true;
  }
  const ReadingEdit& edit = edits_[scored_[next_whole_++ - 1].edit];
  const std::optional<int> cost = ConvertCost(0, edit.reading);
  if (!cost) return true;

  ReadingCorrection correction;
  correction.reading = edit.reading;
  correction.cost = *cost - *literal_cost_ + edit.penalty;
  // Boundaries both conversions have, before and after the edit.
  std::map<size_t, size_t> value_at = {{0, 0}};
  size_t offset = 0;
  for (const Segment& segment : probe_.conversion_segments()) {
    absl::StrAppend(&correction.value, segment.candidate(0).value);
    offset += segment.key().size();
    value_at.emplace(offset, correction.value.size());
  }
  const auto [head, tail] = SharedEnds(key_, edit.reading);
  size_t first = 0, begin = 0;
  for (size_t i = 0; i + 1 < ends_.size() && ends_[i] <= head; ++i) {
    if (value_at.contains(ends_[i])) {
      first = i + 1;
      begin = ends_[i];
    }
  }
  const size_t diff_end = key_.size() - tail;
  for (size_t i = first; i < ends_.size(); ++i) {
    if (ends_[i] < diff_end) continue;
    const size_t end = ends_[i] + edit.reading.size() - key_.size();
    const auto it = value_at.find(end);
    if (it == value_at.end() || end <= begin) continue;
    const size_t value_begin = value_at[begin];
    correction.segment = first;
    correction.segment_count = i + 1 - first;
    correction.source = key_.substr(begin, ends_[i] - begin);
    correction.corrected_reading = edit.reading.substr(begin, end - begin);
    correction.corrected_value =
        correction.value.substr(value_begin, it->second - value_begin);
    found_.push_back(std::move(correction));
    break;
  }
  return true;
}

std::vector<ReadingCorrection> ReadingSearch::Take() {
  if (!done_) return {};
  return std::move(found_);
}

}  // namespace mozc::converter
