#include "rewriter/kana_slot_rewriter.h"

#include <algorithm>
#include <cstddef>
#include <optional>
#include <string>
#include <vector>

#include "absl/container/flat_hash_set.h"
#include "absl/strings/string_view.h"
#include "base/strings/japanese.h"
#include "base/util.h"
#include "converter/candidate.h"
#include "converter/segments.h"
#include "protocol/commands.pb.h"
#include "request/conversion_request.h"
#include "rewriter/rewriter_interface.h"
#include "transliteration/transliteration.h"

namespace mozc {
namespace {

// The index of the first candidate of each distinct value, in order.
std::vector<size_t> DistinctStarts(const Segment& segment) {
  std::vector<size_t> starts;
  absl::flat_hash_set<absl::string_view> seen;
  for (size_t i = 0; i < segment.candidates_size(); ++i) {
    if (seen.insert(segment.candidate(i).value).second) {
      starts.push_back(i);
    }
  }
  return starts;
}

std::optional<size_t> FindValue(const Segment& segment,
                                absl::string_view value) {
  for (size_t i = 0; i < segment.candidates_size(); ++i) {
    if (segment.candidate(i).value == value) {
      return i;
    }
  }
  return std::nullopt;
}

}  // namespace

int KanaSlotRewriter::capability(const ConversionRequest& request) const {
  // Mobile promotes transliterations in its own way.
  if (request.request().mixed_conversion()) {
    return RewriterInterface::NOT_AVAILABLE;
  }
  return RewriterInterface::CONVERSION;
}

bool KanaSlotRewriter::Rewrite(const ConversionRequest& request,
                               Segments* segments) const {
  const int page_size = request.request().candidate_page_size();
  if (page_size <= 0) {
    return false;
  }
  bool modified = false;
  for (Segment& segment : segments->conversion_segments()) {
    modified |= ApplyToSegment(static_cast<size_t>(page_size), &segment);
  }
  return modified;
}

bool KanaSlotRewriter::ApplyToSegment(const size_t page_size,
                                      Segment* segment) {
  // Two places at the end of the page, and the first candidate is never
  // moved.
  if (page_size < 3) {
    return false;
  }
  const absl::string_view key = segment->key();
  if (key.empty() || !Util::IsScriptType(key, Util::HIRAGANA)) {
    return false;
  }
  const std::vector<size_t> starts = DistinctStarts(*segment);
  if (starts.size() <= page_size) {
    return false;
  }

  const std::string hiragana(key);
  const std::string katakana = japanese::HiraganaToKatakana(key);
  const auto is_kana = [&](absl::string_view value) {
    return value == hiragana || value == katakana;
  };
  absl::flat_hash_set<absl::string_view> first_page;
  for (size_t i = 0; i < page_size; ++i) {
    first_page.insert(segment->candidate(starts[i]).value);
  }

  // The kana not on the first page, hiragana first, each the candidate in
  // the list or else the transliteration.
  std::vector<converter::Candidate> placed;
  absl::flat_hash_set<size_t> taken;  // Indices of the candidates placed.
  const auto add = [&](const std::string& value,
                       const transliteration::TransliterationType type) {
    if (first_page.contains(value)) {
      return;
    }
    if (const std::optional<size_t> index = FindValue(*segment, value)) {
      placed.push_back(segment->candidate(*index));
      taken.insert(*index);
    } else if (segment->meta_candidates_size() > static_cast<size_t>(type) &&
               segment->meta_candidate(type).value == value) {
      placed.push_back(segment->meta_candidate(type));
    }
  };
  add(hiragana, transliteration::HIRAGANA);
  // "ー" alone is the same in both.
  if (katakana != hiragana) {
    add(katakana, transliteration::FULL_KATAKANA);
  }
  if (placed.empty()) {
    return false;
  }

  // They take the last places of the first page that are not the reading's
  // kana: a kana already there keeps its place.  The candidates in those
  // places go to the head of the second page, in their order.
  std::vector<size_t> freed;  // Indices into `starts`, descending.
  for (size_t i = page_size; i-- > 1 && freed.size() < placed.size();) {
    if (!is_kana(segment->candidate(starts[i]).value)) {
      freed.push_back(i);
    }
  }
  if (freed.size() < placed.size()) {
    return false;
  }
  std::reverse(freed.begin(), freed.end());

  std::vector<converter::Candidate> reordered;
  reordered.reserve(segment->candidates_size() + placed.size());
  std::vector<converter::Candidate> moved_back;
  size_t next = 0;  // In `placed` and `freed`.
  const size_t second_page = starts[page_size];
  for (size_t i = 0; i < second_page; ++i) {
    if (next < freed.size() && i == starts[freed[next]]) {
      reordered.push_back(std::move(placed[next]));
      moved_back.push_back(segment->candidate(i));
      ++next;
    } else {
      reordered.push_back(segment->candidate(i));
    }
  }
  for (converter::Candidate& candidate : moved_back) {
    reordered.push_back(std::move(candidate));
  }
  for (size_t i = second_page; i < segment->candidates_size(); ++i) {
    if (!taken.contains(i)) {
      reordered.push_back(segment->candidate(i));
    }
  }
  segment->clear_candidates();
  for (converter::Candidate& candidate : reordered) {
    *segment->push_back_candidate() = std::move(candidate);
  }
  return true;
}

}  // namespace mozc
