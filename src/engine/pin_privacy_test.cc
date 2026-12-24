// Copyright 2026 Titiq contributors.
#include <cstddef>
#include <initializer_list>
#include <memory>
#include <string>

#include "base/file/temp_dir.h"
#include "base/file_util.h"
#include "base/system_util.h"
#include "composer/composer.h"
#include "composer/table.h"
#include "converter/attribute.h"
#include "converter/converter_mock.h"
#include "converter/segments.h"
#include "engine/engine_converter.h"
#include "engine/pinned_candidate_store.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc::engine {
namespace {

using ::testing::_;
using ::testing::DoAll;
using ::testing::ElementsAre;
using ::testing::Pair;
using ::testing::Return;
using ::testing::SetArgPointee;

constexpr char kReading[] = "こうしょう";
constexpr char kDefault[] = "交渉";
constexpr char kPinned[] = "考証";

Segments DictionaryCandidates() {
  Segments segments;
  segments.InitForConvert(kReading);
  Segment* segment = segments.mutable_conversion_segment(0);
  for (const char* value : {kDefault, kPinned}) {
    auto* candidate = segment->add_candidate();
    candidate->key = candidate->content_key = kReading;
    candidate->value = candidate->content_value = value;
  }
  return segments;
}

void CheckWindow(EngineConverter& converter, const composer::Composer& composer,
                 bool pins_enabled, const char* first) {
  commands::Output output;
  converter.FillOutput(composer, &output);
  ASSERT_TRUE(output.has_candidate_window());
  const auto& window = output.candidate_window();
  ASSERT_EQ(window.candidate_size(), 2);
  EXPECT_EQ(window.candidate(0).value(), first);
  EXPECT_EQ(window.has_pin_reading(), pins_enabled);
  if (pins_enabled) EXPECT_EQ(window.pin_reading(), kReading);
  for (const auto& item : window.candidate()) {
    ASSERT_TRUE(item.has_id());
    EXPECT_EQ(item.pinned(), pins_enabled && item.value() == kPinned);
    EXPECT_EQ(item.pin_eligible(), pins_enabled);
    EXPECT_EQ(converter.CanPinCandidate(item.id(), kReading, item.value()),
              pins_enabled);
    if (!pins_enabled) {
      EXPECT_FALSE(converter.PromotePinnedCandidate(
          item.id(), kReading, item.value()));
    }
  }
}

class PinPrivacyTest : public ::testing::Test {
 public:
  static void SetUpTestSuite() {
    // Instance() keeps its first path for the lifetime of this test binary.
    static const TempDirectory profile = testing::MakeTempDirectoryOrDie();
    SystemUtil::SetUserProfileDirectory(profile.path());
    PinnedCandidateStore store(
        FileUtil::JoinPath(profile.path(), "pinned_candidates.tsv"));
    ASSERT_TRUE(store.Pin(kReading, kPinned));
    ASSERT_TRUE(store.Pin("ください", "下さい"));
    ASSERT_TRUE(store.Pin("profile", profile.path()));
    ASSERT_EQ(PinnedCandidateStore::Instance().Lookup("profile"),
              profile.path());
  }
};

TEST_F(PinPrivacyTest, IgnoresStoredPinsWhenEitherPrivacyFlagIsSet) {
  constexpr struct {
    bool config;
    bool request;
    bool pins_enabled;
  } kModes[] = {
      {false, false, true},
      {true, false, false},
      {false, true, false},
      {true, true, false},
  };
  const Segments dictionary = DictionaryCandidates();
  Segments restricted = dictionary;
  restricted.mutable_conversion_segment(0)
      ->mutable_candidate(1)
      ->ranking_constraints = converter::RankingConstraint::NO_TOP;
  Segments matching = dictionary;
  matching.mutable_conversion_segment(0)->move_candidate(1, 0);

  for (bool live : {false, true}) {
    SCOPED_TRACE(live ? "live" : "manual");
    for (const auto& mode : kModes) {
      SCOPED_TRACE(::testing::Message() << "config=" << mode.config
                                       << " request=" << mode.request);
      auto request = std::make_shared<commands::Request>();
      request->set_is_incognito_mode(mode.request);
      auto config = std::make_shared<config::Config>();
      config->set_incognito_mode(mode.config);
      config->set_use_live_conversion(live);
      auto table = std::make_shared<composer::Table>();
      ASSERT_TRUE(table->InitializeWithRequestAndConfig(*request, *config));
      composer::Composer composer(table, request, config);
      composer.SetPreeditTextForTestOnly(kReading);
      auto mock = std::make_shared<MockConverter>();
      EngineConverter converter(mock, request, config);

      EXPECT_CALL(*mock, StartConversion(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(dictionary), Return(true)))
          .WillOnce(DoAll(SetArgPointee<1>(dictionary), Return(true)))
          .WillOnce(DoAll(SetArgPointee<1>(matching), Return(true)))
          .WillOnce(DoAll(SetArgPointee<1>(restricted), Return(true)));
      ASSERT_TRUE(
          converter.Convert(composer, commands::Context::default_instance()));
      converter.SetCandidateListVisible(true);
      const char* first = mode.pins_enabled ? kPinned : kDefault;

      // A dictionary winner matching the pin must still be open to
      // correction in private mode, even when ranking did not change.
      for (const char* expected : {first, kPinned}) {
        const auto check = converter.ConvertForCheck(
            composer, commands::Context::default_instance(),
            converter.conversion_preferences(), nullptr, nullptr);
        ASSERT_TRUE(check.has_value());
        EXPECT_EQ(check->value, expected);
        if (mode.pins_enabled) {
          EXPECT_THAT(check->user_ranges, ElementsAre(Pair(0, 2)));
        } else {
          EXPECT_TRUE(check->user_ranges.empty());
        }
      }
      CheckWindow(converter, composer, mode.pins_enabled, first);
      // A stored pin still overrides the automatic ranking constraint.
      ASSERT_TRUE(
          converter.Convert(composer, commands::Context::default_instance()));
      converter.SetCandidateListVisible(true);
      CheckWindow(converter, composer, mode.pins_enabled, first);
    }
  }
}

enum class Incognito { kOff, kConfig, kRequest };

void CheckProtection(const Segments& candidates, const char* expected,
                     size_t protected_length,
                     Incognito incognito = Incognito::kOff) {
  SCOPED_TRACE(::testing::Message()
               << "incognito=" << static_cast<int>(incognito)
               << " protected=" << protected_length);
  std::string reading;
  for (const Segment& segment : candidates.conversion_segments()) {
    reading.append(segment.key().data(), segment.key().size());
  }
  for (bool live : {false, true}) {
    SCOPED_TRACE(live ? "live" : "manual");
    auto request = std::make_shared<commands::Request>();
    auto config = std::make_shared<config::Config>();
    config->set_incognito_mode(incognito == Incognito::kConfig);
    request->set_is_incognito_mode(incognito == Incognito::kRequest);
    config->set_use_live_conversion(live);
    auto table = std::make_shared<composer::Table>();
    ASSERT_TRUE(table->InitializeWithRequestAndConfig(*request, *config));
    composer::Composer composer(table, request, config);
    composer.SetPreeditTextForTestOnly(reading);
    auto mock = std::make_shared<MockConverter>();
    EngineConverter converter(mock, request, config);
    EXPECT_CALL(*mock, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(candidates), Return(true)));
    const auto check = converter.ConvertForCheck(
        composer, commands::Context::default_instance(),
        converter.conversion_preferences(), nullptr, nullptr);
    ASSERT_TRUE(check.has_value());
    EXPECT_EQ(check->value, expected);
    if (protected_length == 0) {
      EXPECT_TRUE(check->user_ranges.empty());
    } else {
      EXPECT_THAT(check->user_ranges, ElementsAre(Pair(0, protected_length)));
    }
  }
}

