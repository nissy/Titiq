// Copyright 2026, Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "converter/romaji_typing_correction.h"

#include <algorithm>
#include <cstddef>
#include <functional>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/strings/string_view.h"
#include "base/strings/japanese.h"
#include "base/util.h"
#include "converter/attribute.h"
#include "converter/segments.h"

namespace mozc::converter {
namespace {

constexpr absl::string_view kVowels = "aiueo";
// Neighbours of each vowel on a staggered desktop QWERTY keyboard.
constexpr absl::string_view kVowelNeighbours[] = {"qwsz", "ujko", "yhji",
                                                  "wrsd", "ipkl"};

// Language cost an edit must save before it is offered. A swap of two keys
// keeps the reading length; a missing key lengthens it. An extra key shortens
// the reading, and a shorter reading needs fewer words, so it pays more.
enum class Edit { kTransposition, kSubstitution, kInsertion, kDeletion };
constexpr int EditPenalty(Edit edit) {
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

struct ReadingAlternative {
  std::string reading;
  bool needs_history;
  Edit edit;
};

// Only expand the search for an isolated, unconverted consonant between kana.
bool HasStrandedConsonant(absl::string_view key, const Segments& segments) {
  const size_t pos = key.find_first_of("bcdfghjklmnpqrstvwxyz");
  if (pos == key.npos || pos == 0 || pos + 1 == key.size() ||
      Util::GetScriptType(key.substr(0, pos)) != Util::HIRAGANA ||
      Util::GetScriptType(key.substr(pos + 1)) != Util::HIRAGANA)
    return false;
  for (const auto& segment : segments.conversion_segments()) {
    if (segment.key() == key.substr(pos, 1)) return true;
  }
  return false;
}

bool IsLeftoverLetter(absl::string_view kana) {
  return kana.size() == 1 && kana[0] >= 'a' && kana[0] <= 'z';
}

std::vector<ReadingAlternative> GetReadingAlternatives(
    const ConversionRequest& request, const Segments& original,
    bool stranded_consonant,
    absl::Span<const prediction::UserHistoryStorage::CorrectionSpan> learned) {
  const std::string raw = request.composer().GetRawString();
  if (raw.size() < 4 || raw.size() > 48 ||
      raw.find_first_not_of("abcdefghijklmnopqrstuvwxyz-") != raw.npos ||
      japanese::RomanjiToHiragana(raw) != request.key()) {
    return {};
  }
  // Find the actual keystroke offsets for ambiguous kana and leftover Roman
  // letters. A custom table or an explicitly supplied, unrelated query must
  // never be interpreted with the default Roman table.
  const auto chunks = japanese::AlignRomanjiToHiragana(raw);
  // A trailing letter is the start of the next kana, still being typed.
  if (chunks.empty() || IsLeftoverLetter(chunks.back().second)) return {};

  // Earlier tiers are probed first, so that a long input cannot spend the
  // whole budget on ordinary vowel pairs before reaching a broken word.
  enum Tier {
    kLeftoverLetter,
    kObjectMarker,
    kBrokenVowelPair,
    kVowelPair,
  };
  struct Probe {
    Tier tier;
    std::string edited;
    bool needs_history;
    Edit edit;
  };
  std::vector<Probe> probes;
  Tier tier = kLeftoverLetter;
  auto add = [&](std::string edited, Edit edit, bool needs_history = false) {
    probes.push_back({tier, std::move(edited), needs_history, edit});
  };
  const auto adjacent_vowels = [&](size_t offset) {
    for (size_t i = 0; i < kVowels.size(); ++i) {
      if (kVowelNeighbours[i].find(raw[offset]) != absl::string_view::npos) {
        add(std::string(raw).replace(offset, 1, 1, kVowels[i]),
            Edit::kSubstitution);
      }
    }
  };
  const auto transpose = [&](size_t offset) {
    std::string edited = raw;
    std::swap(edited[offset], edited[offset + 1]);
    add(std::move(edited), Edit::kTransposition);
  };
  // Kana offsets where the displayed conversion starts a new segment. A
  // vowel that starts a segment of its own often split a misspelled word.
  std::vector<size_t> boundaries;
  {
    size_t offset = 0;
    for (const auto& segment : original.conversion_segments()) {
      boundaries.push_back(offset);
      offset += segment.key().size();
    }
  }
  std::optional<size_t> following_transposition;
  std::vector<size_t> vowel_pairs;
  size_t pos = 0;
  size_t kana_pos = 0;
  for (const auto& [keys, kana] : chunks) {
    if (IsLeftoverLetter(kana)) {
      tier = kLeftoverLetter;
      // Either side of a leftover consonant may be the actual mistake. In
      // "arigatpu", for example, p is a valid start of "pu" but stands for o.
      adjacent_vowels(pos);
      if (pos + 1 < raw.size()) {
        adjacent_vowels(pos + 1);
        transpose(pos);
      }
      if (pos > 0) transpose(pos - 1);
      if (stranded_consonant && pos + 3 < raw.size() &&
          kVowels.find(raw[pos + 1]) == kVowels.npos &&
          kVowels.find(raw[pos + 2]) != kVowels.npos &&
          kVowels.find(raw[pos + 3]) != kVowels.npos) {
        following_transposition = pos + 1;
      }
      for (char vowel : kVowels) {
        add(std::string(raw).insert(pos + 1, 1, vowel), Edit::kInsertion);
      }
      add(std::string(raw).erase(pos, 1), Edit::kDeletion);
    }
    // Adjacent vowel keys can be swapped or substituted even when the result
    // is all kana ("kudasi|a", "kenshi|u"). Keep intact dictionary words.
    if (original.conversion_segments_size() > 1 && keys.size() == 1 &&
        pos > 0 && kVowels.find(raw[pos]) != kVowels.npos &&
        kVowels.find(raw[pos - 1]) != kVowels.npos &&
        raw[pos - 1] != raw[pos]) {
      tier = std::binary_search(boundaries.begin(), boundaries.end(), kana_pos)
                 ? kBrokenVowelPair
                 : kVowelPair;
      transpose(pos - 1);
      adjacent_vowels(pos - 1);
    }
    // A dropped syllabic n before the object marker can leave a valid noun
    // ("かくにを"). Require prior use of the proposed phrase in this case.
    if (keys == "wo" && pos >= 2 && raw[pos - 1] != 'n') {
      tier = kObjectMarker;
      add(std::string(raw).insert(pos, 1, 'n'), Edit::kInsertion, true);
    }
    pos += keys.size();
    kana_pos += kana.size();
  }
  // In CCVV the transposition can begin one key after the stranded
  // consonant (sukerkou -> sukeroku).
  if (following_transposition) {
    tier = kLeftoverLetter;
    transpose(*following_transposition);
  }

  std::stable_sort(
      probes.begin(), probes.end(),
      [](const Probe& a, const Probe& b) { return a.tier < b.tier; });
  constexpr size_t kMaxProbes = 12;
  std::vector<ReadingAlternative> readings;
  for (auto& probe : probes) {
    if (readings.size() >= kMaxProbes) break;
    std::string kana = japanese::RomanjiToHiragana(probe.edited);
    // A single edit outside a learned span leaves either the entire prefix
    // through the span or the entire suffix starting at the span unchanged.
    const bool touches_learned =
        std::any_of(learned.begin(), learned.end(), [&](const auto& span) {
          return !kana.starts_with(request.key().substr(
                     0, span.byte_offset + span.byte_length)) &&
                 !kana.ends_with(request.key().substr(span.byte_offset));
        });
    if (touches_learned || kana == request.key() ||
        Util::GetScriptType(kana) != Util::HIRAGANA ||
        std::any_of(readings.begin(), readings.end(),
                    [&](const auto& item) { return item.reading == kana; })) {
      continue;
    }
    readings.push_back({std::move(kana), probe.needs_history, probe.edit});
  }
  return readings;
}

// The immutable converter gives a character that is in no dictionary this
// cost of its own (kMaxCost in immutable_converter.cc).
constexpr int kUnknownCharacterCost = 32767;

// Byte spans of the literal reading that the top conversion in `segments`
// reads as known words: one span for each segment, unless the segment holds
// a letter or a character that is in no dictionary.
std::vector<std::pair<size_t, size_t>> KnownWordSpans(
    const Segments& segments) {
  std::vector<std::pair<size_t, size_t>> spans;
  size_t offset = 0;
  for (const auto& segment : segments.conversion_segments()) {
    const size_t end = offset + segment.key().size();
    if (segment.candidates_size() > 0 &&
        segment.candidate(0).wcost < kUnknownCharacterCost &&
        Util::GetScriptType(segment.key()) == Util::HIRAGANA) {
      spans.emplace_back(offset, end);
    }
    offset = end;
  }
  return spans;
}

// Whether the characters where `literal` and `edited` differ lie inside one
// of `spans` of `literal`. A missing key (nothing differs in `literal`) must
// fall strictly inside the span, not at its edge.
bool EditLiesInSpan(absl::string_view literal, absl::string_view edited,
                    absl::Span<const std::pair<size_t, size_t>> spans) {
  const std::vector<std::string> a = Util::SplitStringToUtf8Chars(literal);
  const std::vector<std::string> b = Util::SplitStringToUtf8Chars(edited);
  size_t prefix = 0;
  while (prefix < a.size() && prefix < b.size() && a[prefix] == b[prefix]) {
    ++prefix;
  }
  size_t suffix = 0;
  while (suffix < a.size() - prefix && suffix < b.size() - prefix &&
         a[a.size() - 1 - suffix] == b[b.size() - 1 - suffix]) {
    ++suffix;
  }
  size_t begin = 0;
  for (size_t i = 0; i < prefix; ++i) begin += a[i].size();
  size_t end = begin;
  for (size_t i = prefix; i < a.size() - suffix; ++i) end += a[i].size();
  return std::any_of(spans.begin(), spans.end(), [&](const auto& span) {
    return begin < end ? span.first <= begin && end <= span.second
                       : span.first < begin && begin < span.second;
  });
}

// Top-path word costs include internal transitions. Add each boundary once,
// including the connection to the previously committed segment and EOS.
std::optional<int> PathCost(const Segments& segments,
                            const Connector& connector) {
  int cost = 0;
  int rid = 0;
  if (segments.history_segments_size() > 0) {
    const auto& last =
        segments.history_segment(segments.history_segments_size() - 1);
    if (last.candidates_size()) rid = last.candidate(0).rid;
  }
  for (const auto& segment : segments.conversion_segments()) {
    if (!segment.candidates_size()) return std::nullopt;
    const auto& candidate = segment.candidate(0);
    if (candidate.effective_converted_segment_count() != 1 ||
        candidate.attributes &
            (Attribute::USER_DICTIONARY | Attribute::NO_MODIFICATION) ||
        candidate.ranking_constraints & RankingConstraint::NO_TOP) {
      return std::nullopt;
    }
    cost += connector.GetTransitionCost(rid, candidate.lid) + candidate.wcost;
    rid = candidate.rid;
  }
  return cost + connector.GetTransitionCost(rid, 0);
}

}  // namespace

std::vector<RomajiCorrection> FindRomajiTypingCorrections(
    const ConversionRequest& request, const Segments& original,
    const ImmutableConverterInterface& converter, const Connector& connector,
    const prediction::UserHistoryStorage& history,
    absl::Span<const prediction::UserHistoryStorage::CorrectionSpan> learned,
    absl::Span<const size_t> applied) {
  if (request.composer().GetInputMode() != transliteration::HIRAGANA ||
      !request.config().custom_roman_table().empty() ||
      !request.config().roman_table_preset_id().empty() ||
      request.composer().GetLength() > 48)
    return {};
  if (original.conversion_segments_size() == 1 &&
      !Util::ContainsScriptType(request.key(), Util::ALPHABET) &&
      request.key().find("を") == absl::string_view::npos) {
    return {};
  }
  const bool stranded_consonant =
      learned.empty() && HasStrandedConsonant(request.key(), original);
  const auto readings =
      GetReadingAlternatives(request, original, stranded_consonant, learned);
  if (readings.empty()) return {};
  // The displayed top path may contain a user word or a fixed candidate.
  if (!PathCost(original, connector)) return {};

  ConversionOptions options = request.options();
  options.max_conversion_candidates_size = 1;
  Segments probe;
  for (const Segment& previous : original.history_segments()) {
    *probe.add_segment() = previous;
  }
  // Rewriters and history can move a costlier candidate to the top of the
  // displayed conversion. Score the literal input on the same plain lattice
  // as every edited reading, so the comparison only measures the edit.
  const auto convert = [&](absl::string_view reading) -> std::optional<int> {
    probe.InitForConvert(reading);
    if (!converter.Convert(options, &probe)) return std::nullopt;
    return PathCost(probe, connector);
  };
  const auto top_value = [](const Segments& segments, size_t count) {
    std::string value;
    for (size_t i = 0; i < count; ++i) {
      value += segments.conversion_segment(i).candidate(0).value;
    }
    return value;
  };
  const absl::string_view key = request.key();
  // Replaces each applied learned span with its corrected reading. An edit
  // outside a span keeps either everything through the span or everything
  // from the span on, so the span is found from that unchanged side.
  const auto apply_learned = [&](absl::string_view reading) {
    std::string result(reading);
    std::vector<size_t> order(applied.begin(), applied.end());
    // Later spans first, so that earlier offsets stay valid.
    std::sort(order.begin(), order.end(), std::greater<>());
    for (const size_t index : order) {
      const auto& span = learned[index];
      const size_t end = span.byte_offset + span.byte_length;
      const size_t begin =
          reading.starts_with(key.substr(0, end))
              ? span.byte_offset
              : reading.size() - (key.size() - span.byte_offset);
      result.replace(begin, span.byte_length, span.match.key);
    }
    return result;
  };
  const std::string literal_reading = apply_learned(key);
  const auto literal_cost = convert(literal_reading);
  if (!literal_cost) return {};
  const std::string literal_value =
      top_value(probe, probe.conversion_segments_size());
  // Typed keys that already form a word are what the user meant more often
  // than not: えらい is not a mistyped えりあ.
  const auto known_words = KnownWordSpans(probe);
  const std::string original_value =
      top_value(original, original.conversion_segments_size());

  const auto history_bonus = [&](absl::string_view reading,
                                 absl::string_view value) {
    const auto entry = history.Lookup(reading, value);
    return !entry || entry->removed()
               ? 0
               : 1200 *
                     static_cast<int>(std::min(entry->suggestion_freq(), 3u));
  };
  // Learned use of either spelling of the literal input protects it.
  const int literal_score =
      *literal_cost - std::max(history_bonus(key, original_value),
                               history_bonus(key, literal_value));

  // Byte offsets where the displayed conversion ends a segment.
  std::vector<size_t> original_ends;
  for (const auto& segment : original.conversion_segments()) {
    original_ends.push_back((original_ends.empty() ? 0 : original_ends.back()) +
                            segment.key().size());
  }
  struct ScoredCorrection {
    int cost;
    bool is_content_word;
    RomajiCorrection correction;
  };
  std::vector<ScoredCorrection> scored;
  for (const auto& alternative : readings) {
    const std::string reading = apply_learned(alternative.reading);
    const bool needs_history = alternative.needs_history;
    const Edit edit = alternative.edit;
    const auto cost = convert(reading);
    if (!cost) continue;
    const std::string value =
        top_value(probe, probe.conversion_segments_size());
    const int bonus = history_bonus(reading, value);
    // Unless the user has typed the corrected phrase before.
    if (bonus == 0 && EditLiesInSpan(literal_reading, reading, known_words)) {
      continue;
    }
    if ((needs_history && bonus == 0) || value == original_value ||
        value == literal_value ||
        *cost - bonus >= literal_score - EditPenalty(edit))
      continue;

    // Cover the leading segments up to the first segment end after the edit
    // that both conversions share. Later segments keep their own choices.
    size_t prefix = 0;
    while (prefix < key.size() && prefix < reading.size() &&
           key[prefix] == reading[prefix]) {
      ++prefix;
    }
    size_t suffix = 0;
    while (suffix < key.size() - prefix && suffix < reading.size() - prefix &&
           key[key.size() - 1 - suffix] ==
               reading[reading.size() - 1 - suffix]) {
      ++suffix;
    }
    const size_t diff_end = key.size() - suffix;
    // Maps an offset after the edit in `key` to the same place in `reading`.
    const auto in_reading = [&](size_t end) {
      return end + reading.size() - key.size();
    };
    size_t count = original.conversion_segments_size();
    size_t probe_count = probe.conversion_segments_size();
    for (size_t i = 0; i < original_ends.size(); ++i) {
      const size_t end = original_ends[i];
      // The span must contain the changed keys of both readings, and some
      // corrected reading: a deleted key joins the next segment instead.
      if (end < diff_end || in_reading(end) == 0 ||
          (end <= prefix && in_reading(end) <= prefix))
        continue;
      const size_t probe_end = in_reading(end);
      size_t probe_offset = 0;
      size_t j = 0;
      for (; j < probe.conversion_segments_size() && probe_offset < probe_end;
           ++j) {
        probe_offset += probe.conversion_segment(j).key().size();
      }
      if (probe_offset == probe_end) {
        count = i + 1;
        probe_count = j;
        break;
      }
    }
    const size_t source_size = original_ends[count - 1];
    RomajiCorrection correction{std::string(key.substr(0, source_size)),
                                reading.substr(0, in_reading(source_size)),
                                top_value(probe, probe_count), count};
    if (correction.value == top_value(original, count) ||
        history.IsTypingCorrectionDeleted(correction.source, correction.reading,
                                          correction.value))
      continue;
    // An extra suggestion must repair the content of one segment. Merely
    // dropping a letter between intact words, or attaching a new particle to
    // an intact word (クラスwです -> クラスをです), is weak evidence.
    const bool is_content_word =
        probe_count == 1 &&
        probe.conversion_segment(0).candidate(0).content_key ==
            correction.reading;
    scored.push_back({*cost - bonus + EditPenalty(edit), is_content_word,
                      std::move(correction)});
  }
  std::stable_sort(
      scored.begin(), scored.end(),
      [](const auto& a, const auto& b) { return a.cost < b.cost; });
  std::vector<RomajiCorrection> choices;
  for (auto& item : scored) {
    if (!choices.empty() &&
        (!item.is_content_word ||
         (choices.front().value == item.correction.value &&
          choices.front().segment_count == item.correction.segment_count)))
      continue;
    choices.push_back(std::move(item.correction));
    if (!stranded_consonant || choices.size() == 2) break;
  }
  return choices;
}
}  // namespace mozc::converter
