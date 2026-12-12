// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/live_conversion_presentation.h"

#include <cstddef>
#include <optional>
#include <string>
#include <vector>

#include "absl/strings/match.h"
#include "absl/strings/string_view.h"
#include "base/util.h"
#include "protocol/commands.pb.h"

namespace mozc::session::live_conversion {
namespace {

// The last romaji chunk may have turned into kana. Keep only spans that
// still agree with both the old display and the current composition.
Presentation CommonPrefix(const Presentation& visible, absl::string_view key,
                          absl::string_view raw_preedit,
                          const std::vector<StableSpan>& spans) {
  RemainingText old{visible.key, visible.raw_preedit, visible.value};
  RemainingText current{key, raw_preedit, visible.value};
  Presentation prefix;
  for (const StableSpan& span : spans) {
    if (!old.Consume(span.key, span.raw_preedit, span.value) ||
        !current.Consume(span.key, span.raw_preedit, span.value)) {
      break;
    }
    prefix.key.append(span.key);
    prefix.raw_preedit.append(span.raw_preedit);
    prefix.value.append(span.value);
    *prefix.preedit_output.add_segment() = span.preedit_segment;
    prefix.stable_spans.push_back(span);
  }
  prefix.preedit_output.set_cursor(Util::CharsLen(prefix.value));
  return prefix;
}

}  // namespace

bool RemainingText::Consume(absl::string_view reading, absl::string_view raw,
                            absl::string_view shown) {
  if (reading.empty() || raw.empty() || shown.empty() ||
      !absl::StartsWith(key, reading) || !absl::StartsWith(raw_preedit, raw) ||
      !absl::StartsWith(value, shown)) {
    return false;
  }
  key.remove_prefix(reading.size());
  raw_preedit.remove_prefix(raw.size());
  value.remove_prefix(shown.size());
  return true;
}

bool ConversionView::IsComplete() const {
  return !key.empty() && !raw_preedit.empty() && !value.empty() &&
         preedit_output.segment_size() > 0;
}

bool ConversionView::MatchesReading(
    absl::string_view current_key, absl::string_view current_raw_preedit) const {
  return absl::StartsWith(current_key, key) &&
         absl::StartsWith(current_raw_preedit, raw_preedit);
}

std::vector<StableSpan> MergeStableSpans(
    ConversionView live, absl::string_view visible_value,
    const std::vector<StableSpan>& previous) {
  std::vector<StableSpan> spans;
  if (live.preedit_output.segment_size() == 0 || visible_value.empty()) {
    return spans;
  }

  RemainingText rest{live.key, live.raw_preedit, visible_value};
  for (const StableSpan& span : previous) {
    if (span.preedit_segment.key() != span.raw_preedit ||
        span.preedit_segment.value() != span.value ||
        !rest.Consume(span.key, span.raw_preedit, span.value)) {
      break;
    }
    spans.push_back(span);
  }

  // A later conversion can group already visible spans into larger segments.
  // Skip exactly the retained reading. A segment crossing its boundary must
  // neither replace the old spans nor contribute part of a new one.
  absl::string_view skip = live.raw_preedit.substr(
      0, live.raw_preedit.size() - rest.raw_preedit.size());
  const auto kept_key = live.key.substr(0, live.key.size() - rest.key.size());
  if (Util::CharsLen(skip) != Util::CharsLen(kept_key)) {
    return spans;
  }
  size_t remaining_chars = Util::CharsLen(rest.key);
  for (const auto& segment : live.preedit_output.segment()) {
    if (segment.key().empty()) {
      break;
    }
    if (!skip.empty()) {
      if (!absl::StartsWith(skip, segment.key())) {
        break;
      }
      skip.remove_prefix(segment.key().size());
      continue;
    }
    // Segment keys are raw preedit text. Map by character count, not bytes.
    const size_t chars = Util::CharsLen(segment.key());
    if (chars > remaining_chars) {
      break;
    }
    const auto key = Util::Utf8SubString(rest.key, 0, chars);
    if (!rest.Consume(key, segment.key(), segment.value())) {
      break;
    }
    spans.push_back({std::string(key), segment.key(), segment.value(), segment});
    remaining_chars -= chars;
  }
  return spans;
}

Presentation CaptureConversion(ConversionView live) {
  return {std::string(live.key), std::string(live.raw_preedit),
          std::string(live.value), live.preedit_output,
          MergeStableSpans(live, live.value, {})};
}

PendingPrefix ResolvePendingPrefix(
    absl::string_view key, absl::string_view raw_preedit, ConversionView live,
    const std::optional<Presentation>& visible, Presentation* retained) {
  if (retained != nullptr) {
    *retained = {};
  }
  const Presentation* selected = nullptr;
  Presentation partial;
  if (visible.has_value()) {
    if (visible->view().MatchesReading(key, raw_preedit)) {
      selected = &*visible;
    } else {
      partial = CommonPrefix(*visible, key, raw_preedit, visible->stable_spans);
      // Only rediscover boundaries from the converter when no previously
      // proven span survives. Never extend a surviving span this way.
      if (partial.stable_spans.empty()) {
        partial = CommonPrefix(*visible, key, raw_preedit,
                               MergeStableSpans(live, visible->value, {}));
      }
      if (!partial.stable_spans.empty()) {
        selected = &partial;
      }
    }
  }

  PendingPrefix prefix;
  const ConversionView source = selected != nullptr ? selected->view() : live;
  if (!source.IsComplete()) {
    return prefix;
  }
  if (!source.MatchesReading(key, raw_preedit)) {
    prefix.action = PendingPrefix::Action::kReconvert;
    return prefix;
  }
  prefix.action = PendingPrefix::Action::kExtend;
  prefix.key_bytes = source.key.size();
  prefix.raw_bytes = source.raw_preedit.size();
  prefix.preedit.mutable_segment()->CopyFrom(source.preedit_output.segment());
  prefix.preedit.set_cursor(Util::CharsLen(source.value));
  if (retained != nullptr) {
    *retained = selected != nullptr ? *selected : CaptureConversion(live);
  }
  return prefix;
}

}  // namespace mozc::session::live_conversion
