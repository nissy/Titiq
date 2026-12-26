// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "converter/reading_search.h"

#include <algorithm>
#include <cstddef>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "base/strings/japanese.h"
#include "converter/converter.h"
#include "converter/immutable_converter_interface.h"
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

TEST(EditReadingsTest, LeavesWhatWasTypedAsItIs) {
  // The capital, the digit and the word in letters are no slips.
  for (const auto& [raw, key] :
       std::vector<std::pair<absl::string_view, absl::string_view>>{
           {"3kai", "3かい"},
           {"Akai", "Aかい"},
           {"pdfwookuru", "pdfをおくる"}}) {
    const auto edits = EditReadings(raw, key, {std::string(key)});
    EXPECT_FALSE(edits.empty()) << raw;
    const absl::string_view kept =
        key.substr(0, key.find_first_not_of("3Apdf"));
    for (const ReadingEdit& edit : edits) {
      EXPECT_TRUE(edit.reading.starts_with(kept)) << edit.reading;
    }
  }
  // Typed in ASCII input.
  EXPECT_THAT(EditReadings("kaigi", "kaigi", {"kaigi"}), IsEmpty());
}

TEST(EditReadingsTest, LockedSegmentsStay) {
  for (const ReadingEdit& edit : EditReadings(
           "kaiginosityouwookuru", "かいぎのしちょうをおくる",
           {"かいぎの", "しちょうを", "おくる"}, {false, true, false})) {
    EXPECT_NE(edit.reading.find("しちょうを"), std::string::npos)
        << edit.reading;
  }
}

TEST(KeyAlignmentTest, TheWordAsTyped) {
  const auto typed = [](absl::string_view raw, absl::string_view key) {
    return KeyAlignment(raw, key).AsTyped(0, key.size());
  };
  EXPECT_EQ(typed("macwo", "まcを"), "macを");
  EXPECT_EQ(typed("arigatpu", "ありがtぷ"), "arigatpu");
  EXPECT_EQ(typed("arigatou", "ありがとう"), "");
  EXPECT_EQ(KeyAlignment("macwokau", "まcをかう").AsTyped(0, 7), "macを");
  // The letters are outside.
  EXPECT_EQ(KeyAlignment("macwokau", "まcをかう").AsTyped(7, 13), "");
  EXPECT_THAT(KeyAlignment("ka", "き").parts(), IsEmpty());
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

  std::vector<ReadingCorrection> Search(absl::string_view raw,
                                        SearchLimits limits = {}) {
    const Segments shown = Shown(japanese::RomanjiToHiragana(raw));
    ReadingSearch search(raw, shown, {}, converter_->immutable_converter(),
                         converter_->modules().GetConnector(),
                         std::move(limits));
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

// Keeps what it was asked to convert.
class RecordingConverter final : public ImmutableConverterInterface {
 public:
  explicit RecordingConverter(const ImmutableConverterInterface& converter)
      : converter_(converter) {}
  bool Convert(const ConversionOptions& options,
               Segments* segments) const override {
    std::string key;
    for (const Segment& segment : segments->conversion_segments()) {
      absl::StrAppend(&key, segment.key());
    }
    keys.push_back(std::move(key));
    return converter_.Convert(options, segments);
  }

  mutable std::vector<std::string> keys;

 private:
  const ImmutableConverterInterface& converter_;
};

// A reading is judged by how the next segment goes on from it, and by no more
// than that until the best are known.
TEST_F(ReadingSearchTest, LooksAsFarAsTheNextSegment) {
  const std::string raw = "kaiginosityouwohayakuokuru";
  const std::string key = japanese::RomanjiToHiragana(raw);
  const Segments shown = Shown(key);
  ASSERT_EQ(shown.conversion_segments_size(), 4);
  RecordingConverter converter(converter_->immutable_converter());
  ReadingSearch search(raw, shown, {}, converter,
                       converter_->modules().GetConnector());
  while (search.Step()) {
  }
  EXPECT_THAT(converter.keys, Contains("かいぎのしりょうをはやく"));
  EXPECT_THAT(converter.keys, Contains("かいぎのしりょうを").Times(0));
  // As a whole only the best.
  size_t whole = 0;
  for (const std::string& converted : converter.keys) {
    whole += converted.starts_with("かいぎの") && converted.ends_with("おくる");
  }
  EXPECT_LE(whole, ReadingSearch::kMaxWholeReadings + 1);
}

TEST_F(ReadingSearchTest, TellsWhatItReplaces) {
  const auto find = [&](absl::string_view raw, absl::string_view reading) {
    for (ReadingCorrection& found : Search(raw)) {
      if (found.reading == reading) return std::move(found);
    }
    ADD_FAILURE() << raw;
    return ReadingCorrection();
  };
  ReadingCorrection found = find("arigatpu", "ありがとう");
  EXPECT_TRUE(found.replaces_letters);
  EXPECT_EQ(found.typed_value, "arigatpu");
  EXPECT_EQ(found.conversion_segments, 1);
  found = find("sityou", "しりょう");
  EXPECT_FALSE(found.replaces_letters);
  EXPECT_EQ(found.typed_value, "");
  // More keys only: nothing typed is replaced.
  found = find("sikawotaberu", "しかいをたべる");
  EXPECT_FALSE(found.replaces_letters);
}

TEST_F(ReadingSearchTest, KeepsToTheLimits) {
  std::vector<std::string> asked;
  const auto found =
      Search("kaiginosityouwookuru",
             {.allows = [&](absl::string_view source, absl::string_view reading,
                            absl::string_view value) {
               asked.push_back(absl::StrCat(source, "/", reading, "/", value));
               return !reading.ends_with("しりょうを");
             }});
  EXPECT_THAT(asked,
              Contains("かいぎのしちょうを/かいぎのしりょうを/会議の資料を"));
  EXPECT_FALSE(found.empty());
  EXPECT_THAT(found, Contains(Field(&ReadingCorrection::reading,
                                    "かいぎのしりょうをおくる"))
                         .Times(0));
}

TEST_F(ReadingSearchTest, ParticlesOfOneSegment) {
  int conversions = 18;
  const auto changes = [&](absl::string_view key, SearchLimits limits = {}) {
    std::vector<std::string> texts;
    for (const ParticleChange& change :
         FindParticleChanges(Shown(key), {}, converter_->immutable_converter(),
                             converter_->modules().GetConnector(), limits,
                             [&] { return conversions-- > 0; })) {
      EXPECT_EQ(change.segment_count, 1);
      texts.push_back(absl::StrCat(change.segment, change.source, ">",
                                   change.reading, "=", change.value));
    }
    return texts;
  };
  const auto found = changes("ともだちとえきにあう");
  EXPECT_THAT(found, Contains("1えきに>えきで=駅で"));
  EXPECT_THAT(found, Contains("0ともだちと>ともだちに=友達に"));
  EXPECT_EQ(found.size(), 16);
  EXPECT_EQ(conversions, 0);
  // Stopped on the way, there are none rather than some.
  conversions = 17;
  EXPECT_THAT(changes("ともだちとえきにあう"), IsEmpty());
  EXPECT_EQ(conversions, -1);
  conversions = 100;
  EXPECT_EQ(
      changes("ともだちとえきにあう", {.locked = {true, false, false}}).size(),
      8);
  EXPECT_THAT(changes("ともだちとえきにあう",
                      {.allows = [](auto, absl::string_view reading,
                                    auto) { return reading != "えきで"; }}),
              Contains("1えきに>えきで=駅で").Times(0));
  EXPECT_THAT(changes("わすれた"), IsEmpty());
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
