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
#include "base/strings/unicode.h"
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

bool HasLetter(const absl::string_view text) {
  return text.find_first_of(kLetters) != text.npos;
}

// As many letters in a row are a word (pdf), not what a slip leaves.
constexpr size_t kMinLettersOfWord = 3;

constexpr absl::string_view kParticles[] = {"は", "が", "を", "に", "で",
                                            "と", "も", "へ", "の"};

// What follows a word in letters in one segment.
constexpr absl::string_view kAfterLetters[] = {
    "ですか", "では", "には", "とは", "との", "への", "です",
    "でも",   "から", "まで", "だけ", "は",   "が",   "を",
    "に",     "で",   "と",   "も",   "へ",   "の",   "や"};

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

ConversionOptions OneCandidate(ConversionOptions options) {
  options.max_conversion_candidates_size = 1;
  return options;
}

std::string ReadingOf(const Segments& segments) {
  std::string key;
  for (const Segment& segment : segments.conversion_segments()) {
    absl::StrAppend(&key, segment.key());
  }
  return key;
}

// The segments a candidate shown begins at, and the end.
std::vector<bool> Heads(const Segments& shown) {
  const size_t size = shown.conversion_segments_size();
  std::vector<bool> heads(size + 1);
  for (size_t i = 0; i < size;) {
    heads[i] = true;
    i += std::max<size_t>(1, shown.conversion_segment(i)
                                 .candidate(0)
                                 .effective_converted_segment_count());
  }
  heads[size] = true;
  return heads;
}

// The cost of `reading` after the segments shown before `first`.
std::optional<int> ConvertFrom(const Segments& shown, const size_t first,
                               const absl::string_view reading,
                               const ConversionOptions& options,
                               const ImmutableConverterInterface& converter,
                               const Connector& connector, Segments& probe) {
  probe.Clear();
  if (first == 0) {
    for (const Segment& segment : shown.history_segments()) {
      *probe.add_segment() = segment;
    }
  } else {
    Segment* const before = probe.add_segment();
    *before = shown.conversion_segment(first - 1);
    before->set_segment_type(Segment::HISTORY);
  }
  probe.InitForConvert(reading);
  if (!converter.Convert(options, &probe)) return std::nullopt;
  return PathCost(probe, connector);
}

}  // namespace

KeyAlignment::KeyAlignment(const absl::string_view raw,
                           const absl::string_view key)
    : raw_(raw), key_(key) {
  std::vector<Part> parts;
  size_t at = 0;
  for (size_t begin = 0; begin < raw.size();) {
    size_t end = begin;
    while (end < raw.size() && IsEditable(raw[end])) ++end;
    const absl::string_view rest = key.substr(at);
    if (end == begin) {
      // A capital, a digit or a symbol is one character of the reading.
      const size_t size = rest.empty() ? 0 : strings::OneCharLen(rest.front());
      if (size == 0 || size > rest.size()) return;
      raw_at_.emplace(at, begin);
      parts.push_back({begin, begin + 1, at, at + size, false});
      at += size;
      ++begin;
      continue;
    }
    const absl::string_view run = raw.substr(begin, end - begin);
    const std::string kana = japanese::RomanjiToHiragana(run);
    if (rest.starts_with(kana)) {
      size_t from = begin, to = at;
      for (const auto& [typed, made] : japanese::AlignRomanjiToHiragana(run)) {
        raw_at_.emplace(to, from);
        from += typed.size();
        to += made.size();
      }
      parts.push_back({begin, end, at, at + kana.size(), true});
      at += kana.size();
    } else if (rest.starts_with(run)) {
      raw_at_.emplace(at, begin);
      parts.push_back({begin, end, at, at + run.size(), false});
      at += run.size();
    } else {
      return;
    }
    begin = end;
  }
  if (at != key.size()) return;
  raw_at_.emplace(at, raw.size());
  parts_ = std::move(parts);
  for (const Part& part : parts_) {
    if (!part.kana) letters_.push_back({part.key_begin, part.key_end});
    for (size_t i = part.key_begin; part.kana && i < part.key_end;) {
      size_t end = i;
      while (end < part.key_end && HasLetter(key.substr(end, 1))) ++end;
      if (end - i >= kMinLettersOfWord) {
        letters_.push_back({i, end});
      } else if (end > i) {
        if (!HasUnfinished()) unfinished_begin_ = i;
        unfinished_end_ = end;
      }
      i = std::max(end, i + 1);
    }
  }
}

