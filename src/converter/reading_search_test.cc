// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "converter/reading_search.h"

#include <algorithm>
#include <cstddef>
#include <memory>
#include <string>
#include <vector>

#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "base/strings/japanese.h"
#include "converter/converter.h"
#include "converter/segments.h"
#include "engine/engine.h"
#include "engine/engine_factory.h"
#include "request/options.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc::converter {
namespace {

using ::testing::Contains;
using ::testing::Field;
using ::testing::IsEmpty;

std::vector<std::string> Readings(const std::vector<ReadingEdit>& edits) {
  std::vector<std::string> readings;
  for (const ReadingEdit& edit : edits) readings.push_back(edit.reading);
  return readings;
}

TEST(EditReadingsTest, OneKeyOfAnyKind) {
  const auto readings =
      Readings(EditReadings("sityou", "しちょう", {"しちょう"}));
  EXPECT_THAT(readings, Contains("しりょう"));             // t to r
  EXPECT_THAT(readings, Contains("しよう"));               // without t
  EXPECT_THAT(readings, Contains("せいりょう").Times(0));  // two keys
  EXPECT_THAT(readings, Contains("しちょういう").Times(0));
  EXPECT_THAT(readings, Contains("しちょうあ"));  // one more at the end
  EXPECT_THAT(readings, Contains("しちょう").Times(0));
  // A voiced sound is another key away.
  EXPECT_THAT(Readings(EditReadings("todokeru", "とどける", {"とどける"})),
              Contains("とどげる"));
}

TEST(EditReadingsTest, AnNAtTheEndIsAKana) {
  EXPECT_THAT(Readings(EditReadings("zikam", "じかm", {"じか", "m"})),
              Contains("じかん"));
  EXPECT_THAT(Readings(EditReadings("sikan", "しかん", {"しかん"})),
              Contains("じかん"));
}

TEST(EditReadingsTest, LeavesNoLetter) {
  const auto edits = EditReadings("kyouhaysekida", "きょうはyせきだ",
                                  {"きょうは", "yせき", "だ"});
  ASSERT_FALSE(edits.empty());
  // Nothing with a letter left is a reading.
  for (const ReadingEdit& edit : edits) {
    EXPECT_EQ(edit.reading.find_first_of("abcdefghijklmnopqrstuvwxyz"),
              std::string::npos)
        << edit.reading;
  }
}

TEST(EditReadingsTest, SegmentsTakeTurnsShortestFirst) {
  const auto edits =
      EditReadings("kaiginosityouwookuru", "かいぎのしちょうをおくる",
                   {"かいぎの", "しちょうを", "おくる"});
  ASSERT_GT(edits.size(), 6);
  for (int i = 0; i < 6; ++i) {
    EXPECT_EQ(edits[i].segment, (std::vector<size_t>{2, 0, 1})[i % 3]) << i;
  }
}

TEST(EditReadingsTest, OnlyKeysOfTheDefaultTable) {
  EXPECT_THAT(EditReadings("abc", "あbc", {"あbc"}), IsEmpty());
  EXPECT_THAT(EditReadings("Kyouto", "Kyおうと", {"Kyおうと"}), IsEmpty());
  // The keys mean something else in the user's table.
  EXPECT_THAT(EditReadings("kaigi", "かいき", {"かいき"}), IsEmpty());
  EXPECT_THAT(EditReadings(std::string(49, 'a'), std::string(), {""}),
              IsEmpty());
}

class ReadingSearchTest : public testing::TestWithTempUserProfile {
 protected:
  void SetUp() override {
    engine_ = EngineFactory::Create().value();
    converter_ = static_cast<const Converter*>(engine_->GetConverter().get());
  }

  Segments Shown(absl::string_view key) {
    Segments shown;
    shown.InitForConvert(key);
    EXPECT_TRUE(converter_->immutable_converter().Convert({}, &shown));
    return shown;
  }

  std::vector<ReadingCorrection> Search(absl::string_view raw) {
    const Segments shown = Shown(japanese::RomanjiToHiragana(raw));
    ReadingSearch search(raw, shown, {}, converter_->immutable_converter(),
                         converter_->modules().GetConnector());
    steps_ = 0;
    while (search.Step()) {
      EXPECT_THAT(search.Take(), IsEmpty());
      ++steps_;
    }
    EXPECT_FALSE(search.Step());
    return search.Take();
  }

  std::unique_ptr<Engine> engine_;
  const Converter* converter_ = nullptr;
  size_t steps_ = 0;
};

TEST_F(ReadingSearchTest, FindsTheReadingMeant) {
  for (const auto& [raw, reading] :
       std::vector<std::pair<absl::string_view, absl::string_view>>{
           {"kaiginosityouwookuru", "かいぎのしりょうをおくる"},
           {"syukudaiwowasrueta", "しゅくだいをわすれた"},
           // The reading changes in more than one segment.
           {"siryyouwookuru", "しりょうをおくる"}}) {
    const auto found = Search(raw);
    EXPECT_THAT(found, Contains(Field(&ReadingCorrection::reading, reading)))
        << raw;
    EXPECT_LE(found.size(), ReadingSearch::kMaxWholeReadings);
    EXPECT_TRUE(std::is_sorted(
        found.begin(), found.end(),
        [](const auto& a, const auto& b) { return a.cost < b.cost; }));
  }
}

TEST_F(ReadingSearchTest, ReplacesTheFewestSegments) {
  const std::string raw = "siryyouwookuru";
  const Segments shown = Shown(japanese::RomanjiToHiragana(raw));
  bool found = false;
  for (const ReadingCorrection& item : Search(raw)) {
    std::string before, source, after;
    for (size_t i = 0; i < shown.conversion_segments_size(); ++i) {
      absl::StrAppend(i < item.segment                        ? &before
                      : i < item.segment + item.segment_count ? &source
                                                              : &after,
                      shown.conversion_segment(i).key());
    }
    EXPECT_EQ(source, item.source);
    EXPECT_EQ(absl::StrCat(before, item.corrected_reading, after),
              item.reading);
    EXPECT_NE(item.value.find(item.corrected_value), std::string::npos);
    if (item.reading == "しりょうをおくる") {
      found = true;
      EXPECT_EQ(item.source, "しrっようを");
      EXPECT_EQ(item.corrected_reading, "しりょうを");
      EXPECT_EQ(item.corrected_value, "資料を");
    }
  }
  EXPECT_TRUE(found);
  // What is before it stays out of it.
  const auto later = Search("syukudaiwowasrueta");
  const auto it = std::find_if(later.begin(), later.end(), [](const auto& a) {
    return a.reading == "しゅくだいをわすれた";
  });
  ASSERT_NE(it, later.end());
  EXPECT_EQ(it->corrected_reading, "わすれた");
  EXPECT_EQ(it->segment, 1);
}

TEST_F(ReadingSearchTest, NothingToSearch) {
  EXPECT_THAT(Search("ai"), IsEmpty());
  EXPECT_EQ(steps_, 0);
  Segments empty;
  ReadingSearch search("kaigi", empty, {}, converter_->immutable_converter(),
                       converter_->modules().GetConnector());
  EXPECT_FALSE(search.Step());
}

}  // namespace
}  // namespace mozc::converter
