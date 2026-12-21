// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/strings/match.h"
#include "absl/strings/string_view.h"
#include "base/util.h"
#include "converter/attribute.h"
#include "converter/candidate.h"
#include "converter/converter.h"
#include "converter/immutable_converter_interface.h"
#include "converter/inner_segment.h"
#include "converter/segments.h"
#include "engine/contextual_candidate_reranker.h"
#include "request/conversion_request.h"

namespace mozc::converter {
namespace {

using Pairs = std::vector<std::pair<std::string, std::string>>;
constexpr size_t kMaxSegments = 16;

bool ValidText(absl::string_view text) {
  return !text.empty() && Util::IsValidUtf8(text) &&
         text.find_first_of("\t\r\n") == absl::string_view::npos;
}

bool CanVerify(const ConversionRequest& request, const Segment& source) {
  const Candidate& selected = source.candidate(0);
  constexpr uint32_t kUnsafeSuggestionAttributes =
      Attribute::NO_HISTORY_LEARNING | Attribute::NO_SUGGEST_LEARNING |
      Attribute::PARTIALLY_KEY_CONSUMED | Attribute::AUTO_PARTIAL_SUGGESTION |
      Attribute::TYPING_CORRECTION | Attribute::SPELLING_CORRECTION |
      Attribute::KEY_EXPANDED_IN_DICTIONARY | Attribute::COMMAND_CANDIDATE |
      Attribute::POST_CORRECTION | Attribute::NUMBER;
  constexpr size_t kMaxKeyChars = 64;
  constexpr size_t kMaxValueChars = 64;
  constexpr size_t kMaxValueBytes = 512;
  return ValidText(source.key()) && ValidText(selected.key) &&
         ValidText(selected.value) && source.key() == request.key() &&
         absl::StartsWith(selected.key, source.key()) &&
         selected.effective_converted_segment_count() == 1 &&
         (selected.attributes & kUnsafeSuggestionAttributes) == 0 &&
         Util::CharsLen(selected.key) <= kMaxKeyChars &&
         Util::CharsLen(selected.value) <= kMaxValueChars &&
         selected.value.size() <= kMaxValueBytes;
}

bool Learnable(const Candidate& candidate, absl::string_view key) {
  return candidate.key == key &&
         candidate.effective_converted_segment_count() == 1 &&
         !(candidate.attributes & Attribute::NO_HISTORY_LEARNING);
}

// Preserve the original commit for every component except legacy
// segment-history learning. A learning view retains native candidate
// metadata and the original revert_id; it is not another commit.
std::optional<Segments> BuildLearningView(
    const Segments& committed, const Segments& native, const Pairs& pairs,
    const std::vector<size_t>& selected_indices) {
  if (pairs.empty() || pairs.size() != selected_indices.size() ||
      native.conversion_segments_size() != pairs.size()) {
    return std::nullopt;
  }
  Segments learning = committed;
  learning.clear_conversion_segments();
  learning.set_resized(false);  // This is not a boundary edit.
  for (size_t i = 0; i < pairs.size(); ++i) {
    const Segment& native_seg = native.conversion_segment(i);
    const auto& [key, value] = pairs[i];
    const size_t matched = selected_indices[i];
    if (native_seg.key() != key || matched >= native_seg.candidates_size() ||
        !Learnable(native_seg.candidate(matched), key) ||
        native_seg.candidate(matched).value != value) {
      return std::nullopt;
    }
    Segment* dest = learning.add_segment();
    *dest = native_seg;
    dest->set_segment_type(Segment::FIXED_VALUE);
    dest->mutable_candidate(0)->attributes |= Attribute::BEST_CANDIDATE;
    dest->move_candidate(matched, 0);
    if (matched != 0) {
      dest->mutable_candidate(0)->attributes |= Attribute::RERANKED;
      dest->mutable_candidate(0)->attributes &= ~Attribute::BEST_CANDIDATE;
    }
  }
  return learning;
}

// Verify candidate-supplied boundaries (or strict reverse-resolved
// boundaries) against the immutable converter before learning.
std::optional<Segments> VerifyPairs(
    const ConversionRequest& request, const Segments& committed,
    const ImmutableConverterInterface& dictionary,
    const std::optional<Segments>& displayed_normal, const Pairs& pairs) {
  const Candidate& selected = committed.conversion_segment(0).candidate(0);
  if (pairs.empty() || pairs.size() > kMaxSegments) {
    return std::nullopt;
  }
  std::vector<uint8_t> key_sizes;
  std::string joined_key;
  std::string joined_value;
  key_sizes.reserve(pairs.size());
  for (const auto& [key, value] : pairs) {
    const size_t key_chars = Util::CharsLen(key);
    if (!ValidText(key) || !ValidText(value) || key_chars == 0 ||
        key_chars > std::numeric_limits<uint8_t>::max()) {
      return std::nullopt;
    }
    key_sizes.push_back(static_cast<uint8_t>(key_chars));
    joined_key.append(key);
    joined_value.append(value);
  }
  if (joined_key != selected.key || joined_value != selected.value) {
    return std::nullopt;
  }

  // Fixed-boundary conversion is read-only and keeps native candidate
  // metadata (including POS and content keys) instead of inventing it.
  Segments native;
  native.InitForConvert(selected.key);
  ConversionRequest::Options native_options = request.options();
  native_options.request_type = ConversionRequest::CONVERSION;
  native_options.enable_user_history_for_conversion = false;
  native_options.enable_verified_suggestion_segment_learning = false;
  native_options.max_conversion_candidates_size =
      std::max<int>(64, native_options.max_conversion_candidates_size);
  if (!native.Resize(0, key_sizes) ||
      !dictionary.Convert(native_options, &native) ||
      native.conversion_segments_size() != pairs.size()) {
    return std::nullopt;
  }

  // Dictionary order only proves existence. Only an unambiguous displayed
  // candidate can supply the rank used to learn a manual choice.
  if (!displayed_normal ||
      displayed_normal->conversion_segments_size() != pairs.size())
    return std::nullopt;
  std::vector<size_t> displayed_indices;
  displayed_indices.reserve(pairs.size());
  for (size_t i = 0; i < pairs.size(); ++i) {
    const auto& [key, value] = pairs[i];
    const Segment& fixed = native.conversion_segment(i);
    const Segment& visible = displayed_normal->conversion_segment(i);
    if (fixed.key() != key || visible.key() != key) return std::nullopt;
    const auto matches = [&](const Candidate& c) {
      return Learnable(c, key) && c.value == value;
    };
    size_t j = 0;
    while (j < fixed.candidates_size() && !matches(fixed.candidate(j))) ++j;
    if (j == fixed.candidates_size()) return std::nullopt;
    std::optional<size_t> matched;
    for (size_t index = 0; index < visible.candidates_size(); ++index) {
      if (!matches(visible.candidate(index))) continue;
      if (matched) return std::nullopt;
      matched = index;
    }
    if (!matched) return std::nullopt;
    displayed_indices.push_back(*matched);
  }
  return BuildLearningView(committed, *displayed_normal, pairs,
                           displayed_indices);
}

// A suggestion may lack inner boundaries even when its complete
// surface corresponds to candidates visible in ordinary conversion.
// Match the *postprocessed* normal-conversion segments, not only the
// immutable converter output. The probe never commits anything.
std::optional<Segments> MatchNormalConversion(const Segments& committed,
                                              const Segments& normal) {
  const Candidate& selected = committed.conversion_segment(0).candidate(0);
  if (normal.conversion_segments_size() <= 1 ||
      normal.conversion_segments_size() > kMaxSegments) {
    return std::nullopt;
  }
  std::string joined_key;
  for (const Segment& seg : normal.conversion_segments()) {
    if (!ValidText(seg.key()) || seg.candidates_size() == 0) {
      return std::nullopt;
    }
    joined_key.append(seg.key());
  }
  if (joined_key != selected.key) {
    return std::nullopt;
  }

  // A capped, exhaustive walk of *visible* candidate surfaces.  The
  // default conversion size is 200, so an arbitrary 64-candidate
  // threshold would reject common readings even when the second
  // candidate is the user's explicit choice.
  constexpr size_t kMaxCandidateChecks = 32768;
  constexpr size_t kMaxCandidatesPerSegment = 512;
  size_t candidate_checks = 0;
  size_t distinct_paths = 0;
  bool exhausted = false;
  std::vector<size_t> active_indices;
  std::vector<size_t> matched_indices;
  std::function<void(size_t, size_t)> find_path = [&](size_t segment_index,
                                                      size_t byte_offset) {
    if (exhausted || distinct_paths > 1) {
      return;
    }
    if (segment_index == normal.conversion_segments_size()) {
      if (byte_offset == selected.value.size()) {
        ++distinct_paths;
        if (distinct_paths == 1) {
          matched_indices = active_indices;
        }
      }
      return;
    }
    const Segment& seg = normal.conversion_segment(segment_index);
    const size_t limit =
        std::min(seg.candidates_size(), kMaxCandidatesPerSegment);
    if (seg.candidates_size() > limit) {
      exhausted = true;  // Cannot prove uniqueness by truncation.
      return;
    }
    for (size_t j = 0; j < limit; ++j) {
      if (++candidate_checks > kMaxCandidateChecks) {
        exhausted = true;
        return;
      }
      const Candidate& cand = seg.candidate(j);
      if (!Learnable(cand, seg.key()) || cand.value.empty() ||
          cand.value.size() > selected.value.size() - byte_offset ||
          selected.value.compare(byte_offset, cand.value.size(), cand.value) !=
              0) {
        continue;
      }
      bool duplicate_surface = false;
      for (size_t previous = 0; previous < j; ++previous) {
        const Candidate& earlier = seg.candidate(previous);
        if (Learnable(earlier, cand.key) && earlier.value == cand.value) {
          duplicate_surface = true;
          break;
        }
      }
      if (duplicate_surface) {
        continue;
      }
      active_indices.push_back(j);
      find_path(segment_index + 1, byte_offset + cand.value.size());
      active_indices.pop_back();
      if (exhausted || distinct_paths > 1) {
        return;
      }
    }
  };
  find_path(0, 0);
  if (exhausted || distinct_paths != 1) {
    return std::nullopt;
  }
  Pairs pairs;
  pairs.reserve(matched_indices.size());
  for (size_t i = 0; i < matched_indices.size(); ++i) {
    const Segment& seg = normal.conversion_segment(i);
    pairs.emplace_back(seg.key(), seg.candidate(matched_indices[i]).value);
  }
  // A non-top choice in the actual conversion is the same signal as
  // a direct CommitSegmentValue(..., nonzero_index).
  return BuildLearningView(committed, normal, pairs, matched_indices);
}

}  // namespace

std::optional<Segments> Converter::VerifySuggestionSegments(
    const ConversionRequest& request, const Segments& committed) const {
  const auto& source = committed.conversion_segment(0);
  if (!CanVerify(request, source)) return std::nullopt;
  const Candidate& selected = source.candidate(0);
  // Only a postprocessed *normal* conversion has a meaningful displayed
  // default rank. Dictionary-only paths can verify spelling and boundaries
  // but must never supply RERANKED/BEST_CANDIDATE provenance.
  std::optional<Segments> displayed_normal;
  // Complete normal conversion, including history prediction and rewriter
  // ordering, on an isolated Segments copy.  The composer may still hold
  // the typed prefix, so SetKey explicitly supplies the full reading.
  // Suppress pending-revert consumption while examining candidates.
  {
    ConversionRequest::Options normal_options = request.options();
    normal_options.request_type = ConversionRequest::CONVERSION;
    normal_options.enable_verified_suggestion_segment_learning = false;
    normal_options.used_in_predictor_realtime_conversion = false;
    normal_options.skip_pending_revert_for_suggestion_learning = true;
    normal_options.use_explicit_key_for_user_history_conversion = true;
    const ConversionRequest normal_request =
        ConversionRequestBuilder()
            .SetConversionRequestView(request)
            .SetOptions(normal_options)
            .SetKey(selected.key)
            .Build();
    Segments normal = committed;
    normal.clear_conversion_segments();
    normal.set_revert_id(0);
    normal.set_resized(false);
    if (StartConversion(normal_request, &normal)) {
      // EngineConverter::Convert applies this final contextual ranking
      // after Converter::StartConversion. Learning must compare against
      // the same displayed default as ordinary conversion.
      engine::ContextualCandidateReranker contextual_reranker;
      contextual_reranker.Rerank(&normal);

      if (auto matched = MatchNormalConversion(committed, normal))
        return matched;
      displayed_normal = std::move(normal);
    }
  }
  const auto verify = [&](const Pairs& pairs) {
    return VerifyPairs(request, committed, *immutable_converter_,
                       displayed_normal, pairs);
  };
  // Retain strict source-boundary verification when the visible native
  // conversion cannot uniquely explain the selected suggestion.
  Pairs original_pairs;
  for (const auto& inner : selected.inner_segments()) {
    if (original_pairs.size() >= kMaxSegments) {
      original_pairs.clear();
      break;
    }
    original_pairs.emplace_back(inner.GetKey(), inner.GetValue());
  }

  if (original_pairs.size() > 1) {
    if (auto matched = verify(original_pairs)) return matched;
  }
  // Require an exact round trip before accepting a reverse reading.
  std::vector<ExternalConversionSegment> resolved;
  if (ResolveExternalConversionSegments(request, selected.key, selected.value,
                                        &resolved) &&
      resolved.size() > 1 && resolved.size() <= kMaxSegments) {
    Pairs pairs;
    pairs.reserve(resolved.size());
    for (const auto& segment : resolved)
      pairs.emplace_back(segment.key, segment.value);
    if (auto matched = verify(pairs)) return matched;
  }
  if (original_pairs.size() == 1) return verify(original_pairs);
  return std::nullopt;
}
}  // namespace mozc::converter