bool KeyAlignment::TouchesLetters(const size_t begin, const size_t end) const {
  return std::any_of(letters_.begin(), letters_.end(), [&](const auto& word) {
    return begin == end ? word.first <= begin && begin <= word.second
                        : begin < word.second && word.first < end;
  });
}

std::string KeyAlignment::AsTyped(const size_t begin, const size_t end) const {
  if (!HasUnfinished() || unfinished_begin_ < begin || unfinished_end_ > end) {
    return "";
  }
  const absl::string_view text =
      absl::string_view(key_).substr(begin, end - begin);
  size_t word_end = end;
  for (const absl::string_view after : kAfterLetters) {
    if (text.ends_with(after) && end - after.size() >= unfinished_end_ &&
        raw_at_.contains(end - after.size())) {
      word_end = end - after.size();
      break;
    }
  }
  const auto from = raw_at_.find(begin);
  const auto to = raw_at_.find(word_end);
  if (from == raw_at_.end() || to == raw_at_.end()) return "";
  return absl::StrCat(
      absl::string_view(raw_).substr(from->second, to->second - from->second),
      absl::string_view(key_).substr(word_end, end - word_end));
}

std::vector<ReadingEdit> EditReadings(
    const absl::string_view raw, const absl::string_view key,
    const std::vector<std::string>& segment_keys,
    const std::vector<bool>& locked) {
  const KeyAlignment keys(raw, key);
  if (raw.size() < kMinKeys || raw.size() > kMaxSearchedKeys ||
      segment_keys.empty()) {
    return {};
  }
  struct Found {
    Edit edit;
    size_t at;
    size_t last_segment;
    std::string reading;
  };
  const std::vector<size_t> ends = Ends(segment_keys);
  const auto is_locked = [&](const size_t segment) {
    return segment < locked.size() && locked[segment];
  };
  // Of a reading made in two ways, the cheaper edit counts.
  absl::flat_hash_map<std::string, Edit> best;
  for (const KeyAlignment::Part& part : keys.parts()) {
    if (!part.kana) continue;
    const auto add = [&](const std::string& edited, const Edit edit) {
      std::string reading = absl::StrCat(key.substr(0, part.key_begin),
                                         japanese::RomanjiToHiragana(edited),
                                         key.substr(part.key_end));
      if (reading.empty() || reading == key) return;
      const auto [it, inserted] = best.try_emplace(std::move(reading), edit);
      if (!inserted) it->second = std::min(it->second, edit);
    };
    const std::string typed(
        raw.substr(part.raw_begin, part.raw_end - part.raw_begin));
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
  }

  std::vector<std::vector<Found>> by_segment(segment_keys.size());
  for (auto& [reading, edit] : best) {
    const auto [head, tail] = SharedEnds(key, reading);
    const size_t end = key.size() - tail;
    // The letters left are all replaced, and no others come up.
    if (HasLetter(absl::string_view(reading).substr(
            head, reading.size() - tail - head)) ||
        (keys.HasUnfinished() &&
         (keys.unfinished_begin() < head || keys.unfinished_end() > end)) ||
        keys.TouchesLetters(head, end)) {
      continue;
    }
    const size_t segment = SegmentAt(ends, head);
    const size_t last_segment = SegmentAt(ends, end > head ? end - 1 : head);
    bool stays = false;
    for (size_t i = segment; i <= last_segment; ++i) stays |= is_locked(i);
    if (stays) continue;
    by_segment[segment].push_back({edit, head, last_segment, reading});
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
    result.push_back({.reading = std::move(found.reading),
                      .penalty = Penalty(found.edit),
                      .changes_length = found.edit == Edit::kInsertion ||
                                        found.edit == Edit::kDeletion,
                      .segment = segment,
                      .last_segment = found.last_segment});
  };
  std::vector<size_t> order;
  for (size_t i = 0; i < segment_keys.size(); ++i) order.push_back(i);
  std::stable_sort(order.begin(), order.end(),
                   [&](const size_t a, const size_t b) {
                     return segment_keys[a].size() < segment_keys[b].size();
                   });
  bool left = true;
  for (size_t round = 0; left; ++round) {
    left = false;
    for (const size_t segment : order) {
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
                             const Connector& connector, SearchLimits limits)
    : options_(OneCandidate(options)),
      converter_(converter),
      connector_(connector),
      key_(ReadingOf(shown)),
      keys_(raw, key_),
      limits_(std::move(limits)) {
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
  }
  heads_ = Heads(shown_);
  ends_ = Ends(segment_keys_);
  edits_ = EditReadings(raw, key_, segment_keys_, limits_.locked);
  if (edits_.size() > kMaxReadings) edits_.resize(kMaxReadings);
  done_ = edits_.empty();
}

// Of `reading` in the place of the segments from `first` on.
std::optional<int> ReadingSearch::ConvertCost(const size_t first,
                                              const absl::string_view reading) {
  return ConvertFrom(shown_, first, reading, options_, converter_, connector_,
                     probe_);
}

bool ReadingSearch::IsLocked(const size_t segment) const {
  return segment < limits_.locked.size() && limits_.locked[segment];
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
    if (heads_[i + 1] && value_at.contains(ends_[i])) {
      first = i + 1;
      begin = ends_[i];
    }
  }
  const size_t diff_end = key_.size() - tail;
  for (size_t i = first; i < ends_.size(); ++i) {
    if (ends_[i] < diff_end || !heads_[i + 1]) continue;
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
    correction.conversion_segments = probe_.conversion_segments_size();
    correction.replaces_letters =
        HasLetter(absl::string_view(key_).substr(head, diff_end - head));
    correction.changes_length = edit.changes_length;
    correction.typed_value = keys_.AsTyped(begin, ends_[i]);
    bool stays = false;
    for (size_t j = first; j <= i; ++j) stays |= IsLocked(j);
    // The reading as it is, in kana, is no other text.
    if (stays || correction.corrected_value == correction.source ||
        (limits_.allows &&
         !limits_.allows(correction.source, correction.corrected_reading,
                         correction.corrected_value))) {
      break;
    }
    found_.push_back(std::move(correction));
    break;
  }
  return true;
}

