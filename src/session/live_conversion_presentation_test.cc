// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "session/live_conversion_presentation.h"

#include <initializer_list>
#include <optional>
#include <string>
#include <utility>

#include "base/util.h"
#include "protocol/commands.pb.h"
#include "testing/gunit.h"

namespace mozc::session::live_conversion {
namespace {

using Action = PendingPrefix::Action;
using Segment = commands::Preedit::Segment;

Presentation Shown(
    std::initializer_list<std::pair<std::string, std::string>> segments) {
  Presentation result;
  for (const auto& [raw, value] : segments) {
    result.key.append(raw);
    result.raw_preedit.append(raw);
    result.value.append(value);
    auto* segment = result.preedit_output.add_segment();
    segment->set_key(raw);
    segment->set_value(value);
    segment->set_value_length(Util::CharsLen(value));
    segment->set_annotation(Segment::UNDERLINE);
  }
  result.preedit_output.set_cursor(Util::CharsLen(result.value));
  return result;
}

TEST(LiveConversionPresentationTest, ConsumeOnlyWholeMatchingSpans) {
  RemainingText rest{"きょうh", "きょうｈ", "今日ｈ"};
  EXPECT_FALSE(rest.Consume("きょう", "きょう", "京夜"));
  EXPECT_TRUE(rest.Consume("きょう", "きょう", "今日"));
  EXPECT_FALSE(rest.Consume("h", "h", "ｈ"));
  EXPECT_FALSE(rest.Consume("ｈ", "ｈ", "ｈ"));
  EXPECT_FALSE(rest.Consume("", "", ""));
  EXPECT_TRUE(rest.Consume("h", "ｈ", "ｈ"));
  EXPECT_TRUE(rest.key.empty());
  EXPECT_TRUE(rest.raw_preedit.empty());
  EXPECT_TRUE(rest.value.empty());
}

TEST(LiveConversionPresentationTest, BothReadingsMustMatchTheBaseline) {
  const Presentation empty;
  Presentation live = Shown({{"Ａ", "Ａ"}, {"きょう", "今日"}});
  live.key = "Aきょう";
  const struct {
    const Presentation& baseline;
    const char* key;
    const char* raw;
    Action expected;
  } cases[] = {
      {empty, "a", "ａ", Action::kCompose},
      {live, "Aきょう", "Ａきょう", Action::kExtend},
      {live, "Aきょうは", "Ａきょうは", Action::kExtend},
      {live, "Bきょうは", "Ａきょうは", Action::kReconvert},
      {live, "Aきょうは", "Ｂきょうは", Action::kReconvert},
      {live, "Aきょ", "Ａきょ", Action::kReconvert},
  };
  for (const auto& test : cases) {
    SCOPED_TRACE(test.key);
    SCOPED_TRACE(test.raw);
    Presentation retained = live;
    const auto prefix = ResolvePendingPrefix(
        test.key, test.raw, test.baseline.view(), std::nullopt, &retained);
    ASSERT_EQ(prefix.action, test.expected);
    if (test.expected != Action::kExtend) {
      EXPECT_TRUE(retained.key.empty());
      EXPECT_EQ(prefix.preedit.segment_size(), 0);
      continue;
    }
    EXPECT_EQ(prefix.key_bytes, live.key.size());
    EXPECT_EQ(prefix.raw_bytes, live.raw_preedit.size());
    EXPECT_EQ(prefix.preedit.cursor(), 3);
    ASSERT_EQ(retained.stable_spans.size(), 2);
    EXPECT_EQ(retained.stable_spans[0].key, "A");
    EXPECT_EQ(retained.stable_spans[0].raw_preedit, "Ａ");
    EXPECT_EQ(retained.stable_spans[1].key, "きょう");
  }
}

TEST(LiveConversionPresentationTest, VisibleTextAndAnnotationsWin) {
  const auto live = Shown({{"きょう", "今日"}});
  auto visible = Shown({{"きょう", "きょう"}});
  auto* segment = visible.preedit_output.mutable_segment(0);
  segment->set_annotation(Segment::HIGHLIGHT);
  segment->set_corrected_reading("きよう");
  visible.preedit_output.set_highlighted_position(0);
  Presentation retained;
  const auto prefix =
      ResolvePendingPrefix("きょうは", "きょうは", live.view(), visible, &retained);
  ASSERT_EQ(prefix.action, Action::kExtend);
  ASSERT_EQ(prefix.preedit.segment_size(), 1);
  EXPECT_EQ(prefix.preedit.segment(0).value(), "きょう");
  EXPECT_EQ(prefix.preedit.segment(0).annotation(), Segment::HIGHLIGHT);
  EXPECT_EQ(prefix.preedit.segment(0).corrected_reading(), "きよう");
  EXPECT_EQ(prefix.preedit.cursor(), 3);
  EXPECT_FALSE(prefix.preedit.has_highlighted_position());
  EXPECT_TRUE(retained.preedit_output.has_highlighted_position());
  EXPECT_EQ(retained.value, "きょう");
  EXPECT_TRUE(retained.stable_spans.empty());
}

TEST(LiveConversionPresentationTest, PreserveProvenSpansBeforeRediscovery) {
  const auto live = Shown({{"きょう", "今日"}, {"は", "は"}, {"ｓ", "ｓ"}});
  auto visible = Shown({{"きょうはｓ", "今日はｓ"}});
  visible.stable_spans = MergeStableSpans(live.view(), "今日", {});
  ASSERT_EQ(visible.stable_spans.size(), 1);
  Presentation retained;
  auto prefix = ResolvePendingPrefix("きょうはす", "きょうはす", live.view(),
                                     visible, &retained);
  ASSERT_EQ(prefix.action, Action::kExtend);
  EXPECT_EQ(retained.value, "今日");
  EXPECT_EQ(prefix.preedit.cursor(), 2);
  EXPECT_EQ(retained.stable_spans.size(), 1);

  // Only a display with no surviving proven boundary may rediscover both
  // converter segments. Never carry the rewritten "ｓ" into the next edit.
  visible.stable_spans.clear();
  prefix = ResolvePendingPrefix("きょうはす", "きょうはす", live.view(),
                                visible, &retained);
  ASSERT_EQ(prefix.action, Action::kExtend);
  EXPECT_EQ(retained.value, "今日は");
  EXPECT_EQ(retained.key, "きょうは");
  EXPECT_EQ(prefix.preedit.cursor(), 3);
  EXPECT_EQ(retained.stable_spans.size(), 2);
}

TEST(LiveConversionPresentationTest, NeverCutAcrossAWholeSegment) {
  const auto live = Shown({{"きょうは", "今日は"}});
  const auto visible = CaptureConversion(live.view());
  const auto prefix =
      ResolvePendingPrefix("きょうも", "きょうも", live.view(), visible);
  EXPECT_EQ(prefix.action, Action::kReconvert);
}

TEST(LiveConversionPresentationTest, ExtendOnlyAtAnExactBoundary) {
  const auto old = Shown({{"きょう", "今日"}, {"は", "は"}});
  const auto spans = MergeStableSpans(old.view(), old.value, {});
  ASSERT_EQ(spans.size(), 2);
  const auto aligned = Shown({{"きょうは", "今日は"}, {"あめ", "雨"}});
  const auto merged = MergeStableSpans(aligned.view(), "今日は雨", spans);
  ASSERT_EQ(merged.size(), 3);
  EXPECT_EQ(merged[0].value, "今日");
  EXPECT_EQ(merged[1].value, "は");
  EXPECT_EQ(merged[2].value, "雨");

  const auto coarser = Shown({{"きょうはあめ", "今日は雨"}});
  const auto kept = MergeStableSpans(coarser.view(), "今日は雨", spans);
  ASSERT_EQ(kept.size(), 2);
  EXPECT_EQ(kept[1].value, "は");
  EXPECT_TRUE(MergeStableSpans(coarser.view(), "京は雨", spans).empty());
}

}  // namespace
}  // namespace mozc::session::live_conversion
