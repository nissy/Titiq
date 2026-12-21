// Copyright 2026 Titiq contributors.
#include <cstddef>
#include <initializer_list>
#include <memory>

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
      ASSERT_TRUE(converter.Convert(composer));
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
      ASSERT_TRUE(converter.Convert(composer));
      converter.SetCandidateListVisible(true);
      CheckWindow(converter, composer, mode.pins_enabled, first);
    }
  }
}

void CheckProtection(const Segments& candidates, const char* expected,
                     size_t protected_length) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live ? "live" : "manual");
    auto request = std::make_shared<commands::Request>();
    auto config = std::make_shared<config::Config>();
    config->set_use_live_conversion(live);
    auto table = std::make_shared<composer::Table>();
    ASSERT_TRUE(table->InitializeWithRequestAndConfig(*request, *config));
    composer::Composer composer(table, request, config);
    composer.SetPreeditTextForTestOnly(candidates.conversion_segment(0).key());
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