TEST_F(PinPrivacyTest, PinProtectsSuffixEvenWithDictionaryOrHistory) {
  using converter::Attribute;
  auto& pins = PinnedCandidateStore::Instance();
  for (auto attribute :
       {Attribute::DEFAULT_ATTRIBUTE, Attribute::USER_DICTIONARY,
        Attribute::USER_SEGMENT_HISTORY_REWRITER,
        Attribute::USER_HISTORY_PREDICTION}) {
    SCOPED_TRACE(static_cast<int>(attribute));
    Segments candidates = DictionaryCandidates();
    Segment* segment = candidates.mutable_conversion_segment(0);
    segment->set_key("こうしょうの");
    for (int i : {0, 1}) {
      auto* candidate = segment->mutable_candidate(i);
      candidate->key += "の";
      candidate->value += "の";
    }
    segment->mutable_candidate(1)->attributes = attribute;
    ASSERT_TRUE(pins.Pin("こうしょうの", "考証の"));
    CheckProtection(candidates, "考証の", 3);
    // Keep the same spelling on top even when the pin stops applying.
    segment->move_candidate(1, 0);
    CheckProtection(candidates, "考証の", 3);
    const size_t word = attribute == Attribute::DEFAULT_ATTRIBUTE ? 0 : 2;
    CheckProtection(candidates, "考証の", word, Incognito::kConfig);
    CheckProtection(candidates, "考証の", word, Incognito::kRequest);
    ASSERT_TRUE(pins.Unpin("こうしょうの", "考証の"));
    CheckProtection(candidates, "考証の", word);
  }
}