std::vector<ReadingCorrection> ReadingSearch::Take() {
  if (!done_) return {};
  return std::move(found_);
}

std::vector<ParticleChange> FindParticleChanges(
    const Segments& shown, const ConversionOptions& options,
    const ImmutableConverterInterface& converter, const Connector& connector,
    const SearchLimits& limits, const absl::FunctionRef<bool()> goes_on) {
  std::vector<ParticleChange> changes;
  const size_t size = shown.conversion_segments_size();
  if (size == 0) return changes;
  for (const Segment& segment : shown.all()) {
    if (segment.candidates_size() == 0) return changes;
  }
  const ConversionOptions one = OneCandidate(options);
  const std::vector<bool> heads = Heads(shown);
  Segments probe;
  for (size_t i = 0; i < size; ++i) {
    if (!heads[i]) continue;
    size_t next = i + 1;
    while (!heads[next]) ++next;
    bool stays = false;
    std::string source, after;
    for (size_t j = i; j < next; ++j) {
      stays |= j < limits.locked.size() && limits.locked[j];
      absl::StrAppend(&source, shown.conversion_segment(j).key());
    }
    if (next < size) after = shown.conversion_segment(next).key();
    const Candidate& candidate = shown.conversion_segment(i).candidate(0);
    const absl::string_view particle = candidate.functional_key();
    if (stays || candidate.content_value.empty() ||
        candidate.functional_value() != particle ||
        !source.ends_with(particle) ||
        std::find(std::begin(kParticles), std::end(kParticles), particle) ==
            std::end(kParticles)) {
      continue;
    }
    const auto cost_of = [&](const absl::string_view reading) {
      return ConvertFrom(shown, i, absl::StrCat(reading, after), one, converter,
                         connector, probe);
    };
    if (!goes_on()) return {};
    const std::optional<int> literal = cost_of(source);
    if (!literal) continue;
    const absl::string_view word =
        absl::string_view(source).substr(0, source.size() - particle.size());
    for (const absl::string_view other : kParticles) {
      if (other == particle) continue;
      ParticleChange change;
      change.segment = i;
      change.segment_count = next - i;
      change.source = source;
      change.reading = absl::StrCat(word, other);
      change.value = absl::StrCat(candidate.content_value, other);
      if (limits.allows &&
          !limits.allows(change.source, change.reading, change.value)) {
        continue;
      }
      if (!goes_on()) return {};
      const std::optional<int> cost = cost_of(change.reading);
      if (!cost) continue;
      change.cost = *cost - *literal;
      changes.push_back(std::move(change));
    }
  }
  std::stable_sort(changes.begin(), changes.end(),
                   [](const ParticleChange& a, const ParticleChange& b) {
                     return a.cost < b.cost;
                   });
  return changes;
}

}  // namespace mozc::converter
