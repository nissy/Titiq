// Copyright 2026, Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "converter/romaji_typing_correction.h"

#include <algorithm>
#include <cstddef>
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

struct ReadingAlternative {
  std::string reading;
  bool needs_history;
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
  std::vector<ReadingAlternative> readings;
  auto add = [&](const std::string& edited, bool needs_history = false) {
    constexpr size_t kMaxProbes = 12;
    if (readings.size() >= kMaxProbes) return;
    std::string kana = japanese::RomanjiToHiragana(edited);
    // A single edit outside a learned span leaves either the entire prefix
    // through the span or the entire suffix starting at the span unchanged.
    for (const auto& span : learned) {
      if (!kana.starts_with(
              request.key().substr(0, span.byte_offset + span.byte_length)) &&
          !kana.ends_with(request.key().substr(span.byte_offset)))
        return;
    }
    if (kana != request.key() && Util::GetScriptType(kana) == Util::HIRAGANA &&
        std::none_of(readings.begin(), readings.end(),
                     [&](const auto& item) { return item.reading == kana; })) {
      readings.push_back({std::move(kana), needs_history});
    }
  };
  const auto adjacent_vowels = [&](size_t offset) {
    for (size_t i = 0; i < kVowels.size(); ++i) {
      if (kVowelNeighbours[i].find(raw[offset]) != absl::string_view::npos) {
        add(std::string(raw).replace(offset, 1, 1, kVowels[i]));
      }
    }
  };
  const auto transpose = [&](size_t offset) {
    std::string edited = raw;
    std::swap(edited[offset], edited[offset + 1]);
    add(edited);
  };
  std::optional<size_t> following_transposition;
  size_t pos = 0;
  for (const auto& [keys, kana] : chunks) {
    if (kana.size() == 1 && kana[0] >= 'a' && kana[0] <= 'z') {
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
        add(std::string(raw).insert(pos + 1, 1, vowel));
      }
      add(std::string(raw).erase(pos, 1));
    }
    // Adjacent vowel keys can be swapped or substituted even when the result
    // is all kana ("kudasi|a", "kenshi|u"). Keep intact dictionary words.
    if (original.conversion_segments_size() > 1 && keys.size() == 1 &&
        pos > 0 && kVowels.find(raw[pos]) != kana.npos &&
        kVowels.find(raw[pos - 1]) != kana.npos && raw[pos - 1] != raw[pos]) {
      transpose(pos - 1);
      adjacent_vowels(pos - 1);
    }
    // A dropped syllabic n before the object marker can leave a valid noun
    // ("かくにを"). Require prior use of the proposed phrase in this case.
    if (keys == "wo" && pos >= 2 && raw[pos - 1] != 'n') {
      add(std::string(raw).insert(pos, 1, 'n'), true);
    }
    pos += keys.size();
  }
  // In CCVV the transposition can begin one key after the stranded
  // consonant (sukerkou -> sukeroku). Keep the existing probe budget.
  if (following_transposition) transpose(*following_transposition);
  return readings;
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
    absl::Span<const prediction::UserHistoryStorage::CorrectionSpan> learned) {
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
  const auto original_cost = PathCost(original, connector);
  if (!original_cost) return {};

  // Require the improvement in language cost to pay for a keystroke error.
  constexpr int kEditPenalty = 1000;
  const auto history_bonus = [&](absl::string_view reading,
                                 absl::string_view value) {
    const auto entry = history.Lookup(reading, value);
    return !entry || entry->removed()
               ? 0
               : 1200 *
                     static_cast<int>(std::min(entry->suggestion_freq(), 3u));
  };
  std::string original_value;
  for (const auto& segment : original.conversion_segments()) {
    original_value.append(segment.candidate(0).value);
  }
  const int cost_limit = *original_cost -
                         history_bonus(request.key(), original_value) -
                         kEditPenalty;
  struct ScoredCorrection {
    int cost;
    bool is_content_word;
    RomajiCorrection correction;
  };
  std::vector<ScoredCorrection> scored;
  ConversionOptions options = request.options();
  options.max_conversion_candidates_size = 1;
  Segments probe;
  for (const Segment& previous : original.history_segments()) {
    *probe.add_segment() = previous;
  }
  for (const auto& [reading, needs_history] : readings) {
    probe.InitForConvert(reading);
    if (!converter.Convert(options, &probe)) continue;
    const auto cost = PathCost(probe, connector);
    if (!cost) continue;
    std::string value;
    for (const auto& segment : probe.conversion_segments()) {
      value += segment.candidate(0).value;
    }
    const int bonus = history_bonus(reading, value);
    if ((needs_history && bonus == 0) || value == original_value ||
        *cost - bonus >= cost_limit)
      continue;
    // An extra suggestion must repair the content of one segment. Merely
    // dropping a letter between intact words, or attaching a new particle to
    // an intact word (クラスwです -> クラスをです), is weak evidence.
    const bool is_content_word =
        probe.conversion_segments_size() == 1 &&
        probe.conversion_segment(0).candidate(0).content_key == reading;
    scored.push_back(
        {*cost - bonus, is_content_word, {reading, std::move(value)}});
  }
  std::stable_sort(
      scored.begin(), scored.end(),
      [](const auto& a, const auto& b) { return a.cost < b.cost; });
  std::vector<RomajiCorrection> choices;
  for (auto& item : scored) {
    if (!choices.empty() && (!item.is_content_word ||
                             choices.front().value == item.correction.value))
      continue;
    choices.push_back(std::move(item.correction));
    if (!stranded_consonant || choices.size() == 2) break;
  }
  return choices;
}
}  // namespace mozc::converter