TEST_F(PinPrivacyTest, PinMatchesOnlyTheRestoredLiveBoundary) {
  constexpr char kFullReading[] = "こうしょうの";
  constexpr char kFullValue[] = "考証の";
  Segments split = DictionaryCandidates();
  Segment* suffix = split.add_segment();
  suffix->set_key("の");
  auto* particle = suffix->add_candidate();
  particle->key = particle->content_key = "の";
  particle->value = particle->content_value = "の";
  Segments joined;
  joined.InitForConvert(kFullReading);
  auto* top = joined.mutable_conversion_segment(0)->add_candidate();
  top->key = kFullReading;
  top->value = kFullValue;
  top->content_key = kReading;
  top->content_value = kPinned;

  auto& pins = PinnedCandidateStore::Instance();
  ASSERT_TRUE(pins.Pin(kFullReading, kFullValue));
  auto request = std::make_shared<commands::Request>();
  auto config = std::make_shared<config::Config>();
  config->set_use_live_conversion(true);
  auto table = std::make_shared<composer::Table>();
  ASSERT_TRUE(table->InitializeWithRequestAndConfig(*request, *config));
  composer::Composer composer(table, request, config);
  composer.SetPreeditTextForTestOnly(kFullReading);
  auto mock = std::make_shared<MockConverter>();
  EngineConverter converter(mock, request, config);
  // Shift+Right joins こうしょう|の. Each check starts split again and
  // must restore the boundary before deciding what to protect.
  EXPECT_CALL(*mock, StartConversion(_, _))
      .Times(3)
      .WillRepeatedly(DoAll(SetArgPointee<1>(split), Return(true)));
  EXPECT_CALL(*mock, ResizeSegments(_, _, 0, ElementsAre(6)))
      .Times(3)
      .WillRepeatedly(DoAll(SetArgPointee<0>(joined), Return(true)));
  ASSERT_TRUE(
      converter.Convert(composer, commands::Context::default_instance()));
  converter.SegmentWidthExpand(composer, commands::Context::default_instance());
  for (bool pinned : {true, false}) {
    SCOPED_TRACE(pinned);
    if (!pinned) {
      ASSERT_TRUE(pins.Unpin(kFullReading, kFullValue));
    }
    const auto check = converter.ConvertForCheck(
        composer, commands::Context::default_instance(),
        converter.conversion_preferences(), nullptr, nullptr);
    ASSERT_TRUE(check.has_value());
    ASSERT_EQ(check->segments.size(), 1);
    EXPECT_EQ(check->segments.front().key, kFullReading);
    EXPECT_EQ(check->value, kFullValue);
    if (pinned) {
      EXPECT_THAT(check->user_ranges, ElementsAre(Pair(0, 3)));
    } else {
      EXPECT_TRUE(check->user_ranges.empty());
    }
  }

  // Shrinking the same phrase invalidates the whole pin even if the
  // spelling survives in two segments.
  ASSERT_TRUE(pins.Pin(kFullReading, kFullValue));
  split.mutable_conversion_segment(0)->move_candidate(1, 0);
  EngineConverter shortened(mock, request, config);
  EXPECT_CALL(*mock, StartConversion(_, _))
      .Times(2)
      .WillRepeatedly(DoAll(SetArgPointee<1>(joined), Return(true)));
  EXPECT_CALL(*mock, ResizeSegments(_, _, 0, ElementsAre(5)))
      .WillOnce(DoAll(SetArgPointee<0>(split), Return(true)));
  EXPECT_CALL(*mock, ResizeSegments(_, _, 0, ElementsAre(5, 1)))
      .WillOnce(DoAll(SetArgPointee<0>(split), Return(true)));
  ASSERT_TRUE(
      shortened.Convert(composer, commands::Context::default_instance()));
  shortened.SegmentWidthShrink(composer, commands::Context::default_instance());
  const auto check = shortened.ConvertForCheck(
      composer, commands::Context::default_instance(),
      shortened.conversion_preferences(), nullptr, nullptr);
  ASSERT_TRUE(check.has_value());
  ASSERT_EQ(check->segments.size(), 2);
  EXPECT_EQ(check->value, kFullValue);
  EXPECT_TRUE(check->user_ranges.empty());
  ASSERT_TRUE(pins.Unpin(kFullReading, kFullValue));
}

