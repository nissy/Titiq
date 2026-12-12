// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_SESSION_LIVE_CONVERSION_PRESENTATION_H_
#define MOZC_SESSION_LIVE_CONVERSION_PRESENTATION_H_

#include <cstddef>
#include <optional>
#include <string>
#include <vector>

#include "absl/strings/string_view.h"
#include "protocol/commands.pb.h"

namespace mozc::session::live_conversion {

// Walk the query, raw preedit and visible text together, borrowing their
// storage. A mismatching or incomplete span leaves all three views unchanged.
struct RemainingText {
  absl::string_view key;
  absl::string_view raw_preedit;
  absl::string_view value;

  bool Consume(absl::string_view reading, absl::string_view raw,
               absl::string_view shown);
};

// The conversion query and the raw preedit may differ, e.g. "a" and "ａ".
// The value is what the user sees. The view borrows all four fields.
struct ConversionView {
  absl::string_view key;
  absl::string_view raw_preedit;
  absl::string_view value;
  const commands::Preedit& preedit_output;

  bool IsComplete() const;
  bool MatchesReading(absl::string_view current_key,
                      absl::string_view current_raw_preedit) const;
};

// A whole reading/value correspondence established when the text was shown.
// It can survive later resegmentation, but can never be split by text overlap.
struct StableSpan {
  std::string key;
  std::string raw_preedit;
  std::string value;
  commands::Preedit::Segment preedit_segment;
};

struct Presentation {
  std::string key;
  std::string raw_preedit;
  std::string value;
  commands::Preedit preedit_output;
  std::vector<StableSpan> stable_spans;

  ConversionView view() const {
    return {key, raw_preedit, value, preedit_output};
  }
};

// Preserve valid old spans first. Extend them only at a matching boundary in
// the latest conversion, and only as far as its text was actually shown.
std::vector<StableSpan> MergeStableSpans(
    ConversionView live, absl::string_view visible_value,
    const std::vector<StableSpan>& previous);

Presentation CaptureConversion(ConversionView live);

struct PendingPrefix {
  enum class Action {
    kCompose,    // First input. Show the raw composition.
    kExtend,     // Append the raw suffix to the returned preedit.
    kReconvert,  // A previous conversion exists but cannot be reused safely.
  };
  Action action = Action::kCompose;
  size_t key_bytes = 0;
  size_t raw_bytes = 0;
  commands::Preedit preedit;
};

// Prefer what was shown over the converter baseline. If requested, retain
// only the stable prefix, never the transient suffix about to be appended.
PendingPrefix ResolvePendingPrefix(
    absl::string_view key, absl::string_view raw_preedit, ConversionView live,
    const std::optional<Presentation>& visible, Presentation* retained = nullptr);

}  // namespace mozc::session::live_conversion

#endif  // MOZC_SESSION_LIVE_CONVERSION_PRESENTATION_H_