TEST_F(PinPrivacyTest, MatchingSpellingAloneDoesNotProtectIneligibleTop) {
  Segments candidates = DictionaryCandidates();
  Segment* segment = candidates.mutable_conversion_segment(0);
  segment->move_candidate(1, 0);
  auto* top = segment->mutable_candidate(0);
  CheckProtection(candidates, kPinned, 2);

  top->key = top->content_key = "こうしょ";
  CheckProtection(candidates, kPinned, 0);
  top->key = top->content_key = kReading;
  top->attributes = converter::Attribute::COMMAND_CANDIDATE;
  CheckProtection(candidates, kPinned, 0);
  top->attributes = converter::Attribute::DEFAULT_ATTRIBUTE;
  top->converted_segment_count = 2;
  CheckProtection(candidates, kPinned, 0);

  top->converted_segment_count = 1;
  Segment* next = candidates.add_segment();
  next->set_key("する");
  auto* verb = next->add_candidate();
  verb->key = verb->content_key = verb->value = verb->content_value = "する";
  CheckProtection(candidates, "考証する", 0);
}

TEST_F(PinPrivacyTest, TypingCorrectionUsesThePinForTheTypedReading) {
  using converter::Attribute;
  Segments candidates;
  candidates.InitForConvert("くだしあ");
  Segment* segment = candidates.mutable_conversion_segment(0);
  auto* literal = segment->add_candidate();
  literal->key = literal->content_key = "くだしあ";
  literal->value = literal->content_value = "下しあ";
  auto* correction = segment->add_candidate();
  correction->key = correction->content_key = "くだしあ";
  correction->value = correction->content_value = "下さい";
  correction->reading_correction =
      converter::Candidate::ReadingCorrection::kTyping;
  correction->corrected_reading = "ください";
  correction->attributes =
      Attribute::TYPING_CORRECTION | Attribute::NO_LEARNING;

  CheckProtection(candidates, "下しあ", 0);
  segment->move_candidate(1, 0);
  CheckProtection(candidates, "下さい", 0);
  segment->move_candidate(1, 0);
  auto& pins = PinnedCandidateStore::Instance();
  ASSERT_TRUE(pins.Pin("くだしあ", "下さい"));
  CheckProtection(candidates, "下さい", 3);
  ASSERT_TRUE(pins.Unpin("くだしあ", "下さい"));
}

}  // namespace
}  // namespace mozc::engine
