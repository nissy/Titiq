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

// Tests for session converter.
//
// Note that we have a lot of tests which assume that the converter fills
// T13Ns. If you want to add test case related to T13Ns, please make sure
// you set T13Ns to the result for a mock converter.

#include "engine/engine_converter.h"

#include <array>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <iterator>
#include <memory>
#include <optional>
#include <set>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "absl/log/check.h"
#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "base/util.h"
#include "composer/composer.h"
#include "composer/table.h"
#include "config/character_form_test_util.h"
#include "converter/attribute.h"
#include "converter/candidate.h"
#include "converter/converter_mock.h"
#include "converter/inner_segment.h"
#include "converter/segments.h"
#include "converter/segments_matchers.h"
#include "data_manager/testing/mock_data_manager.h"
#include "engine/candidate_list.h"
#include "engine/engine_converter_interface.h"
#include "engine/retry_segment.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "request/conversion_request.h"
#include "request/request_test_util.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"
#include "testing/testing_util.h"
#include "transliteration/transliteration.h"

namespace mozc {
namespace engine {
namespace {

using ::mozc::commands::Context;
using ::mozc::commands::Request;
using ::mozc::config::Config;
using ::testing::_;
using ::testing::DoAll;
using ::testing::Eq;
using ::testing::Mock;
using ::testing::Pointee;
using ::testing::Property;
using ::testing::Return;
using ::testing::SaveArgPointee;
using ::testing::SetArgPointee;

constexpr char kChars_Aiueo[] = "あいうえお";
constexpr char kChars_Mo[] = "も";
constexpr char kChars_Mozuku[] = "もずく";
constexpr char kChars_Mozukusu[] = "もずくす";
constexpr char kChars_Momonga[] = "ももんが";

// Mirror CommitSegmentValue's promotion, including the copy made for a
// transliteration, so moving the focus really changes the underlying segment.
bool FixSegmentValue(Segments* segments, size_t index, int id) {
  Segment* segment = segments->mutable_conversion_segment(index);
  segment->set_segment_type(Segment::FIXED_VALUE);
  segment->move_candidate(id, 0);
  if (id != 0) {
    segment->mutable_candidate(0)->attributes |= converter::Attribute::RERANKED;
  }
  return true;
}
}  // namespace

void AddSegmentWithSingleCandidate(Segments* segments, absl::string_view key,
                                   absl::string_view value) {
  Segment* seg = segments->add_segment();
  seg->set_key(key);
  converter::Candidate* cand = seg->add_candidate();
  cand->key.assign(key.data(), key.size());
  cand->content_key = cand->key;
  cand->value.assign(value.data(), value.size());
  cand->content_value = cand->value;
}

class EngineConverterTest : public testing::TestWithTempUserProfile {
 protected:
  void SetUp() override {
    config_ = std::make_shared<Config>();
    config_->set_use_cascading_window(true);
    request_ = std::make_shared<Request>();

    table_ = std::make_shared<composer::Table>();
    table_->InitializeWithRequestAndConfig(*request_, *config_);
    composer_ =
        std::make_unique<composer::Composer>(table_, *request_, *config_);
  }

  void TearDown() override {
    table_.reset();
    composer_.reset();
  }

  static void GetSegments(const EngineConverter& converter, Segments* dest) {
    CHECK(dest);
    *dest = converter.segments_;
  }

  static const Segments& GetSegments(const EngineConverter& converter) {
    return converter.segments_;
  }

  static void SetSegments(const Segments& src, EngineConverter* converter) {
    CHECK(converter);
    converter->segments_ = src;
  }

  static const commands::Result& GetResult(const EngineConverter& converter) {
    return converter.result_;
  }

  static const CandidateList& GetCandidateList(
      const EngineConverter& converter) {
    return converter.candidate_list_;
  }

  static EngineConverterInterface::State GetState(
      const EngineConverter& converter) {
    return converter.state_;
  }

  static void SetState(EngineConverterInterface::State state,
                       EngineConverter* converter) {
    converter->state_ = state;
  }

  static size_t GetSegmentIndex(const EngineConverter& converter) {
    return converter.segment_index_;
  }

  static bool IsCandidateListVisible(const EngineConverter& converter) {
    return converter.candidate_list_visible_;
  }

  static const commands::Request& GetRequest(const EngineConverter& converter) {
    return *converter.request_;
  }

  static void GetPreedit(const EngineConverter& converter, size_t index,
                         size_t size, std::string* conversion) {
    converter.GetPreedit(index, size, conversion);
  }

  static void GetConversion(const EngineConverter& converter, size_t index,
                            size_t size, std::string* conversion) {
    converter.GetConversion(index, size, conversion);
  }

  static size_t GetSegmentSpan(const EngineConverter& converter,
                               size_t segment_index) {
    return converter.GetSegmentSpan(segment_index);
  }

  static bool IsFullSentenceCandidateSelected(
      const EngineConverter& converter) {
    return converter.IsFullSentenceCandidateSelected();
  }

  static void AppendCandidateList(ConversionRequest::RequestType request_type,
                                  EngineConverter* converter) {
    ConversionRequest::Options unused_options;
    converter->SetRequestType(request_type, unused_options);
    converter->AppendCandidateList();
  }

  // set result for "あいうえお"
  static void SetAiueo(Segments* segments) {
    segments->Clear();
    Segment* segment;
    converter::Candidate* candidate;

    segment = segments->add_segment();
    segment->set_key("あいうえお");
    candidate = segment->add_candidate();
    candidate->key = "あいうえお";
    candidate->content_key = candidate->key;
    candidate->value = candidate->key;
    candidate->content_value = candidate->value;
    candidate = segment->add_candidate();
    candidate->key = "あいうえお";
    candidate->content_key = candidate->key;
    candidate->value = "アイウエオ";
    candidate->content_value = candidate->value;
  }

  // set result for "かまぼこのいんぼう"
  static void SetKamaboko(Segments* segments) {
    Segment* segment;
    converter::Candidate* candidate;

    segments->Clear();
    segment = segments->add_segment();

    segment->set_key("かまぼこの");
    candidate = segment->add_candidate();
    candidate->key = "かまぼこの";
    candidate->content_key = candidate->key;
    candidate->value = "かまぼこの";
    candidate->content_value = candidate->value;
    candidate = segment->add_candidate();
    candidate->key = "かまぼこの";
    candidate->content_key = candidate->key;
    candidate->value = "カマボコの";
    candidate->content_value = candidate->value;
    segment = segments->add_segment();
    segment->set_key("いんぼう");
    candidate = segment->add_candidate();
    candidate->key = "いんぼう";
    candidate->content_key = candidate->key;
    candidate->value = "陰謀";
    candidate->content_value = candidate->value;
    candidate = segment->add_candidate();
    candidate->key = "いんぼう";
    candidate->content_key = candidate->key;
    candidate->value = "印房";
    candidate->content_value = candidate->value;

    // Set dummy T13Ns
    std::vector<converter::Candidate>* meta_candidates =
        segment->mutable_meta_candidates();
    meta_candidates->resize(transliteration::NUM_T13N_TYPES);
    for (size_t i = 0; i < transliteration::NUM_T13N_TYPES; ++i) {
      meta_candidates->at(i).value = segment->key();
      meta_candidates->at(i).content_value = segment->key();
      meta_candidates->at(i).content_key = segment->key();
    }
  }

  // set T13N candidates to segments using composer
  static void FillT13Ns(Segments* segments,
                        const composer::Composer* composer) {
    size_t composition_pos = 0;
    for (Segment& segment : segments->conversion_segments()) {
      const size_t composition_len = Util::CharsLen(segment.key());
      std::vector<std::string> t13ns;
      composer->GetSubTransliterations(composition_pos, composition_len,
                                       &t13ns);
      std::vector<converter::Candidate>* meta_candidates =
          segment.mutable_meta_candidates();
      meta_candidates->resize(transliteration::NUM_T13N_TYPES);
      for (size_t j = 0; j < transliteration::NUM_T13N_TYPES; ++j) {
        meta_candidates->at(j).value = t13ns[j];
        meta_candidates->at(j).content_value = t13ns[j];
        meta_candidates->at(j).key = segment.key();
        meta_candidates->at(j).content_key = segment.key();
      }
      composition_pos += composition_len;
    }
  }

  // Sets the result for "like"
  void SetLike(Segments* segments) {
    composer_->InsertCharacterKeyAndPreedit("li", "ぃ");
    composer_->InsertCharacterKeyAndPreedit("ke", "け");

    Segment* segment;
    converter::Candidate* candidate;

    segments->Clear();
    segment = segments->add_segment();

    segment->set_key("ぃ");
    candidate = segment->add_candidate();
    candidate->value = "ぃ";

    candidate = segment->add_candidate();
    candidate->value = "ィ";

    segment = segments->add_segment();
    segment->set_key("け");
    candidate = segment->add_candidate();
    candidate->value = "家";
    candidate = segment->add_candidate();
    candidate->value = "け";

    FillT13Ns(segments, composer_.get());
  }

  static Segments GetSegmentsTest() {
    Segments segments;
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key("てすと");
    candidate = segment->add_candidate();
    candidate->value = "テスト";
    candidate->key = "てすと";
    candidate->content_key = "てすと";
    return segments;
  }

  static void InsertASCIISequence(absl::string_view text,
                                  composer::Composer* composer) {
    for (size_t i = 0; i < text.size(); ++i) {
      commands::KeyEvent key;
      key.set_key_code(text[i]);
      composer->InsertCharacterKeyEvent(key);
    }
  }

  static void ExpectSameEngineConverter(const EngineConverter& lhs,
                                        const EngineConverter& rhs) {
    EXPECT_EQ(lhs.IsActive(), rhs.IsActive());
    EXPECT_EQ(IsCandidateListVisible(lhs), IsCandidateListVisible(rhs));
    EXPECT_EQ(GetSegmentIndex(lhs), GetSegmentIndex(rhs));

    EXPECT_EQ(lhs.conversion_preferences().use_history,
              rhs.conversion_preferences().use_history);
    EXPECT_EQ(IsCandidateListVisible(lhs), IsCandidateListVisible(rhs));

    Segments segments_lhs, segments_rhs;
    GetSegments(lhs, &segments_lhs);
    GetSegments(rhs, &segments_rhs);
    EXPECT_EQ(segments_lhs.segments_size(), segments_rhs.segments_size());
    for (size_t i = 0; i < segments_lhs.segments_size(); ++i) {
      const Segment& segment_lhs = segments_lhs.segment(i);
      const Segment& segment_rhs = segments_rhs.segment(i);
      EXPECT_EQ(segment_lhs.key(), segment_rhs.key()) << " i=" << i;
      EXPECT_EQ(segment_lhs.segment_type(), segment_rhs.segment_type())
          << " i=" << i;
      EXPECT_EQ(segment_lhs.candidates_size(), segment_rhs.candidates_size());
    }

    const CandidateList& candidate_list_lhs = GetCandidateList(lhs);
    const CandidateList& candidate_list_rhs = GetCandidateList(rhs);
    EXPECT_EQ(candidate_list_lhs.name(), candidate_list_rhs.name());
    EXPECT_EQ(candidate_list_lhs.page_size(), candidate_list_rhs.page_size());
    EXPECT_EQ(candidate_list_lhs.size(), candidate_list_rhs.size());
    EXPECT_EQ(candidate_list_lhs.last_index(), candidate_list_rhs.last_index());
    EXPECT_EQ(candidate_list_lhs.focused_id(), candidate_list_rhs.focused_id());
    EXPECT_EQ(candidate_list_lhs.focused_index(),
              candidate_list_rhs.focused_index());
    EXPECT_EQ(candidate_list_lhs.focused(), candidate_list_rhs.focused());

    for (int i = 0; i < candidate_list_lhs.size(); ++i) {
      const Candidate& candidate_lhs = candidate_list_lhs.candidate(i);
      const Candidate& candidate_rhs = candidate_list_rhs.candidate(i);
      EXPECT_EQ(candidate_lhs.id(), candidate_rhs.id());
      EXPECT_EQ(candidate_lhs.attributes(), candidate_rhs.attributes());
      EXPECT_EQ(candidate_lhs.HasSubcandidateList(),
                candidate_rhs.HasSubcandidateList());
      if (candidate_lhs.HasSubcandidateList()) {
        EXPECT_EQ(candidate_lhs.subcandidate_list().size(),
                  candidate_rhs.subcandidate_list().size());
      }
    }

    EXPECT_PROTO_EQ(GetResult(lhs), GetResult(rhs));
    EXPECT_PROTO_EQ(GetRequest(lhs), GetRequest(rhs));
  }

  static ::testing::AssertionResult ExpectSelectedCandidateIndices(
      const char*, const char*, const EngineConverter& converter,
      absl::Span<const int> expected) {
    absl::Span<const int> actual = converter.selected_candidate_indices_;

    if (expected.size() != actual.size()) {
      return ::testing::AssertionFailure()
             << "Indices size mismatch.\n"
             << "Expected: " << expected.size() << "\n"
             << "Actual:   " << actual.size();
    }

    for (size_t i = 0; i < expected.size(); ++i) {
      if (expected[i] != actual[i]) {
        return ::testing::AssertionFailure()
               << "Index mismatch.\n"
               << "Expected: " << expected[i] << "\n"
               << "Actual:   " << actual[i];
      }
    }

    return ::testing::AssertionSuccess();
  }

  static void SetCommandCandidate(Segments* segments, int segment_index,
                                  int candidate_index,
                                  converter::Candidate::Command command) {
    segments->mutable_conversion_segment(segment_index)
        ->mutable_candidate(candidate_index)
        ->attributes |= converter::Attribute::COMMAND_CANDIDATE;
    segments->mutable_conversion_segment(segment_index)
        ->mutable_candidate(candidate_index)
        ->command = command;
  }

  std::unique_ptr<composer::Composer> composer_;
  std::shared_ptr<composer::Table> table_;
  std::shared_ptr<Request> request_;
  std::shared_ptr<Config> config_;

 private:
  const testing::MockDataManager mock_data_manager_;
};

#define EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, indices) \
  EXPECT_PRED_FORMAT2(ExpectSelectedCandidateIndices, converter, indices);

TEST_F(EngineConverterTest, DeleteOrSuppressCandidateKeepsMeaningsSeparate) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("こうしょう");

  converter::Candidate* history_candidate = segment->add_candidate();
  history_candidate->key = "こうしょう";
  history_candidate->content_key = "こうしょう";
  history_candidate->value = "交渉";
  history_candidate->content_value = "交渉";
  history_candidate->attributes |=
      converter::Attribute::USER_SEGMENT_HISTORY_REWRITER;

  converter::Candidate* system_candidate = segment->add_candidate();
  system_candidate->key = "こうしょう";
  system_candidate->content_key = "こうしょう";
  system_candidate->value = "公称";
  system_candidate->content_value = "公称";

  converter::Candidate* user_dictionary_candidate = segment->add_candidate();
  user_dictionary_candidate->key = "こうしょう";
  user_dictionary_candidate->content_key = "こうしょう";
  user_dictionary_candidate->value = "ユーザー辞書";
  user_dictionary_candidate->content_value = "ユーザー辞書";
  user_dictionary_candidate->attributes |= converter::Attribute::USER_DICTIONARY;

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  composer_->InsertCharacterPreedit("こうしょう");
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, 0, 0))
      .WillOnce(Return(true));
  EXPECT_CALL(*mock_converter, AddSuppressionEntry(_, _)).Times(0);
  EXPECT_TRUE(converter.DeleteOrSuppressCandidate(0));
  Mock::VerifyAndClearExpectations(&mock_converter);

  // A stale history annotation must not turn a failed history deletion into
  // suppression. The displayed action remains history deletion.
  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, 0, 0))
      .WillOnce(Return(false));
  EXPECT_CALL(*mock_converter, AddSuppressionEntry(_, _)).Times(0);
  EXPECT_FALSE(converter.DeleteOrSuppressCandidate(0));
  Mock::VerifyAndClearExpectations(&mock_converter);

  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, 0, 1)).Times(0);
  EXPECT_CALL(*mock_converter, AddSuppressionEntry("こうしょう", "公称"))
      .WillOnce(Return(true));
  EXPECT_TRUE(converter.DeleteOrSuppressCandidate(1));
  Mock::VerifyAndClearExpectations(&mock_converter);

  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, 0, 2)).Times(0);
  EXPECT_CALL(*mock_converter,
              AddSuppressionEntry("こうしょう", "ユーザー辞書"))
      .WillOnce(Return(true));
  EXPECT_TRUE(converter.DeleteOrSuppressCandidate(2));
}

TEST_F(EngineConverterTest, CandidateDeleteReproSuppressibleAction) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("こうしょう");
  for (const char* value : {"交渉", "公称"}) {
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = "こうしょう";
    candidate->content_key = candidate->key;
    candidate->value = value;
    candidate->content_value = candidate->value;
  }
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  composer_->InsertCharacterPreedit("こうしょう");
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  // The candidate has no history provenance. A suppression action must not
  // consult or mutate history, even if the lower layer could report success.
  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, 0, 0))
      .Times(0);
  bool suppressed = false;
  EXPECT_CALL(*mock_converter, AddSuppressionEntry("こうしょう", "交渉"))
      .WillOnce([&](absl::string_view, absl::string_view) {
        suppressed = true;
        return true;
      });
  ASSERT_TRUE(converter.DeleteOrSuppressCandidate(0));
  EXPECT_TRUE(suppressed) << "REPRO_SUPPRESSION_ACTION_MISMATCH";
}

TEST_F(EngineConverterTest, CanonicalEnglishCandidateCanBeHidden) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("github");
  for (const char* value : {"GitHub", "github"}) {
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = "github";
    candidate->content_key = "github";
    candidate->value = value;
    candidate->content_value = value;
    candidate->attributes |= converter::Attribute::NO_VARIANTS_EXPANSION;
  }

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  composer_->InsertCharacterPreedit("github");
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, 0, 0)).Times(0);
  EXPECT_CALL(*mock_converter, AddSuppressionEntry("github", "GitHub"))
      .WillOnce(Return(true));
  EXPECT_TRUE(converter.DeleteOrSuppressCandidate(0));
  Mock::VerifyAndClearExpectations(&mock_converter);

  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, 0, 1)).Times(0);
  EXPECT_CALL(*mock_converter, AddSuppressionEntry("github", "github"))
      .WillOnce(Return(true));
  EXPECT_TRUE(converter.DeleteOrSuppressCandidate(1));
}

TEST_F(EngineConverterTest,
       DeleteOrSuppressCandidateRefusesLastRegularCandidate) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("ただひとつ");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = "ただひとつ";
  candidate->content_key = "ただひとつ";
  candidate->value = "唯一";
  candidate->content_value = "唯一";

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  composer_->InsertCharacterPreedit("ただひとつ");
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, 0, 0)).Times(0);
  EXPECT_CALL(*mock_converter, AddSuppressionEntry(_, _)).Times(0);
  EXPECT_FALSE(converter.DeleteOrSuppressCandidate(0));
}

TEST_F(EngineConverterTest, CandidateDeleteLastSuggestionReturnsToComposition) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "あい", "愛");
  composer_->InsertCharacterPreedit("あい");
  const std::string composition = composer_->GetStringForPreedit();
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)))
      .WillOnce(Return(false));
  ASSERT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  ASSERT_TRUE(output.has_candidate_window());
  ASSERT_EQ(output.candidate_window().candidate_size(), 1);
  EXPECT_TRUE(
      output.candidate_window().candidate(0).annotation().suppressible());
  ASSERT_EQ(output.all_candidate_words().candidates_size(), 1);
  EXPECT_TRUE(
      output.all_candidate_words().candidates(0).annotation().suppressible());
  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, _, _)).Times(0);
  EXPECT_CALL(*mock_converter, AddSuppressionEntry("あい", "愛"))
      .WillOnce(Return(true));
  ASSERT_TRUE(converter.DeleteOrSuppressCandidate(0));

  // Exercise the same cancel-and-refresh path as Session::ConvertCancel.
  EXPECT_CALL(*mock_converter, CancelConversion(_)).Times(2);
  converter.Cancel();
  EXPECT_FALSE(converter.Suggest(*composer_, Context::default_instance()));
  EXPECT_TRUE(converter.CheckState(EngineConverterInterface::COMPOSITION));
  EXPECT_FALSE(converter.IsActive());
  EXPECT_EQ(composer_->GetStringForPreedit(), composition);
  output.Clear();
  converter.FillOutput(*composer_, &output);
  EXPECT_FALSE(output.has_candidate_window());
  EXPECT_FALSE(output.has_all_candidate_words());
  ASSERT_TRUE(output.has_preedit());
  ASSERT_EQ(output.preedit().segment_size(), 1);
  EXPECT_EQ(output.preedit().segment(0).value(), composition);
  EXPECT_FALSE(output.has_result());
}

TEST_F(EngineConverterTest,
       CandidateDeleteLastFocusedSuggestionReturnsToComposition) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "あい", "愛");
  composer_->InsertCharacterPreedit("あい");
  const std::string composition = composer_->GetStringForPreedit();
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)))
      .WillOnce(Return(false));
  ASSERT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 0))
      .WillOnce(Return(true));
  ASSERT_TRUE(converter.FocusSuggestionCandidateWithoutPrediction(0));
  ASSERT_TRUE(converter.CheckState(EngineConverterInterface::PREDICTION));
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  ASSERT_TRUE(output.has_candidate_window());
  EXPECT_EQ(output.candidate_window().category(), commands::PREDICTION);
  ASSERT_EQ(output.candidate_window().candidate_size(), 1);
  EXPECT_TRUE(
      output.candidate_window().candidate(0).annotation().suppressible());
  ASSERT_EQ(output.all_candidate_words().candidates_size(), 1);
  EXPECT_TRUE(
      output.all_candidate_words().candidates(0).annotation().suppressible());
  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, _, _)).Times(0);
  EXPECT_CALL(*mock_converter, AddSuppressionEntry("あい", "愛"))
      .WillOnce(Return(true));
  ASSERT_TRUE(converter.DeleteOrSuppressCandidate(std::nullopt));
  EXPECT_CALL(*mock_converter, CancelConversion(_)).Times(2);
  converter.Cancel();
  EXPECT_FALSE(converter.Suggest(*composer_, Context::default_instance()));
  EXPECT_TRUE(converter.CheckState(EngineConverterInterface::COMPOSITION));
  output.Clear();
  converter.FillOutput(*composer_, &output);
  EXPECT_FALSE(output.has_candidate_window());
  EXPECT_FALSE(output.has_all_candidate_words());
  ASSERT_TRUE(output.has_preedit());
  ASSERT_EQ(output.preedit().segment_size(), 1);
  EXPECT_EQ(output.preedit().segment(0).value(), composition);
  EXPECT_FALSE(output.has_result());
}

TEST_F(EngineConverterTest, CandidateDeleteLastZeroQuerySuggestion) {
  request_->set_zero_query_suggestion(true);
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "あい", "愛");
  segments.mutable_conversion_segment(0)->set_key("");
  ASSERT_TRUE(composer_->Empty());
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)))
      .WillOnce(Return(false));
  ASSERT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  ASSERT_TRUE(output.has_candidate_window());
  ASSERT_EQ(output.candidate_window().candidate_size(), 1);
  EXPECT_TRUE(
      output.candidate_window().candidate(0).annotation().suppressible());
  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, _, _)).Times(0);
  EXPECT_CALL(*mock_converter, AddSuppressionEntry("あい", "愛"))
      .WillOnce(Return(true));
  ASSERT_TRUE(converter.DeleteOrSuppressCandidate(0));
  EXPECT_CALL(*mock_converter, CancelConversion(_)).Times(2);
  converter.Cancel();
  EXPECT_FALSE(converter.Suggest(*composer_, Context::default_instance()));
  EXPECT_TRUE(converter.CheckState(EngineConverterInterface::COMPOSITION));
  output.Clear();
  converter.FillOutput(*composer_, &output);
  EXPECT_FALSE(output.has_candidate_window());
  EXPECT_FALSE(output.has_all_candidate_words());
  EXPECT_FALSE(output.has_preedit());
  EXPECT_FALSE(output.has_result());
}

TEST_F(EngineConverterTest,
       CandidateDeleteConversionWithoutCandidatesKeepsComposition) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterPreedit("あい");
  const std::string composition = composer_->GetStringForPreedit();
  EXPECT_CALL(*mock_converter, StartConversion(_, _)).WillOnce(Return(false));
  EXPECT_FALSE(converter.Convert(*composer_, Context::default_instance()));
  EXPECT_TRUE(converter.CheckState(EngineConverterInterface::COMPOSITION));
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_FALSE(output.has_candidate_window());
  ASSERT_TRUE(output.has_preedit());
  ASSERT_EQ(output.preedit().segment_size(), 1);
  EXPECT_EQ(output.preedit().segment(0).value(), composition);
  EXPECT_FALSE(output.has_result());
}

TEST_F(EngineConverterTest, SelectedUserDictionarySpansUseAbsoluteOffsets) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "きのう", "昨日");
  AddSegmentWithSingleCandidate(&segments, "じしょごとじしょご",
                                 "辞書語と辞書語");
  converter::Candidate* candidate =
      segments.mutable_conversion_segment(1)->mutable_candidate(0);
  candidate->attributes |= converter::Attribute::USER_DICTIONARY;
  candidate->user_dictionary_spans.push_back(
      {0, 0, "じしょご", "辞書語", 10, 11});
  candidate->user_dictionary_spans.push_back(
      {std::string("じしょごと").size(), std::string("辞書語と").size(),
       "じしょご", "辞書語", 10, 11});
  SetSegments(segments, &converter);
  SetState(EngineConverterInterface::CONVERSION, &converter);
  std::vector<converter::UserDictionarySpan> spans;
  ASSERT_TRUE(converter.GetSelectedUserDictionarySpans(&spans));
  ASSERT_EQ(spans.size(), 2u);
  EXPECT_EQ(spans[0].key, "じしょご");
  EXPECT_EQ(spans[0].value, "辞書語");
  EXPECT_EQ(spans[0].key_offset, std::string("きのう").size());
  EXPECT_EQ(spans[0].value_offset, std::string("昨日").size());
  EXPECT_EQ(spans[0].lid, 10);
  EXPECT_EQ(spans[0].rid, 11);
  EXPECT_EQ(spans[1].key_offset, std::string("きのうじしょごと").size());
  EXPECT_EQ(spans[1].value_offset, std::string("昨日辞書語と").size());
}

TEST_F(EngineConverterTest, SelectedUserDictionarySpansRejectStaleOffsets) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "じしょごとじしょご",
                                 "辞書語と辞書語");
  converter::Candidate* candidate =
      segments.mutable_conversion_segment(0)->mutable_candidate(0);
  candidate->attributes |= converter::Attribute::USER_DICTIONARY;
  candidate->user_dictionary_spans.push_back(
      {0, 0, "じしょご", "辞書語", 10, 11});
  // A different occurrence remains, but the original span was rewritten.
  candidate->value = "辞書後と辞書語";
  candidate->content_value = candidate->value;
  SetSegments(segments, &converter);
  SetState(EngineConverterInterface::CONVERSION, &converter);
  std::vector<converter::UserDictionarySpan> spans;
  EXPECT_FALSE(converter.GetSelectedUserDictionarySpans(&spans));
  EXPECT_TRUE(spans.empty());
  candidate->value = "辞書語と辞書語";
  candidate->content_value = candidate->value;
  candidate->user_dictionary_spans[0].key_offset = 1;
  SetSegments(segments, &converter);
  EXPECT_FALSE(converter.GetSelectedUserDictionarySpans(&spans));
  EXPECT_TRUE(spans.empty());
  // Candidate-level attributes alone do not establish a lexical span.
  candidate->user_dictionary_spans.clear();
  SetSegments(segments, &converter);
  EXPECT_FALSE(converter.GetSelectedUserDictionarySpans(&spans));
  EXPECT_TRUE(spans.empty());
  EXPECT_FALSE(converter.GetSelectedUserDictionarySpans(nullptr));
}

TEST_F(EngineConverterTest, SelectedProperNounSpansUseAbsoluteOffsets) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "きのう", "昨日");
  AddSegmentWithSingleCandidate(&segments, "とうきょうに", "東京に");
  converter::Candidate* candidate =
      segments.mutable_conversion_segment(1)->mutable_candidate(0);
  candidate->proper_noun_spans.push_back(
      {0, 0, "とうきょう", "東京", {"とうきょう"}, false, true});

  SetSegments(segments, &converter);
  SetState(EngineConverterInterface::CONVERSION, &converter);
  std::vector<converter::ProperNounSpan> spans;
  ASSERT_TRUE(converter.GetSelectedProperNounSpans(&spans));
  ASSERT_EQ(spans.size(), 1);
  EXPECT_EQ(spans[0].key, "とうきょう");
  EXPECT_EQ(spans[0].value, "東京");
  EXPECT_TRUE(spans[0].is_geographic_name);
  EXPECT_EQ(spans[0].key_offset, std::string("きのう").size());
  EXPECT_EQ(spans[0].value_offset, std::string("昨日").size());
}

TEST_F(EngineConverterTest, SelectedProperNounSpansRejectStaleCandidateText) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "とうきょうに", "東京に");
  converter::Candidate* candidate =
      segments.mutable_conversion_segment(0)->mutable_candidate(0);
  candidate->proper_noun_spans.push_back(
      {0, 0, "とうきょう", "東京", {"とうきょう"}});
  // A rewriter may change the candidate without updating lexical metadata.
  candidate->value = "大阪に";
  candidate->content_value = candidate->value;

  SetSegments(segments, &converter);
  SetState(EngineConverterInterface::CONVERSION, &converter);
  std::vector<converter::ProperNounSpan> spans;
  EXPECT_FALSE(converter.GetSelectedProperNounSpans(&spans));
  EXPECT_TRUE(spans.empty());
}

// Exact candidate-only spellings must not commandeer automatic Japanese live
// conversion, even when the normal English rewriter placed them at TOP1.
TEST_F(EngineConverterTest, CandidateOnlyLivePrefersJapaneseButManualKeepsEnglish) {
  config_->set_enable_english_input_exceptions(true);
  config_->set_preedit_method(Config::ROMAN);
  auto* rule = config_->add_english_input_exceptions();
  rule->set_input("ai");
  rule->set_preferred("AI");
  rule->set_behavior(Config::EnglishInputException::CANDIDATE_ONLY);
  table_->InitializeWithRequestAndConfig(*request_, *config_);
  composer_ = std::make_unique<composer::Composer>(table_, *request_, *config_);
  for (char ch : std::string("ai")) {
    commands::KeyEvent key;
    key.set_key_code(ch);
    ASSERT_TRUE(composer_->InsertCharacterKeyEvent(key));
  }
  ASSERT_EQ(composer_->GetRawString(), "ai");
  auto backend = std::make_shared<MockConverter>();
  EngineConverter converter(backend, request_, config_);
  Segments prepared;
  Segment* part = prepared.add_segment();
  part->set_key(composer_->GetQueryForConversion());
  for (const char* value : {"AI", "ai", "愛"}) {
    converter::Candidate* candidate = part->add_candidate();
    candidate->key = part->key();
    candidate->content_key = candidate->key;
    candidate->value = value;
    candidate->content_value = value;
  }
  EXPECT_CALL(*backend, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(prepared), Return(true)));
  ConversionPreferences live = converter.conversion_preferences();
  live.prevent_candidate_only_english_auto_selection = true;
  ASSERT_TRUE(converter.Convert(*composer_, Context(), live));
  Segments live_segments;
  GetSegments(converter, &live_segments);
  EXPECT_EQ(live_segments.conversion_segment(0).candidate(0).value, "愛");
  Mock::VerifyAndClearExpectations(backend.get());
  converter.Cancel();
  EXPECT_CALL(*backend, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(prepared), Return(true)));
  live.prevent_candidate_only_english_auto_selection = false;
  ASSERT_TRUE(converter.Convert(*composer_, Context(), live));
  Segments manual_segments;
  GetSegments(converter, &manual_segments);
  EXPECT_EQ(manual_segments.conversion_segment(0).candidate(0).value, "AI");
}

// The ordinary prediction key can remove the final unresolved consonant in
// chatgpt. A full exact dictionary trigger must instead use the full key.
TEST_F(EngineConverterTest, CandidateOnlySuggestPreservesFullRomanQuery) {
  config_->set_enable_english_input_exceptions(true);
  config_->set_preedit_method(Config::ROMAN);
  auto* rule = config_->add_english_input_exceptions();
  rule->set_input("chatgpt");
  rule->set_preferred("ChatGPT");
  rule->set_behavior(Config::EnglishInputException::CANDIDATE_ONLY);
  table_->InitializeWithRequestAndConfig(*request_, *config_);
  composer_ = std::make_unique<composer::Composer>(table_, *request_, *config_);
  for (char ch : std::string("chatgpt")) {
    commands::KeyEvent key;
    key.set_key_code(ch);
    ASSERT_TRUE(composer_->InsertCharacterKeyEvent(key));
  }
  ASSERT_EQ(composer_->GetRawString(), "chatgpt");
  const std::string full_key = composer_->GetQueryForConversion();
  ASSERT_NE(full_key, "chatgpt");
  auto backend = std::make_shared<MockConverter>();
  EngineConverter converter(backend, request_, config_);
  EXPECT_CALL(*backend, StartPrediction(_, _))
      .WillOnce([&full_key](const ConversionRequest& request,
                            Segments* segments) {
        EXPECT_EQ(request.request_type(), ConversionRequest::SUGGESTION);
        EXPECT_EQ(request.key(), full_key);
        segments->InitForConvert(request.key());
        converter::Candidate* candidate =
            segments->mutable_conversion_segment(0)->add_candidate();
        candidate->key = std::string(request.key());
        candidate->content_key = candidate->key;
        candidate->value = "ChatGPT";
        candidate->content_value = candidate->value;
        return true;
      });
  ASSERT_TRUE(converter.Suggest(*composer_, Context()));
  Segments suggested_segments;
  GetSegments(converter, &suggested_segments);
  ASSERT_EQ(suggested_segments.conversion_segment(0).candidate(0).value,
            "ChatGPT");
}

// A conversion with Zenz's fix as its surface prefix lists, after the fix,
// the candidates of the same segments converted freely: Mozc's own word comes
// right after the fix, so that the user can pick it.
TEST_F(EngineConverterTest, ConvertWithSurfacePrefixListsTheFreeCandidates) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  const auto segments_of = [](std::initializer_list<const char*> values) {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("かたが");
    for (const char* value : values) {
      converter::Candidate* candidate = segment->add_candidate();
      candidate->key = candidate->content_key = "かたが";
      candidate->value = candidate->content_value = value;
    }
    return segments;
  };
  EXPECT_CALL(*mock_converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillOnce([&](const ConversionRequest&, const SurfacePrefixConstraint&,
                    Segments* segments, SurfacePrefixOutcome* outcome) {
        // The path of the prefix: the fix and the forms of its reading.
        *segments = segments_of({"肩が", "カタが", "かたが"});
        *outcome = SurfacePrefixOutcome::kApplied;
        return true;
      });
  EXPECT_CALL(*mock_converter, ResizeSegments(_, _, 0, _))
      .WillOnce([&](Segments* segments, const ConversionRequest&, size_t,
                    absl::Span<const uint8_t> sizes) {
        EXPECT_EQ(std::vector<uint8_t>(sizes.begin(), sizes.end()),
                  std::vector<uint8_t>{3});
        *segments = segments_of({"方が", "肩が", "型が", "カタが"});
        return true;
      });

  composer_->InsertCharacterPreedit("かたが");
  SurfacePrefixConstraint constraint;
  constraint.prefix = "肩が";
  SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
  ASSERT_TRUE(converter.ConvertWithSurfacePrefix(
      *composer_, Context::default_instance(),
      converter.conversion_preferences(), constraint, &outcome));
  EXPECT_EQ(outcome, SurfacePrefixOutcome::kApplied);

  converter.CandidateNext(*composer_, Context::default_instance());
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  ASSERT_TRUE(output.has_candidate_window());
  std::vector<std::string> values;
  for (const auto& candidate : output.candidate_window().candidate()) {
    values.push_back(candidate.value());
  }
  EXPECT_THAT(values,
              ::testing::ElementsAre("肩が", "方が", "型が", "カタが", "かたが"));
  EXPECT_EQ(output.preedit().segment(0).value(), "方が");
}

TEST_F(EngineConverterTest, Convert) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  {
    Segments segments;
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  std::vector<int> expected_indices;
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  composer_->InsertCharacterPreedit(kChars_Aiueo);
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.IsActive());
  expected_indices.push_back(0);
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_FALSE(output.has_result());
  EXPECT_TRUE(output.has_preedit());
  EXPECT_FALSE(output.has_candidate_window());

  const commands::Preedit& conversion = output.preedit();
  EXPECT_EQ(conversion.segment_size(), 1);
  EXPECT_EQ(conversion.segment(0).annotation(),
            commands::Preedit::Segment::HIGHLIGHT);
  EXPECT_EQ(conversion.segment(0).value(), kChars_Aiueo);
  EXPECT_EQ(conversion.segment(0).key(), kChars_Aiueo);

  // Converter should be active before submission
  EXPECT_TRUE(converter.IsActive());
  EXPECT_FALSE(IsCandidateListVisible(converter));

  converter.Commit(*composer_, Context::default_instance());
  composer_->Reset();
  output.Clear();
  converter.FillOutput(*composer_, &output);
  EXPECT_TRUE(output.has_result());
  EXPECT_FALSE(output.has_preedit());
  EXPECT_FALSE(output.has_candidate_window());
  expected_indices.clear();
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  const commands::Result& result = output.result();
  EXPECT_EQ(result.value(), kChars_Aiueo);
  EXPECT_EQ(result.key(), kChars_Aiueo);

  // Converter should be inactive after submission
  EXPECT_FALSE(converter.IsActive());
  EXPECT_FALSE(IsCandidateListVisible(converter));
}

TEST_F(EngineConverterTest, PromotePinnedCandidateWithoutReconversion) {
  request_->set_is_a11y_talkback_enabled(true);
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->SetPreeditTextForTestOnly("こうしょう");
  Segments segments;
  segments.InitForConvert("こうしょう");
  Segment* segment = segments.mutable_conversion_segment(0);
  for (const char* text : {"交渉", "考証", "高尚"}) {
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = "こうしょう";
    candidate->content_key = candidate->key;
    candidate->value = text;
    candidate->content_value = candidate->value;
  }
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(IsCandidateListVisible(converter));
  EXPECT_FALSE(converter.CanPinCandidate(1, "こうじょう", "考証"));
  EXPECT_FALSE(converter.CanPinCandidate(1, "こうしょう", "存在しない候補"));
  EXPECT_FALSE(converter.CanPinCandidate(-1, "こうしょう", "考証"));
  EXPECT_FALSE(converter.CanPinCandidate(99, "こうしょう", "考証"));
  EXPECT_TRUE(converter.CanPinCandidate(1, "こうしょう", "考証"));
  EXPECT_FALSE(converter.PromotePinnedCandidate(1, "こうじょう", "考証"));
  EXPECT_FALSE(converter.PromotePinnedCandidate(1, "こうしょう", "存在しない候補"));
  EXPECT_EQ(GetSegments(converter).conversion_segment(0).candidate(0).value,
            "交渉");

  ASSERT_TRUE(converter.PromotePinnedCandidate(1, "こうしょう", "考証"));
  EXPECT_EQ(GetSegments(converter).conversion_segment(0).candidate(0).value,
            "考証");
  EXPECT_EQ(GetCandidateList(converter).focused_id(), 0);
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  ASSERT_TRUE(output.has_candidate_window());
  ASSERT_GT(output.candidate_window().candidate_size(), 0);
  EXPECT_EQ(output.candidate_window().candidate(0).value(), "考証");

  config_->set_incognito_mode(true);
  EXPECT_FALSE(converter.CanPinCandidate(1, "こうしょう", "交渉"));
  EXPECT_FALSE(converter.PromotePinnedCandidate(1, "こうしょう", "交渉"));
}

TEST_F(EngineConverterTest, PinEligibilityRejectsMetaAndCommandCandidates) {
  request_->set_is_a11y_talkback_enabled(true);
  config_->set_use_cascading_window(false);
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->SetPreeditTextForTestOnly("こうしょう");
  Segments segments;
  segments.InitForConvert("こうしょう");
  Segment* segment = segments.mutable_conversion_segment(0);
  for (const char* value : {"交渉", "考証", "設定変更"}) {
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = "こうしょう";
    candidate->content_key = candidate->key;
    candidate->value = value;
    candidate->content_value = candidate->value;
  }
  segment->mutable_candidate(2)->attributes |=
      converter::Attribute::COMMAND_CANDIDATE;
  FillT13Ns(&segments, composer_.get());
  const std::string meta_value = segment->meta_candidate(0).value;
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(IsCandidateListVisible(converter));
  EXPECT_TRUE(converter.CanResumeLiveEditing());
  EXPECT_TRUE(converter.CanPinCandidate(0, "こうしょう", "交渉"));
  EXPECT_TRUE(converter.CanPinCandidate(1, "こうしょう", "考証"));
  EXPECT_FALSE(converter.CanPinCandidate(2, "こうしょう", "設定変更"));
  EXPECT_FALSE(converter.CanPinCandidate(-1, "こうしょう", meta_value));
  EXPECT_FALSE(converter.PromotePinnedCandidate(2, "こうしょう", "設定変更"));
  EXPECT_FALSE(converter.PromotePinnedCandidate(-1, "こうしょう", meta_value));

  commands::Output output;
  converter.FillOutput(*composer_, &output);
  ASSERT_TRUE(output.has_candidate_window());
  bool saw_regular = false;
  bool saw_command = false;
  for (const auto& item : output.candidate_window().candidate()) {
    if (item.value() == "考証") {
      EXPECT_TRUE(item.pin_eligible());
      saw_regular = true;
    }
    if (item.value() == "設定変更") {
      EXPECT_FALSE(item.pin_eligible());
      saw_command = true;
    }
    if (item.id() < 0) EXPECT_FALSE(item.pin_eligible());
  }
  EXPECT_TRUE(saw_regular);
  EXPECT_TRUE(saw_command);
}

TEST_F(EngineConverterTest, ExplicitZipcodeLiteralPriority) {
  for (const char* key : {"1000001", "100-0001"}) {
    for (const bool prefer_literal : {false, true}) {
      auto mock_converter = std::make_shared<MockConverter>();
      EngineConverter converter(mock_converter, request_, config_);
      // SetPreeditTextForTestOnly appends to the current composition.
      composer_->Reset();
      composer_->SetPreeditTextForTestOnly(key);
      Segments segments;
      segments.InitForConvert(key);
      Segment* segment = segments.mutable_conversion_segment(0);
      converter::Candidate* address = segment->add_candidate();
      address->key = key;
      address->content_key = key;
      address->value = "東京都千代田区千代田";
      address->content_value = address->value;
      converter::Candidate* literal = segment->add_candidate();
      literal->key = key;
      literal->content_key = key;
      literal->value = key;
      literal->content_value = literal->value;
      EXPECT_CALL(*mock_converter, StartConversion(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
      ConversionPreferences preferences = converter.conversion_preferences();
      preferences.prefer_zipcode_literal_top = prefer_literal;
      ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance(),
                                    preferences));
      const Segments& output_segments = GetSegments(converter);
      ASSERT_EQ(output_segments.conversion_segments_size(), 1);
      EXPECT_EQ(output_segments.conversion_segment(0).candidate(0).value,
                prefer_literal ? key : "東京都千代田区千代田");
    }
  }
}

TEST_F(EngineConverterTest, ExplicitZipcodeLiteralPriorityInSentence) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->SetPreeditTextForTestOnly("きょうは1000001です");
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "きょうは", "今日は");
  Segment* zipcode = segments.add_segment();
  zipcode->set_key("1000001");
  converter::Candidate* address = zipcode->add_candidate();
  address->key = "1000001";
  address->content_key = address->key;
  address->value = "東京都千代田区千代田";
  address->content_value = address->value;
  converter::Candidate* literal = zipcode->add_candidate();
  literal->key = "1000001";
  literal->content_key = literal->key;
  literal->value = "1000001";
  literal->content_value = literal->value;
  AddSegmentWithSingleCandidate(&segments, "です", "です");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  ConversionPreferences preferences = converter.conversion_preferences();
  preferences.prefer_zipcode_literal_top = true;
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance(),
                                preferences));
  const Segments& output = GetSegments(converter);
  ASSERT_EQ(output.conversion_segments_size(), 3);
  EXPECT_EQ(output.conversion_segment(0).candidate(0).value, "今日は");
  EXPECT_EQ(output.conversion_segment(1).candidate(0).value, "1000001");
  EXPECT_EQ(output.conversion_segment(1).candidate(1).value,
            "東京都千代田区千代田");
}

TEST_F(EngineConverterTest, ExplicitZipcodeLiteralFromMetaCandidate) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->SetPreeditTextForTestOnly("1000001");
  Segments segments;
  segments.InitForConvert("1000001");
  Segment* segment = segments.mutable_conversion_segment(0);
  converter::Candidate* address = segment->add_candidate();
  address->key = "1000001";
  address->value = "東京都千代田区千代田";
  converter::Candidate* literal = segment->add_meta_candidate();
  literal->key = "1000001";
  literal->value = "1000001";
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  ConversionPreferences preferences = converter.conversion_preferences();
  preferences.prefer_zipcode_literal_top = true;
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance(),
                                preferences));
  const Segments& output_segments = GetSegments(converter);
  ASSERT_EQ(output_segments.conversion_segments_size(), 1);
  EXPECT_EQ(output_segments.conversion_segment(0).candidate(0).value,
            "1000001");
}

TEST_F(EngineConverterTest, LiveZipcodeEnablesAliasAndPromotesLiteral) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  config_->set_use_zip_code_conversion(true);
  composer_->Reset();
  composer_->SetPreeditTextForTestOnly("1000001");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce([](const ConversionRequest& request, Segments* segments) {
        EXPECT_TRUE(request.options().use_zip_code_conversion);
        EXPECT_TRUE(request.options().enable_hyphenless_zipcode_alias);
        segments->InitForConvert(request.key());
        Segment* segment = segments->mutable_conversion_segment(0);
        converter::Candidate* address = segment->add_candidate();
        address->key = request.key();
        address->content_key = address->key;
        address->value = "東京都千代田区千代田";
        address->content_value = address->value;
        converter::Candidate* literal = segment->add_candidate();
        literal->key = request.key();
        literal->content_key = literal->key;
        literal->value = "1000001";
        literal->content_value = literal->value;
        return true;
      });
  ConversionPreferences preferences = converter.conversion_preferences();
  preferences.prefer_zipcode_literal_top = true;
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance(),
                                preferences));
  const Segments& result = GetSegments(converter);
  ASSERT_EQ(result.conversion_segments_size(), 1);
  EXPECT_EQ(result.conversion_segment(0).candidate(0).value, "1000001");
  EXPECT_EQ(result.conversion_segment(0).candidate(1).value,
            "東京都千代田区千代田");
  EXPECT_TRUE(config_->use_zip_code_conversion());
}

TEST_F(EngineConverterTest, ZipcodeDisabledDoesNotPromoteLiveLiteral) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  config_->set_use_zip_code_conversion(false);
  composer_->Reset();
  composer_->SetPreeditTextForTestOnly("1000001");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce([](const ConversionRequest& request, Segments* segments) {
        EXPECT_FALSE(request.options().use_zip_code_conversion);
        EXPECT_FALSE(request.options().enable_hyphenless_zipcode_alias);
        segments->InitForConvert(request.key());
        Segment* segment = segments->mutable_conversion_segment(0);
        converter::Candidate* first = segment->add_candidate();
        first->key = request.key();
        first->value = "東京都千代田区千代田";
        converter::Candidate* literal = segment->add_candidate();
        literal->key = request.key();
        literal->value = "1000001";
        return true;
      });
  ConversionPreferences preferences = converter.conversion_preferences();
  // Live conversion still sends this preference. With ZIP disabled it must
  // have no effect on the engine converter's candidate order.
  preferences.prefer_zipcode_literal_top = true;
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance(),
                                preferences));
  const Segments& result = GetSegments(converter);
  ASSERT_EQ(result.conversion_segments_size(), 1);
  EXPECT_EQ(result.conversion_segment(0).candidate(0).value,
            "東京都千代田区千代田");
  EXPECT_EQ(result.conversion_segment(0).candidate(1).value, "1000001");
}

TEST_F(EngineConverterTest, ConvertWithSpellingCorrection) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  {
    Segments segments;
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());
    segments.mutable_conversion_segment(0)->mutable_candidate(0)->attributes |=

        converter::Attribute::SPELLING_CORRECTION;
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  composer_->InsertCharacterPreedit(kChars_Aiueo);
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.IsActive());
  EXPECT_TRUE(IsCandidateListVisible(converter));
}

TEST_F(EngineConverterTest, ConvertWithA11yTalkbackEnabled) {
  request_->set_is_a11y_talkback_enabled(true);
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  {
    Segments segments;
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  composer_->InsertCharacterPreedit(kChars_Aiueo);
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.IsActive());
  EXPECT_TRUE(IsCandidateListVisible(converter));
}

TEST_F(EngineConverterTest, ConvertToTransliteration) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  {
    Segments segments;
    SetAiueo(&segments);
    composer_->InsertCharacterKeyAndPreedit("aiueo", kChars_Aiueo);
    FillT13Ns(&segments, composer_.get());
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  EXPECT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::HALF_ASCII));
  std::vector<int> expected_indices = {0};
  {  // Check the conversion #1
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "aiueo");
    EXPECT_FALSE(IsCandidateListVisible(converter));
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }

  EXPECT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::HALF_ASCII));
  {  // Check the conversion #2
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "AIUEO");
    EXPECT_FALSE(IsCandidateListVisible(converter));
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }

  EXPECT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::FULL_ASCII));
  {  // Check the conversion #3
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "ＡＩＵＥＯ");
    EXPECT_FALSE(IsCandidateListVisible(converter));
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }

  converter.Commit(*composer_, Context::default_instance());
}

TEST_F(EngineConverterTest, ConvertToTransliterationWithMultipleSegments) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  {
    Segments segments;
    SetLike(&segments);
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  // Convert
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  std::vector<int> expected_indices = {0, 0};
  {  // Check the conversion #1
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 2);
    EXPECT_EQ(conversion.segment(0).value(), "ぃ");
    EXPECT_EQ(conversion.segment(1).value(), "家");
    EXPECT_FALSE(IsCandidateListVisible(converter));
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }

  // Convert to half-width alphanumeric.
  EXPECT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::HALF_ASCII));
  {  // Check the conversion #2
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 2);
    EXPECT_EQ(conversion.segment(0).value(), "li");
    EXPECT_FALSE(IsCandidateListVisible(converter));
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }
}

TEST_F(EngineConverterTest, ConvertToTransliterationWithoutCascadigWindow) {
  // Written against upstream Mozc's full-width default for the alphabet.
  const config::ScopedFullWidthAlphanumericRules full_width_alphanumeric;
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  {
    Segments segments;
    {
      Segment* segment;
      converter::Candidate* candidate;
      segment = segments.add_segment();
      segment->set_key("dvd");
      candidate = segment->add_candidate();
      candidate->value = "dvd";
      candidate = segment->add_candidate();
      candidate->value = "DVD";
    }
    {  // Set OperationPreferences
      converter.set_use_cascading_window(false);
      converter.set_selection_shortcut(config::Config::NO_SHORTCUT);
    }
    composer_->InsertCharacterKeyAndPreedit("dvd", "ｄｖｄ");
    FillT13Ns(&segments, composer_.get());

    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  EXPECT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::FULL_ASCII));
  std::vector<int> expected_indices = {0};
  {  // Check the conversion #1
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "ｄｖｄ");
    EXPECT_FALSE(IsCandidateListVisible(converter));
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }

  EXPECT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::FULL_ASCII));
  {  // Check the conversion #2
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "ＤＶＤ");
    EXPECT_FALSE(IsCandidateListVisible(converter));
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }

  EXPECT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::FULL_ASCII));
  {  // Check the conversion #3
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "Ｄｖｄ");
    EXPECT_FALSE(IsCandidateListVisible(converter));
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }
}

TEST_F(EngineConverterTest, MultiSegmentsConversion) {
  const std::string kKamabokono = "かまぼこの";
  const std::string kInbou = "いんぼう";

  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  {
    Segments segments;
    SetKamaboko(&segments);
    composer_->InsertCharacterPreedit(kKamabokono + kInbou);
    FillT13Ns(&segments, composer_.get());
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  std::vector<int> expected_indices = {0, 0};
  {
    EXPECT_EQ(GetSegmentIndex(converter), 0);
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    ASSERT_EQ(conversion.segment_size(), 2);
    EXPECT_EQ(conversion.segment(0).annotation(),
              commands::Preedit::Segment::HIGHLIGHT);
    EXPECT_EQ(conversion.segment(0).key(), kKamabokono);
    EXPECT_EQ(conversion.segment(0).value(), kKamabokono);

    EXPECT_EQ(conversion.segment(1).annotation(),
              commands::Preedit::Segment::UNDERLINE);
    EXPECT_EQ(conversion.segment(1).key(), kInbou);
    EXPECT_EQ(conversion.segment(1).value(), "陰謀");
  }

  // Test for candidates [CandidateNext]
  EXPECT_FALSE(IsCandidateListVisible(converter));
  converter.CandidateNext(*composer_, Context::default_instance());
  expected_indices[0] += 1;
  {
    EXPECT_TRUE(IsCandidateListVisible(converter));
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }

  // Test for candidates [CandidatePrev]
  converter.CandidatePrev();
  expected_indices[0] -= 1;
  {
    EXPECT_TRUE(IsCandidateListVisible(converter));
    EXPECT_EQ(GetSegmentIndex(converter), 0);
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    ASSERT_EQ(candidate_window.size(), 2);  // the t13n list is hidden.
    EXPECT_EQ(candidate_window.position(), 0);
    EXPECT_EQ(candidate_window.candidate(0).value(), kKamabokono);
    EXPECT_EQ(candidate_window.candidate(1).value(), "カマボコの");
    EXPECT_EQ(candidate_window.candidate_size(), 2);
  }

  // Test for segment motion. [SegmentFocusRight]
  converter.SegmentFocusRight();
  {
    EXPECT_EQ(GetSegmentIndex(converter), 1);
    EXPECT_FALSE(IsCandidateListVisible(converter));
    converter.SetCandidateListVisible(true);

    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.focused_index(), 0);
    ASSERT_EQ(candidate_window.size(), 2);  // the t13n list is hidden.
    EXPECT_EQ(candidate_window.position(), 5);
    EXPECT_EQ(candidate_window.candidate(0).value(), "陰謀");
    EXPECT_EQ(candidate_window.candidate(1).value(), "印房");
    EXPECT_EQ(candidate_window.candidate_size(), 2);
  }

  // Test for segment motion. [SegmentFocusLeft]
  converter.SegmentFocusLeft();
  {
    EXPECT_EQ(GetSegmentIndex(converter), 0);
    EXPECT_FALSE(IsCandidateListVisible(converter));
    converter.SetCandidateListVisible(true);
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.focused_index(), 0);
    ASSERT_EQ(candidate_window.size(), 2);  // the t13n list is hidden.
    EXPECT_EQ(candidate_window.position(), 0);
    EXPECT_EQ(candidate_window.candidate(0).value(), kKamabokono);
    EXPECT_EQ(candidate_window.candidate(1).value(), "カマボコの");
    EXPECT_EQ(candidate_window.candidate_size(), 2);
  }

  // Test for segment motion. [SegmentFocusLeft] at the head of segments.
  // http://b/2990134
  // Focus changing at the tail of segments to right,
  // and at the head of segments to left, should work.
  converter.SegmentFocusLeft();
  {
    EXPECT_EQ(GetSegmentIndex(converter), 1);
    EXPECT_FALSE(IsCandidateListVisible(converter));
    converter.SetCandidateListVisible(true);
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.focused_index(), 0);
    ASSERT_EQ(candidate_window.size(), 2);  // the t13n list is hidden.
    EXPECT_EQ(candidate_window.position(), 5);
    EXPECT_EQ(candidate_window.candidate(0).value(), "陰謀");
    EXPECT_EQ(candidate_window.candidate(1).value(), "印房");
    EXPECT_EQ(candidate_window.candidate_size(), 2);
  }

  // Test for segment motion. [SegmentFocusRight] at the tail of segments.
  // http://b/2990134
  // Focus changing at the tail of segments to right,
  // and at the head of segments to left, should work.
  converter.SegmentFocusRight();
  {
    EXPECT_FALSE(IsCandidateListVisible(converter));
    converter.SetCandidateListVisible(true);
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

    commands::Output output;
    EXPECT_EQ(GetSegmentIndex(converter), 0);
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.focused_index(), 0);
    ASSERT_EQ(candidate_window.size(), 2);  // the t13n list is hidden.
    EXPECT_EQ(candidate_window.position(), 0);
    EXPECT_EQ(candidate_window.candidate(0).value(), kKamabokono);
    EXPECT_EQ(candidate_window.candidate(1).value(), "カマボコの");
    EXPECT_EQ(candidate_window.candidate_size(), 2);
  }

  // Test for candidate motion. [CandidateNext]
  converter.SegmentFocusRight();  // Focus to the last segment.
  EXPECT_EQ(GetSegmentIndex(converter), 1);
  converter.CandidateNext(*composer_, Context::default_instance());
  expected_indices[1] += 1;
  {
    EXPECT_TRUE(IsCandidateListVisible(converter));
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.focused_index(), 1);
    ASSERT_EQ(candidate_window.size(), 2);  // the t13n list is hidden.
    EXPECT_EQ(candidate_window.position(), 5);
    EXPECT_EQ(candidate_window.candidate(0).value(), "陰謀");
    EXPECT_EQ(candidate_window.candidate(1).value(), "印房");
    EXPECT_EQ(candidate_window.candidate_size(), 2);

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment(0).value(), kKamabokono);
    EXPECT_EQ(conversion.segment(1).value(), "印房");
  }

  // Leaving the segment promotes 印房 internally. Returning restores its
  // original row, so committing immediately still selects ID 1.
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 1, 1))
      .WillOnce(FixSegmentValue);
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 0))
      .WillOnce(FixSegmentValue);
  EXPECT_CALL(*mock_converter,
              CommitConversionSegments(_, ::testing::ElementsAre(0, 1)))
      .WillOnce(Return(true));
  converter.SegmentFocusLeftEdge();
  {
    EXPECT_EQ(GetSegmentIndex(converter), 0);
    EXPECT_FALSE(IsCandidateListVisible(converter));
    EXPECT_EQ(GetSegments(converter).conversion_segment(1).candidate(0).value,
              "印房");
    converter.SegmentFocusLast();
    EXPECT_EQ(GetSegmentIndex(converter), 1);
    EXPECT_FALSE(IsCandidateListVisible(converter));
    converter.SetCandidateListVisible(true);

    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.focused_index(), 1);
    ASSERT_EQ(candidate_window.size(), 2);  // the t13n list is hidden.
    EXPECT_EQ(candidate_window.position(), 5);
    ASSERT_EQ(candidate_window.candidate_size(), 2);
    EXPECT_EQ(candidate_window.candidate(0).value(), "陰謀");
    EXPECT_EQ(candidate_window.candidate(1).value(), "印房");
    EXPECT_EQ(GetCandidateList(converter).focused_id(), 1);
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment(0).value(), kKamabokono);
    EXPECT_EQ(conversion.segment(1).value(), "印房");
  }

  converter.Commit(*composer_, Context::default_instance());
  expected_indices.clear();
  {
    composer_->Reset();
    EXPECT_FALSE(IsCandidateListVisible(converter));
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_result());
    EXPECT_FALSE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Result& result = output.result();
    EXPECT_EQ(result.value(), "かまぼこの印房");
    EXPECT_EQ(result.key(), "かまぼこのいんぼう");
    EXPECT_FALSE(converter.IsActive());
  }
}

TEST_F(EngineConverterTest, MissingCandidateIdPreservesSuggestionAndPrediction) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "あい", "愛");
  composer_->InsertCharacterPreedit("あい");
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  ASSERT_TRUE(converter.Suggest(*composer_, Context::default_instance()));

  const auto check_missing = [&] {
    commands::Output before, after;
    converter.FillOutput(*composer_, &before);
    EXPECT_FALSE(converter.CandidateMoveToId(99, *composer_));
    converter.FillOutput(*composer_, &after);
    // EXPECT_PROTO_EQ recurses into unset CandidateWindow.sub_candidate_window.
    EXPECT_EQ(before.SerializeAsString(), after.SerializeAsString());
  };
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 0))
      .WillOnce(Return(true));
  check_missing();
  ASSERT_TRUE(converter.CheckState(EngineConverterInterface::SUGGESTION));
  ASSERT_TRUE(converter.CandidateMoveToId(0, *composer_));
  ASSERT_TRUE(converter.CheckState(EngineConverterInterface::PREDICTION));
  check_missing();
}

TEST_F(EngineConverterTest, RestoreDeduplicatedSelectionAfterPartialCommit) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "この", "この");
  AddSegmentWithSingleCandidate(&segments, "はし", "橋");
  Segment* second = segments.mutable_conversion_segment(1);
  for (const char* value : {"橋", "箸", "端"}) {
    auto* candidate = second->add_candidate();
    candidate->key = candidate->content_key = "はし";
    candidate->value = candidate->content_value = value;
  }
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  composer_->InsertCharacterPreedit("このはし");
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  // The duplicate 橋 is hidden, so the second row (箸) has ID 2.
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 0))
      .WillOnce(FixSegmentValue);
  converter.SegmentFocusRight();
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 1, 2))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 1, 2))
      .WillOnce(FixSegmentValue);
  converter.SegmentFocusLeft();

  // Committing この brings the focus back to はし at a new segment index.
  EXPECT_CALL(*mock_converter, CommitSegments(_, ::testing::ElementsAre(0)))
      .WillOnce([](Segments* segments, absl::Span<const int>) {
        segments->mutable_conversion_segment(0)->set_segment_type(
            Segment::SUBMITTED);
        return true;
      });
  size_t consumed = 0;
  converter.CommitFirstSegment(*composer_, Context::default_instance(),
                               &consumed);
  EXPECT_EQ(consumed, 2);
  EXPECT_EQ(GetSegmentIndex(converter), 0);
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_EQ(GetCandidateList(converter).focused_id(), 2);
  converter.SetCandidateListVisible(true);
  // A missing ID must preserve the pending result and the remaining choice.
  EXPECT_FALSE(converter.CandidateMoveToId(99, *composer_));
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_EQ(output.result().value(), "この");
  ASSERT_EQ(output.preedit().segment_size(), 1);
  EXPECT_EQ(output.preedit().segment(0).value(), "箸");
  const auto& window = output.candidate_window();
  ASSERT_EQ(window.candidate_size(), 3);
  EXPECT_EQ(window.focused_index(), 1);
  EXPECT_EQ(window.candidate(0).value(), "橋");
  EXPECT_EQ(window.candidate(1).value(), "箸");
  EXPECT_EQ(window.candidate(1).id(), 2);
  EXPECT_EQ(window.candidate(2).value(), "端");
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 3))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());
  EXPECT_EQ(GetCandidateList(converter).focused_index(), 2);

  // The duplicate 橋 still resolves to its original row.
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 0))
      .WillOnce(Return(true));
  EXPECT_TRUE(converter.CandidateMoveToId(1, *composer_));
  EXPECT_EQ(GetCandidateList(converter).focused_id(), 0);
  EXPECT_FALSE(IsCandidateListVisible(converter));
}

TEST_F(EngineConverterTest, PrefixCommitReidentifiesTheRemainingChoice) {
  enum class Suffix {
    kUnchanged,
    kReordered,
    kLost,
    kChangedReading,
    kChangedSplit,
    kAliased,
    kChangedLearningBoundary,
  };
  using Commit = EngineConverterInterface::ConversionCommit;
  for (bool live : {false, true}) {
    for (Suffix suffix : {Suffix::kUnchanged, Suffix::kReordered, Suffix::kLost,
                          Suffix::kChangedReading, Suffix::kChangedSplit,
                          Suffix::kAliased, Suffix::kChangedLearningBoundary}) {
      SCOPED_TRACE(::testing::Message()
                   << live << '/' << static_cast<int>(suffix));
      config_->set_use_live_conversion(live);
      auto mock_converter = std::make_shared<MockConverter>();
      EngineConverter converter(mock_converter, request_, config_);
      Segments before;
      AddSegmentWithSingleCandidate(&before, "こ", "この");
      auto* prefix = before.mutable_conversion_segment(0)->mutable_candidate(0);
      prefix->key = prefix->content_key = "この";
      prefix->converted_segment_count = 2;
      AddSegmentWithSingleCandidate(&before, "の", "の");
      AddSegmentWithSingleCandidate(&before, "はし", "橋");
      auto* right = before.mutable_conversion_segment(2);
      auto* single = right->add_candidate();
      single->key = single->content_key = "はし";
      single->value = single->content_value = "箸";
      auto* span = right->add_candidate();
      span->key = span->content_key = "はしを";
      span->value = span->content_value = "箸";
      span->converted_segment_count = 2;
      auto* alternative = right->push_back_candidate();
      *alternative = *span;
      alternative->attributes |= converter::Attribute::USER_DICTIONARY;
      AddSegmentWithSingleCandidate(&before, "を", "を");
      before.set_resized(true);

      EXPECT_CALL(*mock_converter, StartConversion(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(before), Return(true)));
      composer_->Reset();
      composer_->InsertCharacterPreedit("このはしを");
      ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
      EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 0))
          .WillOnce(FixSegmentValue);
      converter.SegmentFocusRight();
      ASSERT_EQ(GetSegmentIndex(converter), 2);
      EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 2, 2))
          .WillOnce(Return(true));
      ASSERT_TRUE(converter.CandidateMoveToId(2, *composer_));
      ASSERT_EQ(GetSegmentSpan(converter, 2), 2);

      EXPECT_CALL(*mock_converter, CommitSegments(_, ::testing::ElementsAre(0)))
          .WillOnce([&](Segments* segments, absl::Span<const int>) {
            auto* committed = segments->mutable_conversion_segment(0);
            committed->set_segment_type(Segment::SUBMITTED);
            committed->set_key("この");
            segments->erase_segment(1);
            auto* remaining = segments->mutable_conversion_segment(0);
            switch (suffix) {
              case Suffix::kUnchanged:
                break;
              case Suffix::kReordered:
                remaining->move_candidate(2, 1);
                break;
              case Suffix::kLost:
                remaining->erase_candidate(2);
                break;
              case Suffix::kChangedReading:
                segments->mutable_conversion_segment(1)->set_key("が");
                break;
              case Suffix::kChangedSplit:
                remaining->set_key("は");
                segments->mutable_conversion_segment(1)->set_key("しを");
                break;
              case Suffix::kAliased:
                remaining->move_candidate(3, 2);
                break;
              case Suffix::kChangedLearningBoundary:
                remaining->mutable_candidate(2)->inner_segment_boundary = {
                    *converter::EncodeLengths(9, 3, 9, 3)};
                break;
            }
            return true;
          });
      size_t consumed = 0;
      ASSERT_EQ(converter.CommitFirstSegment(
                    *composer_, Context::default_instance(), &consumed),
                Commit::kCommitted);
      EXPECT_EQ(consumed, 2);
      EXPECT_EQ(GetSegmentIndex(converter), 0);
      const bool retained =
          suffix == Suffix::kUnchanged || suffix == Suffix::kReordered;
      EXPECT_EQ(GetSegmentSpan(converter, 0), retained ? 2 : 1);
      converter.SetCandidateListVisible(true);
      commands::Output output;
      converter.FillOutput(*composer_, &output);
      EXPECT_EQ(output.result().value(), "この");
      ASSERT_EQ(output.preedit().segment_size(), retained ? 1 : 2);
      EXPECT_EQ(output.preedit().segment(0).value(), retained ? "箸" : "橋");
      if (retained || !live) continue;

      // The lost selection must not reappear when a later conversion again
      // offers a same-looking candidate.
      Segments next = before;
      next.erase_segments(0, 2);
      AddSegmentWithSingleCandidate(&next, "い", "い");
      composer_->DeleteRange(0, consumed);
      composer_->InsertCharacterPreedit("い");
      EXPECT_CALL(*mock_converter, StartConversion(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(next), Return(true)));
      converter.CancelForLiveEditing();
      ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
      EXPECT_EQ(GetSegments(converter).conversion_segment(0).candidate(0).value,
                "橋");
    }
  }
}

TEST_F(EngineConverterTest,
       PrefixCommitsKeepTheSameTransliterationOnTheSameReading) {
  using Commit = EngineConverterInterface::ConversionCommit;
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    config_->set_use_live_conversion(live);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    Segments before;
    AddSegmentWithSingleCandidate(&before, "あ", "亜");
    AddSegmentWithSingleCandidate(&before, "はし", "橋");
    AddSegmentWithSingleCandidate(&before, "はし", "端");
    composer_->Reset();
    composer_->InsertCharacterPreedit("あはしはし");
    FillT13Ns(&before, composer_.get());
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(before), Return(true)));
    ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
    EXPECT_CALL(*mock_converter, CommitSegmentValue(_, _, 0))
        .WillRepeatedly(FixSegmentValue);
    converter.SegmentFocusRight();
    converter.SegmentFocusRight();
    const int katakana = -1 - transliteration::FULL_KATAKANA;
    EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 2, katakana))
        .WillOnce(Return(true));
    ASSERT_TRUE(converter.CandidateMoveToId(katakana, *composer_));
    EXPECT_CALL(*mock_converter, CommitSegments(_, ::testing::ElementsAre(0)))
        .Times(2)
        .WillRepeatedly([](Segments* segments, absl::Span<const int>) {
          segments->mutable_conversion_segment(0)->set_segment_type(
              Segment::SUBMITTED);
          return true;
        });

    for (int expected_focus : {1, 0}) {
      size_t consumed = 0;
      ASSERT_EQ(converter.CommitFirstSegment(
                    *composer_, Context::default_instance(), &consumed),
                Commit::kCommitted);
      EXPECT_EQ(consumed, expected_focus == 1 ? 1 : 2);
      composer_->DeleteRange(0, consumed);
      EXPECT_EQ(GetSegmentIndex(converter), expected_focus);
      EXPECT_EQ(GetCandidateList(converter).focused_id(), katakana);
      commands::Output output;
      converter.FillOutput(*composer_, &output);
      EXPECT_EQ(output.result().value(), expected_focus == 1 ? "亜" : "橋");
      ASSERT_EQ(output.preedit().segment_size(), expected_focus + 1);
      EXPECT_EQ(output.preedit().segment(expected_focus).key(), "はし");
      EXPECT_EQ(output.preedit().segment(expected_focus).value(), "ハシ");
    }
  }
}

TEST_F(EngineConverterTest, KeepLinkedNumberAndKanaOnFirstPageAfterFocusChange) {
  request_->set_candidate_page_size(3);
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "いち", "一");
  segments.mutable_conversion_segment(0)->add_candidate()->value = "１";
  AddSegmentWithSingleCandidate(&segments, "に", "二");
  for (const char* value : {"に", "ニ", "2", "２"}) {
    segments.mutable_conversion_segment(1)->add_candidate()->value = value;
  }
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  composer_->InsertCharacterPreedit("いちに");
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 0))
      .WillOnce(FixSegmentValue);
  converter.SegmentFocusRight();
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 1, 3))
      .WillOnce(Return(true));
  ASSERT_TRUE(converter.CandidateMoveToId(3, *composer_));  // 2
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 1, 3))
      .WillOnce(FixSegmentValue);
  converter.SegmentFocusLeft();

  // Choosing １ also promotes ２, pushing the kana onto the second page.
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce([](Segments* segments, size_t, int) {
        segments->mutable_conversion_segment(1)->move_candidate(4, 0);
        return true;
      });
  converter.CandidateNext(*composer_, Context::default_instance());
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 1))
      .WillOnce(FixSegmentValue);
  converter.SegmentFocusRight();
  converter.SetCandidateListVisible(true);
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  ASSERT_EQ(output.preedit().segment_size(), 2);
  EXPECT_EQ(output.preedit().segment(0).value(), "１");
  EXPECT_EQ(output.preedit().segment(1).value(), "２");
  const auto& window = output.candidate_window();
  ASSERT_EQ(window.candidate_size(), 3);
  EXPECT_EQ(window.focused_index(), 0);
  EXPECT_EQ(window.candidate(0).value(), "２");
  EXPECT_EQ(window.candidate(1).value(), "に");
  EXPECT_EQ(window.candidate(2).value(), "ニ");
}

TEST_F(EngineConverterTest, ClassifyCommittedConversionChoice) {
  using Choice = ConversionOptions::Choice;
  enum class Action {
    kDisplay,
    kInvalid,
    kFirst,
    kHighlightSurface,
    kSelectSurface,
    kReplace,
    kChanged,
    kPrivate
  };
  for (bool live : {false, true}) {
    for (Action action :
         {Action::kDisplay, Action::kInvalid, Action::kFirst,
          Action::kHighlightSurface, Action::kSelectSurface, Action::kReplace,
          Action::kChanged, Action::kPrivate}) {
      SCOPED_TRACE(::testing::Message() << live << '/' << int(action));
      config_->set_use_live_conversion(live);
      config_->set_incognito_mode(action == Action::kPrivate);
      auto mock = std::make_shared<MockConverter>();
      EngineConverter converter(mock, request_, config_);
      Segments segments;
      AddSegmentWithSingleCandidate(&segments, "新しい", "新しい");
      segments.mutable_segment(0)->set_segment_type(Segment::HISTORY);
      AddSegmentWithSingleCandidate(&segments, "きかい", "機械");
      const bool surface = action == Action::kHighlightSurface ||
                           action == Action::kSelectSurface;
      if (surface) {
        auto* top =
            segments.mutable_conversion_segment(0)->mutable_candidate(0);
        top->automatic_surface = true;
        top->attributes |= converter::Attribute::NO_LEARNING;
      }
      auto* other = segments.mutable_conversion_segment(0)->add_candidate();
      other->key = other->content_key = "きかい";
      other->value = other->content_value = "機会";
      EXPECT_CALL(*mock, StartConversion(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
      composer_->Reset();
      composer_->InsertCharacterPreedit("きかい");
      ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
      converter.SetCandidateListVisible(true);
      if (action == Action::kInvalid) {
        EXPECT_FALSE(converter.CandidateMoveToId(999, *composer_));
      } else if (action != Action::kDisplay) {
        const int id = (action == Action::kFirst || surface) ? 0 : 1;
        EXPECT_CALL(*mock, FocusSegmentValue(_, 0, id)).WillOnce(Return(true));
        ASSERT_TRUE(converter.CandidateMoveToId(
            id, *composer_, action != Action::kHighlightSurface));
      }
      EXPECT_CALL(*mock, CommitConversionSegments(_, _))
          .WillOnce([&](Segments* current, absl::Span<const int> ids) {
            auto* segment = current->mutable_conversion_segment(0);
            segment->move_candidate(ids.front(), 0);
            segment->set_segment_type(Segment::FIXED_VALUE);
            if (action == Action::kChanged) {
              segment->mutable_candidate(0)->value = "器械";
            }
            return true;
          });
      EXPECT_CALL(*mock, FinishConversion(_, _))
          .WillOnce([&](const ConversionRequest& request, Segments*) {
            const auto choice = request.options().conversion_choice;
            switch (action) {
              case Action::kDisplay:
              case Action::kInvalid:
              case Action::kHighlightSurface:
              case Action::kFirst:
                EXPECT_EQ(choice, Choice::kAccepted);
                break;
              case Action::kSelectSurface:
              case Action::kReplace:
                EXPECT_EQ(choice, Choice::kReplaced);
                break;
              case Action::kChanged:
              case Action::kPrivate:
                EXPECT_EQ(choice, Choice::kNone);
                break;
            }
          });
      EXPECT_EQ(converter.Commit(*composer_, Context::default_instance()),
                EngineConverterInterface::ConversionCommit::kCommitted);
    }
  }
}

TEST_F(EngineConverterTest, ExplicitFirstChoiceEndsAtConversionCancel) {
  for (bool live : {false, true}) {
    for (bool correction : {false, true}) {
      SCOPED_TRACE(::testing::Message() << live << '/' << correction);
      // The setting is not what the converter goes by.
      config_->set_use_live_conversion(!live);
      auto mock_converter = std::make_shared<MockConverter>();
      EngineConverter converter(mock_converter, request_, config_);
      converter.SetConfig(config_, live);
      Segments segments;
      const std::string reading = correction ? "きかあ" : "きかい";
      AddSegmentWithSingleCandidate(&segments, reading, "機会");
      if (correction) {
        auto* top =
            segments.mutable_conversion_segment(0)->mutable_candidate(0);
        top->reading_correction =
            converter::Candidate::ReadingCorrection::kTyping;
        top->corrected_reading = "きかい";
      }
      EXPECT_CALL(*mock_converter, StartConversion(_, _))
          .Times(2)
          .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));
      composer_->Reset();
      composer_->InsertCharacterPreedit(reading);
      const auto reranked = [&] {
        const auto& top =
            GetSegments(converter).conversion_segment(0).candidate(0);
        return (top.attributes & converter::Attribute::RERANKED) != 0;
      };
      ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
      converter.SetCandidateListVisible(true);
      commands::Output output;
      converter.FillOutput(*composer_, &output);
      ASSERT_GT(output.candidate_window().candidate_size(), 0);
      EXPECT_EQ(output.candidate_window().candidate(0).value(), "機会");
      EXPECT_FALSE(converter.HasLiveChoices());
      EXPECT_FALSE(reranked());
      EXPECT_FALSE(converter.CandidateMoveToId(999, *composer_));
      EXPECT_FALSE(converter.HasLiveChoices());
      EXPECT_FALSE(reranked());

      EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 0))
          .WillOnce(Return(true));
      ASSERT_TRUE(converter.CandidateMoveToId(0, *composer_));
      EXPECT_EQ(converter.HasLiveChoices(), live);
      EXPECT_EQ(reranked(), correction);

      converter.Cancel();
      EXPECT_FALSE(converter.HasLiveChoices());
      ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
      EXPECT_FALSE(converter.HasLiveChoices());
      EXPECT_FALSE(reranked());
    }
  }
}

TEST_F(EngineConverterTest, LiveEditsFollowTheGivenLiveConversion) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    config_->set_use_live_conversion(!live);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    converter.SetConfig(config_, live);
    Segments segments;
    AddSegmentWithSingleCandidate(&segments, "きかい", "機会");
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    composer_->Reset();
    composer_->InsertCharacterPreedit("きかい");
    ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));

    Segments resized;
    AddSegmentWithSingleCandidate(&resized, "きか", "気化");
    AddSegmentWithSingleCandidate(&resized, "い", "胃");
    EXPECT_CALL(*mock_converter, ResizeSegments(_, _, 0, _))
        .WillOnce(DoAll(SetArgPointee<0>(resized), Return(true)));
    converter.SegmentWidthShrink(*composer_, Context::default_instance());
    EXPECT_EQ(converter.HasLiveEdits(), live);

    // Turning it off forgets them, whatever the setting is.
    config_->set_use_live_conversion(true);
    converter.SetConfig(config_, false);
    EXPECT_FALSE(converter.HasLiveEdits());
  }
}

TEST_F(EngineConverterTest, LinkedNumberWidthKeepsItsOwnProvenanceAndCoverage) {
  enum class Link { kWidth, kRefreshTheSameValue, kSpansAnotherSegment };
  for (Link link :
       {Link::kWidth, Link::kRefreshTheSameValue, Link::kSpansAnotherSegment}) {
    for (bool selected_right : {false, true}) {
      SCOPED_TRACE(::testing::Message()
                   << static_cast<int>(link) << '/' << selected_right);
      config_->set_use_live_conversion(false);
      auto mock_converter = std::make_shared<MockConverter>();
      EngineConverter converter(mock_converter, request_, config_);
      converter.SetConfig(config_, /*live_conversion=*/true);
      Segments segments;
      AddSegmentWithSingleCandidate(&segments, "いち", "一");
      AddSegmentWithSingleCandidate(&segments, "に", "2");
      AddSegmentWithSingleCandidate(&segments, "い", "位");
      auto* left = segments.mutable_conversion_segment(0)->add_candidate();
      left->key = left->content_key = "いち";
      left->value = left->content_value = "１";
      auto* right = segments.mutable_conversion_segment(1)->add_candidate();
      right->key = right->content_key = "に";
      right->value = right->content_value = "２";
      right->attributes |=
          converter::Attribute::RERANKED;  // An earlier choice.
      if (link == Link::kSpansAnotherSegment) {
        right->converted_segment_count = 2;
        right->key = right->content_key = "にい";
      }
      EXPECT_CALL(*mock_converter, StartConversion(_, _))
          .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));
      composer_->Reset();
      composer_->InsertCharacterPreedit("いちにい");
      ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
      EXPECT_CALL(*mock_converter, CommitSegmentValue(_, _, _))
          .WillRepeatedly(FixSegmentValue);
      if (selected_right) {
        converter.SegmentFocusRight();
        EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 1, 0))
            .WillOnce(Return(true));
        ASSERT_TRUE(converter.CandidateMoveToId(
            0, *composer_));  // Explicitly choose 2.
        converter.SegmentFocusLeft();
      }
      EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
          .WillOnce([&](Segments* result, size_t, int) {
            if (link != Link::kRefreshTheSameValue) {
              result->mutable_conversion_segment(1)->move_candidate(1, 0);
            }
            return true;
          });
      ASSERT_TRUE(converter.CandidateMoveToId(1, *composer_));

      const auto check = [&] {
        return converter.ConvertForCheck(
            *composer_, Context::default_instance(),
            converter.conversion_preferences(), nullptr, nullptr);
      };
      const auto checked = check();
      ASSERT_TRUE(checked.has_value());
      EXPECT_EQ(checked->value, link == Link::kWidth ? "１２位" : "１2位");
      ASSERT_EQ(checked->segments.size(), 3);
      EXPECT_TRUE(checked->checked_heads.empty());  // Explicit live choice.
      ASSERT_EQ(checked->user_ranges.size(),
                selected_right && link != Link::kWidth ? 2 : 1);
      EXPECT_EQ(checked->user_ranges[0].first, 0);
      EXPECT_EQ(checked->user_ranges[0].second, 1);
      ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
      if (link == Link::kWidth) {
        const Segment& after = GetSegments(converter).conversion_segment(1);
        EXPECT_EQ(after.segment_type(), Segment::FIXED_BOUNDARY);
        EXPECT_EQ(
            after.candidate(0).attributes & converter::Attribute::RERANKED, 0);
        EXPECT_EQ(after.candidate(0).effective_converted_segment_count(), 1);

        converter.SegmentFocusRight();
        EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 1, 0))
            .WillOnce(Return(true));
        ASSERT_TRUE(
            converter.CandidateMoveToId(0, *composer_));  // Now ２ is explicit.
        const auto reselected = check();
        ASSERT_TRUE(reselected.has_value());
        EXPECT_EQ(reselected->value, "１２位");
        ASSERT_EQ(reselected->user_ranges.size(), 2);
        EXPECT_EQ(reselected->user_ranges[1].first, 1);
        EXPECT_EQ(reselected->user_ranges[1].second, 2);
      }
    }
  }
}

TEST_F(EngineConverterTest, LinkedNumberWidthDoesNotRetireAManualBoundary) {
  config_->set_use_live_conversion(true);
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments initial;
  AddSegmentWithSingleCandidate(&initial, "いち", "一");
  auto* full_left = initial.mutable_conversion_segment(0)->add_candidate();
  full_left->key = full_left->content_key = "いち";
  full_left->value = full_left->content_value = "１";
  AddSegmentWithSingleCandidate(&initial, "にい", "二位");

  Segments divided = initial;
  auto* right = divided.mutable_conversion_segment(1);
  right->set_key("に");
  right->mutable_candidate(0)->key = right->mutable_candidate(0)->content_key =
      "に";
  right->mutable_candidate(0)->value =
      right->mutable_candidate(0)->content_value = "2";
  auto* narrow = right->add_candidate();
  narrow->key = narrow->content_key = "に";
  narrow->value = narrow->content_value = "２";
  auto* wide = right->add_candidate();
  wide->key = wide->content_key = "にい";
  wide->value = wide->content_value = "２";
  wide->converted_segment_count = 2;
  AddSegmentWithSingleCandidate(&divided, "い", "位");

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(initial), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(divided), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(divided), Return(true)));
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, _, _))
      .WillRepeatedly(FixSegmentValue);
  EXPECT_CALL(*mock_converter,
              ResizeSegments(_, _, 1, ::testing::ElementsAre(1)))
      .WillOnce([&](Segments* segments, const ConversionRequest&, size_t,
                    absl::Span<const uint8_t>) {
        *segments = divided;
        segments->set_resized(true);
        return true;
      });
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce([](Segments* segments, size_t, int) {
        segments->mutable_conversion_segment(1)->move_candidate(1, 0);
        return true;
      });
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 1, _))
      .WillRepeatedly(Return(true));
  composer_->InsertCharacterPreedit("いちにい");
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  converter.SegmentFocusRight();
  converter.SegmentWidthShrink(
      *composer_,
      Context::default_instance());  // Only the right boundary is manual.
  converter.SegmentFocusLeft();
  ASSERT_TRUE(converter.CandidateMoveToId(1, *composer_));  // １ links ２.

  for (bool reselect : {false, true}) {
    SCOPED_TRACE(reselect);
    converter.CancelForLiveEditing();
    ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
    EXPECT_FALSE(GetSegments(converter).resized());
    converter.SegmentFocusRight();
    const auto& segment = GetSegments(converter).conversion_segment(1);
    ASSERT_EQ(segment.key(), "に");
    ASSERT_EQ(segment.candidate(0).value, "２");
    ASSERT_EQ(GetSegmentSpan(converter, 1), 1);
    if (!reselect) {
      ASSERT_TRUE(
          converter.CandidateMoveToId(0, *composer_));  // Same raw extent.
    } else {
      std::optional<int> id;
      for (int i = 0; i < segment.candidates_size(); ++i) {
        if (segment.candidate(i).value == "２" &&
            segment.candidate(i).effective_converted_segment_count() == 2) {
          id = i;
          break;
        }
      }
      ASSERT_TRUE(id.has_value());
      ASSERT_TRUE(converter.CandidateMoveToId(*id, *composer_));
      EXPECT_EQ(GetSegmentSpan(converter, 1), 2);
    }
  }
}

TEST_F(EngineConverterTest, RestoreHiddenTransliterationAfterFocusChange) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  SetKamaboko(&segments);
  InsertASCIISequence("kamabokonoinbou", composer_.get());
  FillT13Ns(&segments, composer_.get());
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  constexpr int kRomanId = -1 - transliteration::HALF_ASCII;
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, kRomanId))
      .WillOnce(Return(true));
  ASSERT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::HALF_ASCII));
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, kRomanId))
      .WillOnce(FixSegmentValue);
  converter.SegmentFocusRight();
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 1, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 1, 1))
      .WillOnce(FixSegmentValue);
  converter.SegmentFocusLeft();

  // F10 stays selected without introducing an extra row in the visible list.
  EXPECT_EQ(GetCandidateList(converter).focused_id(), kRomanId);
  ASSERT_FALSE(IsCandidateListVisible(converter));
  EXPECT_CALL(*mock_converter, AddSuppressionEntry(_, _)).Times(0);
  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, _, _)).Times(0);
  EXPECT_FALSE(converter.DeleteOrSuppressCandidate(std::nullopt));
  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, 0, kRomanId))
      .WillOnce(Return(false));
  EXPECT_FALSE(converter.DeleteCandidateFromHistory(std::nullopt));

  converter.SetCandidateListVisible(true);
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  ASSERT_EQ(output.preedit().segment_size(), 2);
  EXPECT_EQ(output.preedit().segment(0).value(), "kamabokono");
  EXPECT_EQ(output.preedit().segment(1).value(), "印房");
  const auto& window = output.candidate_window();
  EXPECT_FALSE(window.has_focused_index());
  ASSERT_EQ(window.candidate_size(), 2);
  EXPECT_EQ(window.candidate(0).value(), "かまぼこの");
  EXPECT_EQ(window.candidate(1).value(), "カマボコの");

  // A hidden transliteration still has a valid negative ID.
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, kRomanId))
      .WillOnce(Return(true));
  ASSERT_TRUE(converter.CandidateMoveToId(kRomanId, *composer_));
  EXPECT_EQ(GetCandidateList(converter).focused_id(), kRomanId);
  converter.SetCandidateListVisible(true);

  // Previous selects the last visible row. The other segment keeps 印房.
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidatePrev();
  EXPECT_CALL(*mock_converter,
              CommitConversionSegments(_, ::testing::ElementsAre(1, 0)))
      .WillOnce(Return(true));
  converter.Commit(*composer_, Context::default_instance());
  EXPECT_EQ(GetResult(converter).value(), "カマボコの印房");
}

TEST_F(EngineConverterTest, Transliterations) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterKeyAndPreedit("h", "く");
  composer_->InsertCharacterKeyAndPreedit("J", "ま");

  Segments segments;
  {  // Initialize segments.
    Segment* segment = segments.add_segment();
    segment->set_key("くま");
    segment->add_candidate()->value = "クマー";
  }
  FillT13Ns(&segments, composer_.get());
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  std::vector<int> expected_indices;
  expected_indices.push_back(0);
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  // The t13n list is hidden: the next candidate after the only one is that
  // one again, and the window shows it alone.
  converter.CandidateNext(*composer_, Context::default_instance());
  EXPECT_TRUE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  converter.CandidatePrev();
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_FALSE(output.has_result());
  EXPECT_TRUE(output.has_preedit());
  ASSERT_TRUE(output.has_candidate_window());
  {
    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.size(), 1);
    ASSERT_EQ(candidate_window.candidate_size(), 1);
    EXPECT_EQ(candidate_window.focused_index(), 0);
    EXPECT_EQ(candidate_window.candidate(0).value(), "クマー");
    EXPECT_FALSE(candidate_window.has_sub_candidate_window());
  }

  // F7 still picks a kind there: it is shown, with no row focused.
  EXPECT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::FULL_KATAKANA));
  output.Clear();
  converter.FillOutput(*composer_, &output);
  EXPECT_EQ(output.preedit().segment(0).value(), "クマ");
  converter.SetCandidateListVisible(true);
  output.Clear();
  converter.FillOutput(*composer_, &output);
  ASSERT_TRUE(output.has_candidate_window());
  EXPECT_EQ(output.candidate_window().size(), 1);
  EXPECT_FALSE(output.candidate_window().has_focused_index());
  EXPECT_FALSE(output.candidate_window().has_sub_candidate_window());

  // From there, the next candidate is the first of the list, and so is the
  // previous one, the last.
  converter.CandidateNext(*composer_, Context::default_instance());
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  EXPECT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::FULL_KATAKANA));
  converter.CandidatePrev();
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
}

TEST_F(EngineConverterTest, T13NWithResegmentation) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  {
    Segments segments;
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    CHECK(segment);
    segment->set_key("かまぼこの");
    candidate = segment->add_candidate();
    CHECK(candidate);
    candidate->value = "かまぼこの";

    segment = segments.add_segment();
    CHECK(segment);
    segment->set_key("いんぼう");
    candidate = segment->add_candidate();
    CHECK(candidate);
    candidate->value = "いんぼう";

    InsertASCIISequence("kamabokonoinbou", composer_.get());
    FillT13Ns(&segments, composer_.get());
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  std::vector<int> expected_indices = {0, 0};
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  // Test for segment motion. [SegmentFocusRight]
  converter.SegmentFocusRight();
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  // Shrink segment
  {
    Segments segments;
    Segment* segment;
    converter::Candidate* candidate;

    segments.Clear();
    segment = segments.add_segment();

    segment->set_key("かまぼこの");
    candidate = segment->add_candidate();
    candidate->value = "かまぼこの";
    candidate = segment->add_candidate();
    candidate->value = "カマボコの";

    segment = segments.add_segment();
    segment->set_key("いんぼ");
    candidate = segment->add_candidate();
    candidate->value = "インボ";

    segment = segments.add_segment();
    segment->set_key("う");
    candidate = segment->add_candidate();
    candidate->value = "ウ";

    FillT13Ns(&segments, composer_.get());
    EXPECT_CALL(*mock_converter, ResizeSegments(_, _, _, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
  }
  converter.SegmentWidthShrink(*composer_, Context::default_instance());
  Mock::VerifyAndClearExpectations(&mock_converter);
  expected_indices.push_back(0);
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  // Convert to half katakana. Expected index should be 0.
  converter.ConvertToTransliteration(*composer_, Context::default_instance(),
                                     transliteration::HALF_KATAKANA);
  expected_indices[0] = 0;
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    const commands::Preedit& preedit = output.preedit();
    EXPECT_EQ(preedit.segment_size(), 3);
    EXPECT_EQ(preedit.segment(1).value(), "ｲﾝﾎﾞ");
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }
}

TEST_F(EngineConverterTest, ConvertToHalfWidth) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  std::vector<int> expected_indices;
  composer_->InsertCharacterKeyAndPreedit("a", "あ");
  composer_->InsertCharacterKeyAndPreedit("b", "ｂ");
  composer_->InsertCharacterKeyAndPreedit("c", "ｃ");

  Segments segments;
  {  // Initialize segments.
    Segment* segment = segments.add_segment();
    segment->set_key("あｂｃ");
    segment->add_candidate()->value = "あべし";
  }
  FillT13Ns(&segments, composer_.get());
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(
      converter.ConvertToHalfWidth(*composer_, Context::default_instance()));
  expected_indices.push_back(0);
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  {  // Make sure the output
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "ｱbc");
  }

  // Composition will be transliterated to "ａｂｃ".
  EXPECT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::FULL_ASCII));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  {  // Make sure the output
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "ａｂｃ");
  }

  EXPECT_TRUE(
      converter.ConvertToHalfWidth(*composer_, Context::default_instance()));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  EXPECT_FALSE(IsCandidateListVisible(converter));
  {  // Make sure the output
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "abc");
  }

  EXPECT_TRUE(
      converter.ConvertToHalfWidth(*composer_, Context::default_instance()));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  EXPECT_FALSE(IsCandidateListVisible(converter));
  {  // Make sure the output
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "ABC");
  }
}

TEST_F(EngineConverterTest, ConvertToHalfWidth2) {
  // http://b/2517514
  // ConvertToHalfWidth converts punctuations differently w/ or w/o kana.
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterKeyAndPreedit("q", "ｑ");
  composer_->InsertCharacterKeyAndPreedit(",", "、");
  composer_->InsertCharacterKeyAndPreedit(".", "。");

  Segments segments;
  {  // Initialize segments.
    Segment* segment = segments.add_segment();
    segment->set_key("ｑ、。");
    segment->add_candidate()->value = "q,.";
    segment->add_candidate()->value = "q､｡";
  }
  FillT13Ns(&segments, composer_.get());
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(
      converter.ConvertToHalfWidth(*composer_, Context::default_instance()));
  std::vector<int> expected_indices;
  expected_indices.push_back(0);
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  {  // Make sure the output
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "q､｡");
  }
}

TEST_F(EngineConverterTest, SwitchKanaTypeFromCompositionMode) {
  // Written against upstream Mozc's full-width default for the alphabet.
  const config::ScopedFullWidthAlphanumericRules full_width_alphanumeric;
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterKeyAndPreedit("a", "あ");
  composer_->InsertCharacterKeyAndPreedit("b", "ｂ");
  composer_->InsertCharacterKeyAndPreedit("c", "ｃ");

  Segments segments;
  {  // Initialize segments.
    Segment* segment = segments.add_segment();
    segment->set_key("あｂｃ");
    segment->add_candidate()->value = "あべし";
  }
  FillT13Ns(&segments, composer_.get());
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(
      converter.SwitchKanaType(*composer_, Context::default_instance()));
  std::vector<int> expected_indices = {0};
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  {  // Make sure the output
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "アｂｃ");
  }

  EXPECT_TRUE(
      converter.SwitchKanaType(*composer_, Context::default_instance()));
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "ｱbc");
  }

  EXPECT_TRUE(
      converter.SwitchKanaType(*composer_, Context::default_instance()));
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "あｂｃ");
  }
}

TEST_F(EngineConverterTest, SwitchKanaTypeFromConversionMode) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->EditErase();
  composer_->InsertCharacterKeyAndPreedit("ka", "か");
  composer_->InsertCharacterKeyAndPreedit("n", "ん");
  composer_->InsertCharacterKeyAndPreedit("ji", "じ");

  Segments segments;
  {  // Initialize segments.
    Segment* segment = segments.add_segment();
    segment->set_key("かんじ");
    segment->add_candidate()->value = "漢字";
  }
  FillT13Ns(&segments, composer_.get());
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  std::vector<int> expected_indices = {0};
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  {  // Make sure the output
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "漢字");
  }

  EXPECT_TRUE(
      converter.SwitchKanaType(*composer_, Context::default_instance()));
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "かんじ");
  }

  EXPECT_TRUE(
      converter.SwitchKanaType(*composer_, Context::default_instance()));
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "カンジ");
  }

  EXPECT_TRUE(
      converter.SwitchKanaType(*composer_, Context::default_instance()));
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "ｶﾝｼﾞ");
  }

  EXPECT_TRUE(
      converter.SwitchKanaType(*composer_, Context::default_instance()));
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "かんじ");
  }
}

TEST_F(EngineConverterTest, ResizeSegmentsFailedInSwitchKanaType) {
  const auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  // ResizeSegments() is called when the conversion result has multiple
  // segments. Let the underlying converter return the result with two segments.
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "かな", "カナ");
  AddSegmentWithSingleCandidate(&segments, "たいぷ", "タイプ");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  // Suppose that ResizeSegments() fails for "かな|たいぷ" (UTF8-length is 5).
  static constexpr std::array<const uint8_t, 1> new_sizes_array = {5};
  static constexpr absl::Span<const uint8_t> new_sizes = new_sizes_array;
  EXPECT_CALL(*mock_converter, ResizeSegments(_, _, 0, new_sizes))
      .WillOnce(Return(false));

  // FocusSegmentValue() is called in the last step.
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 0))
      .WillOnce(Return(true));

  // Calling SwitchKanaType() with the above set up doesn't crash.
  EXPECT_TRUE(
      converter.SwitchKanaType(*composer_, Context::default_instance()));
}

TEST_F(EngineConverterTest, CommitFirstSegment) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  SetKamaboko(&segments);
  composer_->InsertCharacterPreedit("かまぼこ");
  FillT13Ns(&segments, composer_.get());
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  const std::string kKamabokono = "かまぼこの";
  const std::string kInbou = "いんぼう";

  composer_->InsertCharacterPreedit(kKamabokono + kInbou);
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  std::vector<int> expected_indices = {0, 0};
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  {  // Check the conversion.
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment(0).value(), kKamabokono);
    EXPECT_EQ(conversion.segment(1).value(), "陰謀");
  }

  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());
  Mock::VerifyAndClearExpectations(&mock_converter);
  expected_indices[0] += 1;
  EXPECT_TRUE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  {  // Check the conversion.
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment(0).value(), "カマボコの");
    EXPECT_EQ(conversion.segment(1).value(), "陰謀");
  }

  {  // Initialization of CommitSegments.
    Segments segments_after_submit;
    Segment* segment = segments_after_submit.add_segment();
    segment->set_key("いんぼう");
    segment->add_candidate()->value = "陰謀";
    segment->add_candidate()->value = "印房";
    EXPECT_CALL(*mock_converter, CommitSegments(_, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
  }
  size_t size;
  converter.CommitFirstSegment(*composer_, Context::default_instance(), &size);
  expected_indices.erase(expected_indices.begin(),
                         expected_indices.begin() + 1);
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_EQ(size, Util::CharsLen(kKamabokono));
  EXPECT_TRUE(converter.IsActive());
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
}

TEST_F(EngineConverterTest, CommitHeadToFocusedSegments) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  const std::string kIberiko = "いべりこ";
  const std::string kNekowo = "ねこを";
  const std::string kItadaita = "いただいた";
  {  // Three segments as the result of conversion.
    Segments segments;
    Segment* segment;
    converter::Candidate* candidate;

    segment = segments.add_segment();
    segment->set_key(kIberiko);
    candidate = segment->add_candidate();
    candidate->value = "イベリコ";

    segment = segments.add_segment();
    segment->set_key(kNekowo);
    candidate = segment->add_candidate();
    candidate->value = "猫を";

    segment = segments.add_segment();
    segment->set_key(kItadaita);
    candidate = segment->add_candidate();
    candidate->value = "頂いた";

    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  composer_->InsertCharacterPreedit(kIberiko + kNekowo + kItadaita);
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  // Here [イベリコ]|猫を|頂いた

  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 0))
      .WillOnce(Return(true));
  converter.SegmentFocusRight();
  // Here イベリコ|[猫を]|頂いた

  {  // Initialization of CommitSegments.
    Segments segments;
    Segment* segment;
    converter::Candidate* candidate;

    segment = segments.add_segment();
    segment->set_key(kItadaita);
    candidate = segment->add_candidate();
    candidate->value = "頂いた";
    EXPECT_CALL(*mock_converter, CommitSegments(_, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
  }
  size_t size;
  converter.CommitHeadToFocusedSegments(*composer_, Context::default_instance(),
                                        &size);
  // Here 頂いた
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_EQ(size, Util::CharsLen(kIberiko + kNekowo));
  EXPECT_TRUE(converter.IsActive());
}

TEST_F(EngineConverterTest, CommitHeadToFocusedSegmentsAtLastSegment) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  SetKamaboko(&segments);
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  const std::string kKamabokono = "かまぼこの";
  const std::string kInbou = "いんぼう";

  composer_->InsertCharacterPreedit(kKamabokono + kInbou);
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  // Here [かまぼこの]|陰謀

  converter.SegmentFocusRight();
  // Here かまぼこの|[陰謀]

  size_t size;
  // All the segments should be committed.
  converter.CommitHeadToFocusedSegments(*composer_, Context::default_instance(),
                                        &size);
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_EQ(size, 0);
  EXPECT_FALSE(converter.IsActive());
}

TEST_F(EngineConverterTest, CommitConvertedBracketPairText) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  const std::string kKakko = "かっこ";

  {  // Initialize segments.
    segments.Clear();
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kKakko);
    candidate = segment->add_candidate();
    candidate->value = "（）";
    candidate->key = kKakko;
    candidate->content_key = kKakko;
    candidate = segment->add_candidate();
    candidate->value = "「」";
    candidate->key = kKakko;
    candidate->content_key = kKakko;
  }

  composer_->InsertCharacterPreedit(kKakko);

  // Suggestion
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  ASSERT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  std::vector<int> expected_indices = {0};
  EXPECT_TRUE(IsCandidateListVisible(converter));
  EXPECT_TRUE(converter.IsActive());

  {  // Check the candidate list.
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::Preedit& preedit = output.preedit();
    EXPECT_EQ(preedit.segment_size(), 1);
    EXPECT_EQ(preedit.segment(0).value(), kKakko);

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.size(), 2);
    EXPECT_EQ(candidate_window.candidate(0).value(), "（）");
    EXPECT_FALSE(candidate_window.has_focused_index());
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }

  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  // FinishConversion is expected to return empty Segments.
  EXPECT_CALL(*mock_converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));

  size_t committed_key_size = 0;
  converter.CommitSuggestionByIndex(1, *composer_, Context::default_instance(),
                                    &committed_key_size);
  expected_indices.clear();
  composer_->Reset();
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_FALSE(converter.IsActive());
  EXPECT_EQ(committed_key_size, EngineConverter::kConsumedAllCharacters);

  {  // Check the result
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_result());
    EXPECT_FALSE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Result& result = output.result();
    EXPECT_EQ(result.value(), "「」");
    EXPECT_EQ(result.key(), kKakko);
    EXPECT_EQ(result.cursor_offset(), -1);
    EXPECT_EQ(GetState(converter), EngineConverterInterface::COMPOSITION);
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }

  EXPECT_FALSE(converter.IsActive());
}

TEST_F(EngineConverterTest, CommitPreedit) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  std::vector<int> expected_indices;
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  composer_->InsertCharacterPreedit(kChars_Aiueo);
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  converter.CommitPreedit(*composer_, Context::default_instance());
  composer_->Reset();
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  {  // Check the result
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_result());
    EXPECT_FALSE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Result& result = output.result();
    EXPECT_EQ(result.value(), kChars_Aiueo);
    EXPECT_EQ(result.key(), kChars_Aiueo);

    EXPECT_EQ(result.tokens_size(), 1);
    EXPECT_EQ(result.tokens(0).key(), kChars_Aiueo);
    EXPECT_EQ(result.tokens(0).value(), kChars_Aiueo);
    EXPECT_EQ(result.tokens(0).lid(), -1);
    EXPECT_EQ(result.tokens(0).rid(), -1);
  }
  EXPECT_FALSE(converter.IsActive());
}

TEST_F(EngineConverterTest, CommitPreeditBracketPairText) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  std::vector<int> expected_indices;
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  composer_->InsertCharacterPreedit("（）");
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  converter.CommitPreedit(*composer_, Context::default_instance());
  composer_->Reset();
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  {  // Check the result
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_result());
    EXPECT_FALSE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Result& result = output.result();
    EXPECT_EQ(result.value(), "（）");
    EXPECT_EQ(result.key(), "（）");
    EXPECT_EQ(result.cursor_offset(), -1);
  }

  EXPECT_FALSE(converter.IsActive());
}

TEST_F(EngineConverterTest, ClearSegmentsBeforeSuggest) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  // Call Suggest() and sets the segments of converter to the following one.
  const Segments& segments = GetSegmentsTest();
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  composer_->InsertCharacterPreedit("てすと");
  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);

  // Then, call Suggest() again. It should be called with brand new segments.
  Segments empty;
  EXPECT_CALL(*mock_converter,
              StartPrediction(_, Pointee(EqualsSegments(empty))))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
}

TEST_F(EngineConverterTest, PredictIsNotCalledInPredictionState) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  // Call Predict() and sets the segments of converter to the following one. By
  // calling Predict(), converter enters PREDICTION state.
  const Segments& segments = GetSegmentsTest();
  EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillOnce(DoAll(SetArgPointee<2>(segments), Return(true)));
  composer_->InsertCharacterPreedit("てすと");
  EXPECT_TRUE(converter.Predict(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);

  // Then, call Predict() again. PredictForRequest() is not called.
  EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .Times(0);
  EXPECT_CALL(*mock_converter, PrependCandidates(_, _, _))
      .WillOnce(SetArgPointee<2>(segments));
  EXPECT_TRUE(converter.Predict(*composer_, Context::default_instance()));
}

// #521: the rewriters can add a candidate before the suggestions shown.
TEST_F(EngineConverterTest, PendingSuffixCannotPromoteEarlierOmissions) {
  auto backend = std::make_shared<MockConverter>();
  EngineConverter converter(backend, request_, config_);
  composer_->InsertCharacterPreedit("あ");
  Segments rows;
  auto* segment = rows.add_segment();
  segment->set_key("あ");
  for (auto value : {"あ", "あｓ"}) {
    auto* row = segment->add_candidate();
    row->key = row->content_key = "あ";
    row->value = row->content_value = value;
  }
  EXPECT_CALL(*backend, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(rows), Return(true)));
  ASSERT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  commands::Preedit text;
  text.add_segment()->set_value("あ");
  ASSERT_TRUE(converter.ProjectSuggestions(text, false));
  text.add_segment()->set_value("ｓ");
  ASSERT_TRUE(converter.ProjectSuggestions(text, true));
  EXPECT_FALSE(converter.OnlyRepeatedPreedit());
  EXPECT_FALSE(converter.IsActive());
}

TEST_F(EngineConverterTest, PredictKeepsTheSuggestionsShownFirst) {
  const auto make_segments = [](const std::vector<std::string>& values) {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key(kChars_Aiueo);
    for (const std::string& value : values) {
      converter::Candidate* candidate = segment->add_candidate();
      candidate->key = kChars_Aiueo;
      candidate->content_key = kChars_Aiueo;
      candidate->value = value;
      candidate->content_value = value;
    }
    return segments;
  };
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterPreedit(kChars_Aiueo);
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(make_segments({"一", "二", "三"})),
                      Return(true)));
  ASSERT_TRUE(converter.Suggest(*composer_, Context::default_instance()));

  // "二" is no longer offered; "raw" and "new" are.
  EXPECT_CALL(*mock_converter, PrependCandidates(_, _, _))
      .WillOnce(SetArgPointee<2>(make_segments({"raw", "三", "new", "一"})));
  ASSERT_TRUE(converter.Predict(*composer_, Context::default_instance()));

  commands::Output output;
  converter.FillOutput(*composer_, &output);
  ASSERT_EQ(output.candidate_window().candidate_size(), 4);
  EXPECT_EQ(output.candidate_window().focused_index(), 0);
  EXPECT_EQ(output.preedit().segment(0).value(), "一");
  EXPECT_EQ(output.candidate_window().candidate(0).value(), "一");
  EXPECT_EQ(output.candidate_window().candidate(1).value(), "三");
  EXPECT_EQ(output.candidate_window().candidate(2).value(), "raw");
  EXPECT_EQ(output.candidate_window().candidate(3).value(), "new");

  // After the last row, more predictions are added behind the rows shown.
  for (int i = 0; i < 3; ++i) {
    converter.CandidateNext(*composer_, Context::default_instance());
  }
  EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillOnce(DoAll(
          SetArgPointee<2>(make_segments({"raw", "一", "三", "new", "more"})),
          Return(true)));
  converter.CandidateNext(*composer_, Context::default_instance());
  output.Clear();
  converter.FillOutput(*composer_, &output);
  ASSERT_EQ(output.candidate_window().candidate_size(), 5);
  EXPECT_EQ(output.candidate_window().candidate(0).value(), "一");
  EXPECT_EQ(output.candidate_window().candidate(1).value(), "三");
  EXPECT_EQ(output.candidate_window().candidate(2).value(), "raw");
  EXPECT_EQ(output.candidate_window().focused_index(), 4);
  EXPECT_EQ(output.preedit().segment(0).value(), "more");
}

TEST_F(EngineConverterTest, SuggestionLearningEligibilitySurvivesFocus) {
  composer_->InsertCharacterPreedit("あい");
  const Context& context = Context::default_instance();
  for (const auto& [mixed, zero_query] :
       {std::pair{false, false}, std::pair{true, false},
        std::pair{false, true}}) {
    request_->set_mixed_conversion(mixed);
    request_->set_zero_query_suggestion(zero_query);
    for (bool focus : {false, true}) {
      SCOPED_TRACE(::testing::Message()
                   << mixed << '/' << zero_query << '/' << focus);
      auto mock = std::make_shared<MockConverter>();
      EngineConverter converter(mock, request_, config_);
      Segments suggestions;
      AddSegmentWithSingleCandidate(&suggestions, "あい", "愛");
      EXPECT_CALL(*mock, StartPrediction(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(suggestions), Return(true)));
      ASSERT_TRUE(converter.Suggest(*composer_, context));
      EXPECT_CALL(*mock, FinishConversion(_, _))
          .WillOnce([&](const ConversionRequest& request, Segments* segments) {
            const auto& options = request.options();
            EXPECT_EQ(options.enable_verified_suggestion_segment_learning,
                      !mixed && !zero_query);
            segments->clear_conversion_segments();
          });
      if (focus) {
        EXPECT_CALL(*mock, FocusSegmentValue(_, 0, 0)).WillOnce(Return(true));
        ASSERT_TRUE(converter.FocusSuggestionCandidateWithoutPrediction(0));
        EXPECT_CALL(*mock, CommitConversionSegments(_, _))
            .WillOnce(Return(true));
        EXPECT_EQ(converter.Commit(*composer_, context),
                  EngineConverter::ConversionCommit::kCommitted);
      } else {
        EXPECT_CALL(*mock, CommitSegmentValue(_, 0, 0)).WillOnce(Return(true));
        size_t consumed = 0;
        EXPECT_EQ(
            converter.CommitSuggestionById(0, *composer_, context, &consumed),
            EngineConverter::SuggestionCommit::kCommitted);
      }
      commands::Output output;
      converter.FillOutput(*composer_, &output);
      EXPECT_EQ(output.result().value(), "愛");
    }
  }
}

TEST_F(EngineConverterTest,
       AppendedPredictionDoesNotInheritSuggestionLearning) {
  auto mock = std::make_shared<MockConverter>();
  EngineConverter converter(mock, request_, config_);
  composer_->InsertCharacterPreedit("あい");
  const auto& context = Context::default_instance();
  Segments suggestions;
  AddSegmentWithSingleCandidate(&suggestions, "あい", "愛");
  EXPECT_CALL(*mock, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggestions), Return(true)));
  ASSERT_TRUE(converter.Suggest(*composer_, context));
  EXPECT_CALL(*mock, FocusSegmentValue(_, 0, 0)).WillRepeatedly(Return(true));
  ASSERT_TRUE(converter.FocusSuggestionCandidateWithoutPrediction(0));

  Segments expanded;
  AddSegmentWithSingleCandidate(&expanded, "あい", "藍");
  EXPECT_CALL(*mock, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillOnce(DoAll(SetArgPointee<2>(expanded), Return(true)));
  // The suggestion remains at index zero. The new prediction follows it.
  EXPECT_CALL(*mock, FocusSegmentValue(_, 0, 1)).WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());
  EXPECT_CALL(*mock, CommitConversionSegments(_, _)).WillOnce(Return(true));
  EXPECT_CALL(*mock, FinishConversion(_, _))
      .WillOnce([](const ConversionRequest& request, Segments* segments) {
        EXPECT_FALSE(
            request.options().enable_verified_suggestion_segment_learning);
        segments->clear_conversion_segments();
      });
  EXPECT_EQ(converter.Commit(*composer_, context),
            EngineConverter::ConversionCommit::kCommitted);
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_EQ(output.result().value(), "藍");
}

TEST_F(EngineConverterTest, CommitSuggestionByIndex) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  {  // Initialize mock segments for suggestion
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kChars_Mo);
    candidate = segment->add_candidate();
    candidate->value = kChars_Mozukusu;
    candidate->key = kChars_Mozukusu;
    candidate->content_key = kChars_Mozukusu;
    candidate = segment->add_candidate();
    candidate->value = kChars_Momonga;
    candidate->key = kChars_Momonga;
    candidate->content_key = kChars_Momonga;
  }
  composer_->InsertCharacterPreedit(kChars_Mo);

  // Suggestion
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  ASSERT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  std::vector<int> expected_indices = {0};
  EXPECT_TRUE(IsCandidateListVisible(converter));
  EXPECT_TRUE(converter.IsActive());

  {  // Check the candidate list
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::Preedit& preedit = output.preedit();
    EXPECT_EQ(preedit.segment_size(), 1);
    EXPECT_EQ(preedit.segment(0).value(), kChars_Mo);

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.size(), 2);
    EXPECT_EQ(candidate_window.candidate(0).value(), kChars_Mozukusu);
    EXPECT_FALSE(candidate_window.has_focused_index());
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }

  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  // FinishConversion is expected to return empty Segments.
  EXPECT_CALL(*mock_converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));

  size_t committed_key_size = 0;
  converter.CommitSuggestionByIndex(1, *composer_, Context::default_instance(),
                                    &committed_key_size);
  expected_indices.clear();
  composer_->Reset();
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_FALSE(converter.IsActive());
  EXPECT_EQ(committed_key_size, EngineConverter::kConsumedAllCharacters);

  {  // Check the result
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_result());
    EXPECT_FALSE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Result& result = output.result();
    EXPECT_EQ(result.value(), kChars_Momonga);
    EXPECT_EQ(result.key(), kChars_Momonga);
    EXPECT_EQ(GetState(converter), EngineConverterInterface::COMPOSITION);
    EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  }
}

TEST_F(EngineConverterTest, CommitSuggestionById) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  {  // Initialize mock segments for suggestion
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kChars_Mo);
    candidate = segment->add_candidate();
    candidate->value = kChars_Mozukusu;
    candidate->key = kChars_Mozukusu;
    candidate->content_key = kChars_Mozukusu;
    candidate = segment->add_candidate();
    candidate->value = kChars_Momonga;
    candidate->key = kChars_Momonga;
    candidate->content_key = kChars_Momonga;
  }
  composer_->InsertCharacterPreedit(kChars_Mo);

  // Suggestion
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);

  std::vector<int> expected_indices = {0};
  EXPECT_TRUE(IsCandidateListVisible(converter));
  EXPECT_TRUE(converter.IsActive());
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  size_t committed_key_size = 0;
  commands::Output before;
  converter.FillOutput(*composer_, &before);
  EXPECT_EQ(converter.CommitSuggestionById(99, *composer_,
                                           Context::default_instance(),
                                           &committed_key_size),
            EngineConverter::SuggestionCommit::kUnknownId);
  EXPECT_EQ(committed_key_size, 0);
  commands::Output after;
  converter.FillOutput(*composer_, &after);
  EXPECT_EQ(before.SerializeAsString(), after.SerializeAsString());
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  // FinishConversion is expected to return empty Segments.
  constexpr int kCandidateIndex = 1;
  EXPECT_CALL(*mock_converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, kCandidateIndex))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
  EXPECT_EQ(converter.CommitSuggestionById(kCandidateIndex, *composer_,
                                           Context::default_instance(),
                                           &committed_key_size),
            EngineConverter::SuggestionCommit::kCommitted);
  Mock::VerifyAndClearExpectations(&mock_converter);
  expected_indices.clear();
  composer_->Reset();
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_FALSE(converter.IsActive());
  EXPECT_EQ(committed_key_size, EngineConverter::kConsumedAllCharacters);
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  {  // Check the result
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_result());
    EXPECT_FALSE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Result& result = output.result();
    EXPECT_EQ(result.value(), kChars_Momonga);
    EXPECT_EQ(result.key(), kChars_Momonga);
    EXPECT_EQ(GetState(converter), EngineConverterInterface::COMPOSITION);
  }
}

TEST_F(EngineConverterTest, PartialPrediction) {
  request_test_util::FillMobileRequest(request_.get());
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments1, segments2;
  Segments suggestion_segments;
  const std::string kChars_Kokode = "ここで";
  const std::string kChars_Hakimonowo = "はきものを";

  {  // Initialize mock segments for partial prediction
    Segment* segment = segments1.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kChars_Kokode);
    candidate = segment->add_candidate();
    candidate->value = "此処では";
    candidate->key = kChars_Kokode;
    candidate->content_key = kChars_Kokode;
    candidate->attributes = converter::Attribute::PARTIALLY_KEY_CONSUMED;
    candidate->consumed_key_size = Util::CharsLen(kChars_Kokode);
  }

  // Suggestion that matches to the same key by its prefix.
  // Should not be used by partial prediction.
  {
    Segment* segment = suggestion_segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kChars_Kokode);
    candidate = segment->add_candidate();
    candidate->value = "ここでは着物を";
    candidate->key = "ここではきものを";
    candidate->content_key = candidate->key;
    candidate = segment->add_candidate();
  }

  {  // Initialize mock segments for prediction
    Segment* segment = segments2.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kChars_Hakimonowo);
    candidate = segment->add_candidate();
    candidate->value = "此処では";
    candidate->key = kChars_Hakimonowo;
    candidate->content_key = kChars_Hakimonowo;
  }

  // "ここではきものを|"    ("|" is cursor position)
  composer_->InsertCharacterPreedit(kChars_Kokode + kChars_Hakimonowo);
  composer_->MoveCursorToEnd();
  // Prediction for "ここではきものを".
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_segments), Return(true)));
  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  std::vector<int> expected_indices = {0};
  EXPECT_TRUE(IsCandidateListVisible(converter));
  EXPECT_TRUE(converter.IsActive());
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  // "|ここではきものを"    ("|" is cursor position)
  composer_->MoveCursorTo(0);

  // Prediction for "ここではきものを".
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_segments), Return(true)));
  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  EXPECT_TRUE(IsCandidateListVisible(converter));
  EXPECT_TRUE(converter.IsActive());
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  // "ここで|はきものを"    ("|" is cursor position)
  composer_->MoveCursorTo(3);

  // Partial prediction for "ここで"
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments1), Return(true)));
  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  EXPECT_TRUE(IsCandidateListVisible(converter));
  EXPECT_TRUE(converter.IsActive());
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  // commit partial suggestion
  size_t committed_key_size = 0;
  EXPECT_CALL(*mock_converter,
              CommitPartialSuggestionSegmentValue(_, _, _, _, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments2), Return(true)));
  EXPECT_EQ(
      converter.CommitSuggestionById(0, *composer_, Context::default_instance(),
                                     &committed_key_size),
      EngineConverter::SuggestionCommit::kSubmittedPrefix);
  Mock::VerifyAndClearExpectations(&mock_converter);
  EXPECT_EQ(committed_key_size, Util::CharsLen(kChars_Kokode));
  // Indices should be {0} since there is another segment.
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  {  // Check the result
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_result());

    const commands::Result& result = output.result();
    EXPECT_EQ(result.value(), "此処では");
    EXPECT_EQ(result.key(), kChars_Kokode);
    EXPECT_EQ(GetState(converter), EngineConverterInterface::SUGGESTION);
  }
}

TEST_F(EngineConverterTest, SuggestAndPredict) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  const Segments suggest_segments = []() {
    // Initialize mock segments for suggestion
    Segments segments;
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kChars_Mo);
    candidate = segment->add_candidate();
    candidate->value = kChars_Mozukusu;
    candidate->content_key = kChars_Mozukusu;
    candidate = segment->add_candidate();
    candidate->value = kChars_Momonga;
    candidate->content_key = kChars_Momonga;
    return segments;
  }();
  composer_->InsertCharacterPreedit(kChars_Mo);

  // Action 1. Suggest()
  // ["もずくす", "ももんが"] will be suggested.
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggest_segments), Return(true)));
  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));

  Mock::VerifyAndClearExpectations(&mock_converter);

  std::vector<int> expected_indices = {0};
  EXPECT_TRUE(IsCandidateListVisible(converter));
  EXPECT_TRUE(converter.IsActive());
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  {  // Check the candidate list
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());
    EXPECT_TRUE(output.candidate_window().has_footer());
#if defined(CHANNEL_DEV) && defined(GOOGLE_JAPANESE_INPUT_BUILD)
    EXPECT_FALSE(output.candidate_window().footer().has_label());
    EXPECT_TRUE(output.candidate_window().footer().has_sub_label());
#else   // CHANNEL_DEV && GOOGLE_JAPANESE_INPUT_BUILD
    EXPECT_TRUE(output.candidate_window().footer().has_label());
    EXPECT_FALSE(output.candidate_window().footer().has_sub_label());
#endif  // CHANNEL_DEV && GOOGLE_JAPANESE_INPUT_BUILD
    EXPECT_FALSE(output.candidate_window().footer().index_visible());
    EXPECT_FALSE(output.candidate_window().footer().logo_visible());

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.size(), 2);
    EXPECT_EQ(candidate_window.candidate(0).value(), kChars_Mozukusu);
    EXPECT_FALSE(candidate_window.has_focused_index());
  }

  // Action 2. Predict()
  // ["もずくす", "ももんが"] will be shown as prediction.
  // "もずくす" is focused.
  //
  // Since Suggest() was called, the converter stores its results internally. In
  // this case, the prediction is not triggered.
  EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .Times(0);
  // b/417900855: Post processing should be called for the previous segments.
  // We have different rewriter set for prediction and suggestion.
  EXPECT_CALL(*mock_converter,
              PrependCandidates(
                  _, EqualsSegment(suggest_segments.conversion_segment(0)), _))
      .WillOnce(SetArgPointee<2>(suggest_segments));
  EXPECT_TRUE(converter.Predict(*composer_, Context::default_instance()));

  Mock::VerifyAndClearExpectations(&mock_converter);

  EXPECT_TRUE(IsCandidateListVisible(converter));
  EXPECT_TRUE(converter.IsActive());
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());
    EXPECT_FALSE(output.candidate_window().footer().has_label());
    EXPECT_TRUE(output.candidate_window().footer().index_visible());
    EXPECT_FALSE(output.candidate_window().footer().logo_visible());

    // Check the conversion
    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), kChars_Mozukusu);

    // Check the candidate list
    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    // Candidates should be the same as suggestion
    EXPECT_EQ(candidate_window.size(), 2);
    EXPECT_EQ(candidate_window.candidate(0).value(), kChars_Mozukusu);
    EXPECT_EQ(candidate_window.candidate(1).value(), kChars_Momonga);
    EXPECT_TRUE(candidate_window.has_focused_index());
    EXPECT_EQ(candidate_window.focused_index(), 0);
  }

  // Action 3. CandidateNext()
  // "ももんが" is focused.

  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());

  Mock::VerifyAndClearExpectations(&mock_converter);

  // Action 4. CandidateNext()
  // Prediction is expanded.
  // converter returns:
  // ["もずくす", "ももんが", "もずく", "ももんが", "モンドリアン"]
  // output is deduped:
  // ["もずくす", "ももんが", "もずく", "モンドリアン"]
  // "もずく" is focused.
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 2))
      .WillOnce(Return(true));
  const Segments expanded_segments = []() {
    Segments segments;
    // Initialize mock segments for prediction
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kChars_Mo);
    // From previous suggestion
    candidate = segment->add_candidate();
    candidate->value = kChars_Mozukusu;
    candidate->content_key = kChars_Mozukusu;
    candidate = segment->add_candidate();
    candidate->value = kChars_Momonga;
    candidate->content_key = kChars_Momonga;
    // From prediction
    candidate = segment->add_candidate();
    candidate->value = kChars_Mozuku;
    candidate->content_key = kChars_Mozuku;
    candidate = segment->add_candidate();
    candidate->value = kChars_Momonga;
    candidate->content_key = kChars_Momonga;
    candidate = segment->add_candidate();
    candidate->value = "モンドリアン";
    candidate->content_key = "もんどりあん";
    return segments;
  }();
  EXPECT_CALL(*mock_converter,
              StartPredictionWithPreviousSuggestion(
                  _, EqualsSegment(suggest_segments.conversion_segment(0)), _))
      .WillRepeatedly(DoAll(SetArgPointee<2>(expanded_segments), Return(true)));
  converter.CandidateNext(*composer_, Context::default_instance());
  Mock::VerifyAndClearExpectations(&mock_converter);
  expected_indices[0] += 2;
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  {
    // Check the candidate list
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    // Candidates should be merged with the previous suggestions.
    EXPECT_EQ(candidate_window.size(), 4);
    EXPECT_EQ(candidate_window.candidate(0).value(), kChars_Mozukusu);
    EXPECT_EQ(candidate_window.candidate(1).value(), kChars_Momonga);
    EXPECT_EQ(candidate_window.candidate(2).value(), kChars_Mozuku);
    EXPECT_EQ(candidate_window.candidate(3).value(), "モンドリアン");
    EXPECT_TRUE(candidate_window.has_focused_index());
  }

  // Action 5. CandidateNext()
  // "モンドリアン" is focused.
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 4))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());
  Mock::VerifyAndClearExpectations(&mock_converter);
  expected_indices[0] += 1;
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);

  // Action 6. Commit()
  // Commit "モンドリアン".
  EXPECT_CALL(*mock_converter,
              CommitConversionSegments(_, ::testing::ElementsAre(4)))
      .WillOnce(Return(true));
  EXPECT_CALL(*mock_converter, FinishConversion(_, _));
  converter.Commit(*composer_, Context::default_instance());
  Mock::VerifyAndClearExpectations(&mock_converter);
  composer_->Reset();
  expected_indices.clear();
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  {  // Check the submitted value
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_result());
    EXPECT_FALSE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Result& result = output.result();
    EXPECT_EQ(result.value(), "モンドリアン");
    EXPECT_EQ(result.key(), "もんどりあん");
  }

  // Action 7. Predict() (Next Word Prediction)
  // After commit, the state should be reset. Thus, calling prediction before
  // suggestion should trigger StartPrediction().
  const Segment kEmptySegment;
  const Segments nwp_segments = []() {
    Segments segments;
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    candidate = segment->add_candidate();
    candidate->value = "が";
    candidate->content_key = "が";
    candidate = segment->add_candidate();
    candidate->value = "の";
    candidate->content_key = "の";
    return segments;
  }();
  EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(
                                   _, EqualsSegment(kEmptySegment), _))
      .WillOnce(DoAll(SetArgPointee<2>(nwp_segments), Return(true)));
  expected_indices.push_back(0);
  EXPECT_TRUE(converter.Predict(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  EXPECT_TRUE(converter.IsActive());
  EXPECT_SELECTED_CANDIDATE_INDICES_EQ(converter, expected_indices);
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    // Check the composition
    const commands::Preedit& composition = output.preedit();
    EXPECT_EQ(composition.segment_size(), 1);
    EXPECT_EQ(composition.segment(0).value(), "が");

    // Check the candidate list
    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    // Candidates should NOT be merged with the previous suggestions.
    EXPECT_EQ(candidate_window.size(), 2);
    EXPECT_EQ(candidate_window.candidate(0).value(), "が");
    EXPECT_EQ(candidate_window.candidate(1).value(), "の");
    EXPECT_TRUE(candidate_window.has_focused_index());
  }
}

TEST_F(EngineConverterTest, SuggestFillIncognitoCandidateWords) {
  Segments segments;
  {  // Initialize mock segments for suggestion
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kChars_Mo);
    candidate = segment->add_candidate();
    candidate->value = kChars_Mozukusu;
    candidate->content_key = kChars_Mozukusu;
    candidate = segment->add_candidate();
    candidate->value = kChars_Momonga;
    candidate->content_key = kChars_Momonga;
  }
  composer_->InsertCharacterPreedit(kChars_Mo);

  // A matcher to test if the given conversion request sets incognito_mode().
  constexpr auto IsIncognitoConversionRequest = [](bool is_incognito) {
    return Property(&ConversionRequest::incognito_mode, Eq(is_incognito));
  };
  {
    request_->set_fill_incognito_candidate_words(false);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    EXPECT_CALL(*mock_converter,
                StartPrediction(IsIncognitoConversionRequest(false), _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());
    EXPECT_FALSE(output.has_incognito_candidate_words());
  }
  {
    request_->set_fill_incognito_candidate_words(true);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    EXPECT_CALL(*mock_converter,
                StartPrediction(IsIncognitoConversionRequest(false), _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    EXPECT_CALL(*mock_converter,
                StartPrediction(IsIncognitoConversionRequest(true), _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());
    EXPECT_TRUE(output.has_incognito_candidate_words());
  }
}

TEST_F(EngineConverterTest, SuggestFillIncognitoCandidateWordsEmptySegments) {
  Segments segments;
  {  // Initialize mock segments for suggestion
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kChars_Mo);
    candidate = segment->add_candidate();
    candidate->value = kChars_Mozukusu;
    candidate->content_key = kChars_Mozukusu;
    candidate = segment->add_candidate();
    candidate->value = kChars_Momonga;
    candidate->content_key = kChars_Momonga;
  }
  composer_->InsertCharacterPreedit(kChars_Mo);

  // A matcher to test if the given conversion request sets incognito_mode().
  constexpr auto IsIncognitoConversionRequest = [](bool is_incognito) {
    return Property(&ConversionRequest::incognito_mode, Eq(is_incognito));
  };
  request_->set_fill_incognito_candidate_words(true);
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  // Normal suggestion succeeds, but the incognito suggestion fails to produce
  // any candidates.  In this case |incognito_segments_| is left empty even
  // though the request asks to fill incognito candidate words.
  // FillOutput must not access out-of-bounds segments, and must not materialize
  // the field either, so has_incognito_candidate_words() stays false.
  EXPECT_CALL(*mock_converter,
              StartPrediction(IsIncognitoConversionRequest(false), _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_CALL(*mock_converter,
              StartPrediction(IsIncognitoConversionRequest(true), _))
      .WillOnce(Return(false));

  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_FALSE(output.has_incognito_candidate_words());
}

TEST_F(EngineConverterTest, OnePhaseSuggestion) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  request_->set_mixed_conversion(true);
  Segments segments;
  {  // Initialize mock segments for suggestion (internally prediction)
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kChars_Mo);
    candidate = segment->add_candidate();
    candidate->value = kChars_Mozuku;
    candidate->content_key = kChars_Mozuku;
    candidate = segment->add_candidate();
    candidate->value = kChars_Momonga;
    candidate->content_key = kChars_Momonga;
    candidate = segment->add_candidate();
    candidate->value = "モンドリアン";
    candidate->content_key = "もんどりあん";
  }
  composer_->InsertCharacterPreedit(kChars_Mo);

  // Suggestion (internally prediction)
  // Use "prediction" mock as this suggestion uses prediction internally.
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  EXPECT_TRUE(IsCandidateListVisible(converter));
  EXPECT_TRUE(converter.IsActive());

  {  // Check the candidate list
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.size(), 3);
    EXPECT_EQ(candidate_window.candidate(0).value(), kChars_Mozuku);
    EXPECT_EQ(candidate_window.candidate(1).value(), kChars_Momonga);
    EXPECT_EQ(candidate_window.candidate(2).value(), "モンドリアン");
    EXPECT_FALSE(candidate_window.has_focused_index());
  }
}

TEST_F(EngineConverterTest, SuppressSuggestionWhenNotRequested) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterPreedit(kChars_Mo);

  // Suggestion
  EXPECT_CALL(*mock_converter, StartPrediction(_, _)).Times(0);
  // No candidates should be visible because we are on password field.

  ConversionPreferences conversion_preferences =
      converter.conversion_preferences();
  conversion_preferences.request_suggestion = false;
  EXPECT_FALSE(converter.Suggest(*composer_, Context::default_instance(),
                                 conversion_preferences));
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_FALSE(converter.IsActive());
}

TEST_F(EngineConverterTest, SuppressSuggestionOnPasswordField) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  composer_->SetInputFieldType(Context::PASSWORD);
  composer_->InsertCharacterPreedit(kChars_Mo);

  // Suggestion
  EXPECT_CALL(*mock_converter, StartPrediction(_, _)).Times(0);

  // No candidates should be visible because we are on password field.
  EXPECT_FALSE(converter.Suggest(*composer_, Context::default_instance()));
  EXPECT_FALSE(IsCandidateListVisible(converter));
  EXPECT_FALSE(converter.IsActive());
}

TEST_F(EngineConverterTest, AppendCandidateList) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  SetState(EngineConverterInterface::CONVERSION, &converter);
  converter.set_use_cascading_window(true);
  Segments segments;

  {
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());

    SetSegments(segments, &converter);
    AppendCandidateList(ConversionRequest::CONVERSION, &converter);
    const CandidateList& candidate_list = GetCandidateList(converter);
    // 3 == hiragana cand, katakana cand and sub candidate list.
    EXPECT_EQ(candidate_list.size(), 3);
    EXPECT_TRUE(candidate_list.focused());
    size_t sub_cand_list_count = 0;
    for (size_t i = 0; i < candidate_list.size(); ++i) {
      if (candidate_list.candidate(i).HasSubcandidateList()) {
        ++sub_cand_list_count;
      }
    }
    // Sub candidate list for T13N.
    EXPECT_EQ(sub_cand_list_count, 1);
  }
  {
    Segment* segment = segments.mutable_conversion_segment(0);
    converter::Candidate* candidate = segment->add_candidate();
    candidate->value = "あいうえお_2";
    // New meta candidates.
    // They should be ignored.
    std::vector<converter::Candidate>* meta_candidates =
        segment->mutable_meta_candidates();
    meta_candidates->clear();
    meta_candidates->resize(1);
    meta_candidates->at(0).value = "t13nValue";
    meta_candidates->at(0).content_value = "t13nValue";
    meta_candidates->at(0).content_key = segment->key();

    SetSegments(segments, &converter);
    AppendCandidateList(ConversionRequest::CONVERSION, &converter);
    const CandidateList& candidate_list = GetCandidateList(converter);
    // 4 == hiragana cand, katakana cand, hiragana cand2
    // and sub candidate list.
    EXPECT_EQ(candidate_list.size(), 4);
    EXPECT_TRUE(candidate_list.focused());
    size_t sub_cand_list_count = 0;
    std::set<int> id_set;
    for (size_t i = 0; i < candidate_list.size(); ++i) {
      if (candidate_list.candidate(i).HasSubcandidateList()) {
        ++sub_cand_list_count;
      } else {
        // No duplicate ids are expected.
        int id = candidate_list.candidate(i).id();
        // EXPECT_EQ(iterator, iterator) might cause compile error in specific
        // environment.
        EXPECT_TRUE(id_set.end() == id_set.find(id));
        id_set.insert(id);
      }
    }
    // Sub candidate list shouldn't be duplicated.
    EXPECT_EQ(sub_cand_list_count, 1);
  }
}

TEST_F(EngineConverterTest, AppendCandidateListForRequestTypes) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  SetState(EngineConverterInterface::SUGGESTION, &converter);
  Segments segments;

  {
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());
    SetSegments(segments, &converter);
    AppendCandidateList(ConversionRequest::SUGGESTION, &converter);
    const CandidateList& candidate_list = GetCandidateList(converter);
    EXPECT_FALSE(candidate_list.focused());
  }

  segments.Clear();
  {
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());
    SetSegments(segments, &converter);
    AppendCandidateList(ConversionRequest::PARTIAL_SUGGESTION, &converter);
    const CandidateList& candidate_list = GetCandidateList(converter);
    EXPECT_FALSE(candidate_list.focused());
  }

  segments.Clear();
  {
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());
    SetSegments(segments, &converter);
    AppendCandidateList(ConversionRequest::PARTIAL_PREDICTION, &converter);
    const CandidateList& candidate_list = GetCandidateList(converter);
    EXPECT_FALSE(candidate_list.focused());
  }
}

TEST_F(EngineConverterTest, ReloadConfig) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  SetAiueo(&segments);
  composer_->InsertCharacterPreedit("あいうえお");
  FillT13Ns(&segments, composer_.get());
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("aiueo");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  converter.SetCandidateListVisible(true);

  {  // Set OperationPreferences
    converter.set_use_cascading_window(false);
    converter.set_selection_shortcut(config::Config::SHORTCUT_123456789);
    EXPECT_TRUE(IsCandidateListVisible(converter));
  }
  {  // Check the config update
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.candidate(0).annotation().shortcut(), "1");
    EXPECT_EQ(candidate_window.candidate(1).annotation().shortcut(), "2");
  }

  {  // Set OperationPreferences #2
    converter.set_use_cascading_window(false);
    converter.set_selection_shortcut(config::Config::NO_SHORTCUT);
  }
  {  // Check the config update
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_TRUE(candidate_window.candidate(0).annotation().shortcut().empty());
    EXPECT_TRUE(candidate_window.candidate(1).annotation().shortcut().empty());
  }
}

TEST_F(EngineConverterTest, OutputAllCandidateWords) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  SetKamaboko(&segments);
  const std::string kKamabokono = "かまぼこの";
  const std::string kInbou = "いんぼう";
  composer_->InsertCharacterPreedit(kKamabokono + kInbou);
  FillT13Ns(&segments, composer_.get());

  commands::Output output;

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  {
    ASSERT_TRUE(converter.IsActive());
    EXPECT_FALSE(IsCandidateListVisible(converter));

    output.Clear();
    converter.PopOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());
    EXPECT_TRUE(output.has_all_candidate_words());

    EXPECT_EQ(output.all_candidate_words().focused_index(), 0);
    EXPECT_EQ(output.all_candidate_words().category(), commands::CONVERSION);
    // [ "かまぼこの", "カマボコの", "カマボコノ" (t13n), "かまぼこの" (t13n),
    //   "ｶﾏﾎﾞｺﾉ" (t13n) ]
    EXPECT_EQ(output.all_candidate_words().candidates_size(), 5);
  }

  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());
  Mock::VerifyAndClearExpectations(&mock_converter);
  {
    ASSERT_TRUE(converter.IsActive());
    EXPECT_TRUE(IsCandidateListVisible(converter));

    output.Clear();
    converter.PopOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());
    EXPECT_TRUE(output.has_all_candidate_words());

    EXPECT_EQ(output.all_candidate_words().focused_index(), 1);
    EXPECT_EQ(output.all_candidate_words().category(), commands::CONVERSION);
    // [ "かまぼこの", "カマボコの", "カマボコノ" (t13n), "かまぼこの" (t13n),
    //   "ｶﾏﾎﾞｺﾉ" (t13n) ]
    EXPECT_EQ(output.all_candidate_words().candidates_size(), 5);
  }

  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.SegmentFocusRight();
  Mock::VerifyAndClearExpectations(&mock_converter);
  {
    ASSERT_TRUE(converter.IsActive());
    EXPECT_FALSE(IsCandidateListVisible(converter));

    output.Clear();
    converter.PopOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());
    EXPECT_TRUE(output.has_all_candidate_words());

    EXPECT_EQ(output.all_candidate_words().focused_index(), 0);
    EXPECT_EQ(output.all_candidate_words().category(), commands::CONVERSION);
    // [ "陰謀", "印房", "インボウ" (t13n), "いんぼう" (t13n), "ｲﾝﾎﾞｳ" (t13n) ]
    EXPECT_EQ(output.all_candidate_words().candidates_size(), 5);
  }
}

TEST_F(EngineConverterTest, GetPreeditAndGetConversion) {
  Segments segments;

  Segment* segment;
  converter::Candidate* candidate;

  segment = segments.add_segment();
  segment->set_segment_type(Segment::HISTORY);
  segment->set_key("[key:history1]");
  candidate = segment->add_candidate();
  candidate->content_key = "[content_key:history1-1]";
  candidate = segment->add_candidate();
  candidate->content_key = "[content_key:history1-2]";

  segment = segments.add_segment();
  segment->set_segment_type(Segment::FREE);
  segment->set_key("[key:conversion1]");
  candidate = segment->add_candidate();
  candidate->key = "[key:conversion1-1]";
  candidate->content_key = "[content_key:conversion1-1]";
  candidate->value = "[value:conversion1-1]";
  candidate->content_value = "[content_value:conversion1-1]";
  candidate = segment->add_candidate();
  candidate->key = "[key:conversion1-2]";
  candidate->content_key = "[content_key:conversion1-2]";
  candidate->value = "[value:conversion1-2]";
  candidate->content_value = "[content_value:conversion1-2]";
  {
    // PREDICTION
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(_, _, _))
        .WillOnce(DoAll(SetArgPointee<2>(segments), Return(true)));
    EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
        .WillOnce(Return(true));
    converter.Predict(*composer_, Context::default_instance());
    converter.CandidateNext(*composer_, Context::default_instance());
    std::string preedit;
    GetPreedit(converter, 0, 1, &preedit);
    EXPECT_EQ(preedit, "[content_key:conversion1-2]");
    std::string conversion;
    GetConversion(converter, 0, 1, &conversion);
    EXPECT_EQ(conversion, "[value:conversion1-2]");
  }
  {
    // SUGGESTION
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    EXPECT_CALL(*mock_converter, StartPrediction(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    converter.Suggest(*composer_, Context::default_instance());
    std::string preedit;
    GetPreedit(converter, 0, 1, &preedit);
    EXPECT_EQ(preedit, "[content_key:conversion1-1]");
    std::string conversion;
    GetConversion(converter, 0, 1, &conversion);
    EXPECT_EQ(conversion, "[value:conversion1-1]");
  }
  segment = segments.add_segment();
  segment->set_segment_type(Segment::FREE);
  segment->set_key("[key:conversion2]");
  candidate = segment->add_candidate();
  candidate->key = "[key:conversion2-1]";
  candidate->content_key = "[content_key:conversion2-1]";
  candidate->value = "[value:conversion2-1]";
  candidate->content_value = "[content_value:conversion2-1]";
  candidate = segment->add_candidate();
  candidate->key = "[key:conversion2-2]";
  candidate->content_key = "[content_key:conversion2-2]";
  candidate->value = "[value:conversion2-2]";
  candidate->content_value = "[content_value:conversion2-2]";
  {
    // CONVERSION
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
        .WillOnce(Return(true));
    converter.Convert(*composer_, Context::default_instance());
    converter.CandidateNext(*composer_, Context::default_instance());
    std::string preedit;
    GetPreedit(converter, 0, 2, &preedit);
    EXPECT_EQ(preedit, "[key:conversion1][key:conversion2]");
    std::string conversion;
    GetConversion(converter, 0, 2, &conversion);
    EXPECT_EQ(conversion, "[value:conversion1-2][value:conversion2-1]");
  }
}

TEST_F(EngineConverterTest, GetAndSetSegments) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;

  // Set history segments.
  const std::string kHistoryInput[] = {"車で", "行く"};
  for (size_t i = 0; i < std::size(kHistoryInput); ++i) {
    Segment* segment = segments.add_segment();
    segment->set_segment_type(Segment::HISTORY);
    converter::Candidate* candidate = segment->add_candidate();
    candidate->value = kHistoryInput[i];
  }
  EXPECT_CALL(*mock_converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(segments));
  converter.CommitPreedit(*composer_, Context::default_instance());

  Segments src;
  GetSegments(converter, &src);
  ASSERT_EQ(src.history_segments_size(), 2);
  EXPECT_EQ(src.history_segment(0).candidate(0).value, "車で");
  EXPECT_EQ(src.history_segment(1).candidate(0).value, "行く");

  src.mutable_history_segment(0)->mutable_candidate(0)->value = "歩いて";
  Segment* segment = src.add_segment();
  segment->set_segment_type(Segment::FREE);
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "?";

  SetSegments(src, &converter);

  Segments dest;
  GetSegments(converter, &dest);

  ASSERT_EQ(dest.history_segments_size(), 2);
  ASSERT_EQ(dest.conversion_segments_size(), 1);
  EXPECT_EQ(dest.history_segment(0).candidate(0).value,
            src.history_segment(0).candidate(0).value);
  EXPECT_EQ(dest.history_segment(1).candidate(0).value,
            src.history_segment(1).candidate(0).value);
  EXPECT_EQ(dest.history_segment(2).candidate(0).value,
            src.history_segment(2).candidate(0).value);
}

TEST_F(EngineConverterTest, ImmediateLiveSuggestionCopiesOnlyHistory) {
  auto mock = std::make_shared<MockConverter>();
  EngineConverter src(mock, request_, config_);
  Segments segments;
  SetKamaboko(&segments);
  EXPECT_CALL(*mock, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  ASSERT_TRUE(src.Convert(*composer_, Context()));
  auto* previous = segments.insert_segment(0);
  previous->set_segment_type(Segment::HISTORY);
  previous->set_key("まえ");
  previous->add_candidate()->value = "前";
  segments.set_revert_id(17);
  segments.set_max_history_segments_size(2);
  SetSegments(segments, &src);
  std::unique_ptr<EngineConverter> expected(src.Clone());
  EXPECT_CALL(*mock, CancelConversion(_))
      .WillOnce([](Segments* parts) { parts->clear_conversion_segments(); });
  expected->Cancel();
  auto copy = src.CloneForSuggestion();
  const auto& actual = static_cast<const EngineConverter&>(*copy);
  ExpectSameEngineConverter(*expected, actual);
  EXPECT_EQ(GetSegments(actual).history_value(), "前");
  EXPECT_EQ(GetSegments(actual).revert_id(), 17);
  EXPECT_EQ(GetSegments(actual).max_history_segments_size(), 2);
  EXPECT_TRUE(src.IsActive());
  EXPECT_EQ(GetSegments(src).segments_size(), segments.segments_size());
}

TEST_F(EngineConverterTest, Clone) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter src(mock_converter, request_, config_);

  const std::string kKamabokono = "かまぼこの";
  const std::string kInbou = "いんぼう";
  const std::string kInbouKanji = "陰謀";

  {  // create source converter
    Segments segments;
    SetKamaboko(&segments);

    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

    src.set_use_cascading_window(false);
    src.set_selection_shortcut(config::Config::SHORTCUT_123456789);
  }

  {  // validation
    // Copy and validate
    std::unique_ptr<EngineConverter> dest(src.Clone());
    ASSERT_TRUE(dest.get() != nullptr);
    ExpectSameEngineConverter(src, *dest);

    // Convert source
    EXPECT_TRUE(src.Convert(*composer_, Context::default_instance()));
    EXPECT_TRUE(src.IsActive());

    // Convert destination and validate
    EXPECT_TRUE(dest->Convert(*composer_, Context::default_instance()));
    ExpectSameEngineConverter(src, *dest);

    // Copy converted and validate
    dest.reset(src.Clone());
    ASSERT_TRUE(dest.get() != nullptr);
    ExpectSameEngineConverter(src, *dest);
  }
}

// Suggest() in the suggestion state was not accepted.  (http://b/1948334)
TEST_F(EngineConverterTest, Issue1948334) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  {  // Initialize mock segments for the first suggestion
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kChars_Mo);
    candidate = segment->add_candidate();
    candidate->value = kChars_Mozukusu;
    candidate->content_key = kChars_Mozukusu;
    candidate = segment->add_candidate();
    candidate->value = kChars_Momonga;
    candidate->content_key = kChars_Momonga;
  }
  composer_->InsertCharacterPreedit(kChars_Mo);

  // Suggestion
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  EXPECT_TRUE(converter.IsActive());

  segments.Clear();
  {  // Initialize mock segments for the second suggestion
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key("もず");
    candidate = segment->add_candidate();
    candidate->value = kChars_Mozukusu;
    candidate->content_key = kChars_Mozukusu;
  }
  composer_->InsertCharacterPreedit("もず");

  // Suggestion
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  EXPECT_TRUE(converter.IsActive());

  {  // Check the candidate list
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    // Candidates should be merged with the previous suggestions.
    EXPECT_EQ(candidate_window.size(), 1);
    EXPECT_EQ(candidate_window.candidate(0).value(), kChars_Mozukusu);
    EXPECT_FALSE(candidate_window.has_focused_index());
  }
}

TEST_F(EngineConverterTest, Issue1960362) {
  // Testcase against http://b/1960362, a candidate list was not
  // updated when ConvertToTransliteration changed the size of segments.

  table_->AddRule("zyu", "ZYU", "");
  table_->AddRule("jyu", "ZYU", "");
  table_->AddRule("tt", "XTU", "t");
  table_->AddRule("ta", "TA", "");

  composer_->InsertCharacter("j");
  composer_->InsertCharacter("y");
  composer_->InsertCharacter("u");
  composer_->InsertCharacter("t");

  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  {
    Segment* segment;
    converter::Candidate* candidate;

    segment = segments.add_segment();
    segment->set_key("ZYU");
    candidate = segment->add_candidate();
    candidate->value = "[ZYU]";
    candidate->content_key = "[ZYU]";

    segment = segments.add_segment();
    segment->set_key("t");
    candidate = segment->add_candidate();
    candidate->value = "[t]";
    candidate->content_key = "[t]";
  }

  Segments resized_segments;
  {
    Segment* segment = resized_segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key("ZYUt");
    candidate = segment->add_candidate();
    candidate->value = "[ZYUt]";
    candidate->content_key = "[ZYUt]";
  }
  FillT13Ns(&segments, composer_.get());
  FillT13Ns(&resized_segments, composer_.get());

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_CALL(*mock_converter, ResizeSegments(_, _, _, _))
      .WillRepeatedly(DoAll(SetArgPointee<0>(resized_segments), Return(true)));
  EXPECT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::HALF_ASCII));
  EXPECT_FALSE(IsCandidateListVisible(converter));

  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_FALSE(output.has_result());
  EXPECT_TRUE(output.has_preedit());
  EXPECT_FALSE(output.has_candidate_window());

  const commands::Preedit& conversion = output.preedit();
  EXPECT_EQ(conversion.segment(0).value(), "jyut");
}

TEST_F(EngineConverterTest, Issue1978201) {
  // This is a unittest against http://b/1978201
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  composer_->InsertCharacterPreedit(kChars_Mo);

  {  // Initialize mock segments for prediction
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key(kChars_Mo);
    candidate = segment->add_candidate();
    candidate->value = kChars_Mozuku;
    candidate->content_key = kChars_Mozuku;
    candidate = segment->add_candidate();
    candidate->value = kChars_Momonga;
    candidate->content_key = kChars_Momonga;
  }

  // Prediction
  EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillRepeatedly(DoAll(SetArgPointee<2>(segments), Return(true)));

  EXPECT_TRUE(converter.Predict(*composer_, Context::default_instance()));
  EXPECT_TRUE(converter.IsActive());

  {  // Check the conversion
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), kChars_Mozuku);
  }

  // Meaningless segment manipulations.
  converter.SegmentWidthShrink(*composer_, Context::default_instance());
  converter.SegmentFocusLeft();
  converter.SegmentFocusLast();

  {  // Check the conversion again
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), kChars_Mozuku);
  }
}

TEST_F(EngineConverterTest, Issue1981020) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  // "〜〜〜〜" U+301C * 4
  const std::string wave_dash_301c = "〜〜〜〜";
  composer_->InsertCharacterPreedit(wave_dash_301c);
  Segments segments;
  EXPECT_CALL(*mock_converter, FinishConversion(_, _))
      .WillOnce(SaveArgPointee<1>(&segments));
  converter.CommitPreedit(*composer_, Context::default_instance());

  EXPECT_EQ(segments.conversion_segment(0).candidate(0).value, wave_dash_301c);
  EXPECT_EQ(segments.conversion_segment(0).candidate(0).content_value,
            wave_dash_301c);
}

TEST_F(EngineConverterTest, Issue2029557) {
  // Unittest against http://b/2029557
  // a<tab><F6> raised a DCHECK error.
  auto mock_converter = std::make_shared<MockConverter>();

  EngineConverter converter(mock_converter, request_, config_);
  // Composition (as "a")
  composer_->InsertCharacterPreedit("a");

  // Prediction (as <tab>)
  Segments segments;
  SetAiueo(&segments);
  EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillOnce(DoAll(SetArgPointee<2>(segments), Return(true)));
  EXPECT_TRUE(converter.Predict(*composer_, Context::default_instance()));
  EXPECT_TRUE(converter.IsActive());

  // Transliteration (as <F6>)
  segments.Clear();
  Segment* segment = segments.add_segment();
  segment->set_key("a");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "a";

  FillT13Ns(&segments, composer_.get());
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(converter.ConvertToTransliteration(
      *composer_, Context::default_instance(), transliteration::HIRAGANA));
  EXPECT_TRUE(converter.IsActive());
}

TEST_F(EngineConverterTest, Issue2031986) {
  // Unittest against http://b/2031986
  // aaaaa<Shift+Enter> raised a CRT error.
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  {  // Initialize a suggest result triggered by "aaaa".
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("aaaa");
    converter::Candidate* candidate;
    candidate = segment->add_candidate();
    candidate->value = "AAAA";
    candidate = segment->add_candidate();
    candidate->value = "Aaaa";
    EXPECT_CALL(*mock_converter, StartPrediction(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }
  // Get suggestion
  composer_->InsertCharacterPreedit("aaaa");
  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  EXPECT_TRUE(converter.IsActive());

  {  // Initialize no suggest result triggered by "aaaaa".
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("aaaaa");
    EXPECT_CALL(*mock_converter, StartPrediction(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(false)));
  }
  // Hide suggestion
  composer_->InsertCharacterPreedit("a");
  EXPECT_FALSE(converter.Suggest(*composer_, Context::default_instance()));
  EXPECT_FALSE(converter.IsActive());
}

TEST_F(EngineConverterTest, Issue2040116) {
  // Unittest against http://b/2040116
  //
  // It happens when the first Predict returns results but the next
  // MaybeExpandPrediction does not return any results.  That's a
  // trick by GoogleSuggest.
  auto mock_converter = std::make_shared<MockConverter>();

  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterPreedit("G");

  {
    // Initialize no predict result.
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("G");
    EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(_, _, _))
        .WillOnce(DoAll(SetArgPointee<2>(segments), Return(false)));
  }
  // Get prediction
  EXPECT_FALSE(converter.Predict(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  EXPECT_FALSE(converter.IsActive());

  {
    // Initialize a suggest result triggered by "G".
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("G");
    converter::Candidate* candidate;
    candidate = segment->add_candidate();
    candidate->value = "GoogleSuggest";
    EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(_, _, _))
        .WillOnce(DoAll(SetArgPointee<2>(segments), Return(true)));
  }
  // Get prediction again
  EXPECT_TRUE(converter.Predict(*composer_, Context::default_instance()));
  Mock::VerifyAndClearExpectations(&mock_converter);
  EXPECT_TRUE(converter.IsActive());

  {  // Check the conversion.
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "GoogleSuggest");
  }

  {
    // Initialize no predict result triggered by "G".  It's possible
    // by Google Suggest.
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("G");
    EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(_, _, _))
        .Times(0);
  }
  // Hide prediction
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 0));
  converter.CandidateNext(*composer_, Context::default_instance());
  Mock::VerifyAndClearExpectations(&mock_converter);
  EXPECT_TRUE(converter.IsActive());

  {  // Check the conversion.
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 1);
    EXPECT_EQ(conversion.segment(0).value(), "GoogleSuggest");

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.candidate_size(), 1);
  }
}

TEST_F(EngineConverterTest, GetReadingText) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  const char* kKanjiAiueo = "阿伊宇江於";
  // Set up Segments for reverse conversion.
  Segments reverse_segments;
  Segment* segment;
  segment = reverse_segments.add_segment();
  segment->set_key(kKanjiAiueo);
  converter::Candidate* candidate;
  candidate = segment->add_candidate();
  // For reverse conversion, key is the original kanji string.
  candidate->key = kKanjiAiueo;
  candidate->value = kChars_Aiueo;
  EXPECT_CALL(*mock_converter,
              StartReverseConversion(_, absl::string_view(kKanjiAiueo)))
      .WillOnce(DoAll(SetArgPointee<0>(reverse_segments), Return(true)));
  std::string reading;
  EXPECT_TRUE(converter.GetReadingText(kKanjiAiueo, &reading));
  EXPECT_EQ(reading, kChars_Aiueo);
}

TEST_F(EngineConverterTest, ZeroQuerySuggestion) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  // Set up a mock suggestion result.
  Segments segments;
  Segment* segment;
  segment = segments.add_segment();
  segment->set_key("");
  segment->add_candidate()->value = "search";
  segment->add_candidate()->value = "input";
  EXPECT_CALL(*mock_converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  EXPECT_TRUE(composer_->Empty());
  EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
  EXPECT_TRUE(IsCandidateListVisible(converter));
  EXPECT_TRUE(converter.IsActive());

  {  // Check the output
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_FALSE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    const commands::CandidateWindow& candidate_window =
        output.candidate_window();
    EXPECT_EQ(candidate_window.size(), 2);
    EXPECT_EQ(candidate_window.candidate(0).value(), "search");
    EXPECT_EQ(candidate_window.candidate(1).value(), "input");
  }
}

TEST(EngineConverterResetTest, Reset) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter);
  EXPECT_CALL(*mock_converter, ResetConversion(_));
  converter.Reset();
}

TEST(EngineConverterRevertTest, Revert) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter);
  EXPECT_CALL(*mock_converter, RevertConversion(_, _));
  converter.RevertLearning(10, /*revert_all=*/false);
}

TEST(EngineConverterRevertTest, ConfirmLastCommitLearning) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter);
  EXPECT_CALL(*mock_converter, DiscardConversionRevertState(_));
  EXPECT_CALL(*mock_converter, RevertConversion(_, _)).Times(0);
  converter.ConfirmLearning(10);
}

TEST_F(EngineConverterTest, DeleteCandidateFromHistory) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  EXPECT_CALL(*mock_converter, DeleteCandidateFromHistory(_, _, _))
      .WillRepeatedly(Return(true));

  // No valid segments / focused candidate list
  EXPECT_FALSE(converter.DeleteCandidateFromHistory(std::nullopt));
  EXPECT_FALSE(converter.DeleteCandidateFromHistory(1));

  {
    // Set segments
    Segments segments;
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit(kChars_Aiueo);
    FillT13Ns(&segments, composer_.get());
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    converter.Convert(*composer_, Context::default_instance());
  }
  EXPECT_TRUE(converter.DeleteCandidateFromHistory(std::nullopt));
  EXPECT_TRUE(converter.DeleteCandidateFromHistory(1));
  // Invalid candidate id
  EXPECT_FALSE(converter.DeleteCandidateFromHistory(-100));
}

TEST_F(EngineConverterTest, CommitHead) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterPreedit(kChars_Aiueo);

  size_t committed_size;
  converter.CommitHead(1, *composer_, &committed_size);
  EXPECT_EQ(committed_size, 1);
  composer_->DeleteAt(0);

  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_TRUE(output.has_result());
  EXPECT_FALSE(output.has_candidate_window());

  const commands::Result& result = output.result();
  EXPECT_EQ(result.value(), "あ");
  EXPECT_EQ(result.key(), "あ");
  std::string preedit = composer_->GetStringForPreedit();
  EXPECT_EQ(preedit, "いうえお");

  converter.CommitHead(3, *composer_, &committed_size);
  EXPECT_EQ(committed_size, 3);
  composer_->DeleteAt(0);
  composer_->DeleteAt(0);
  composer_->DeleteAt(0);
  converter.FillOutput(*composer_, &output);
  EXPECT_TRUE(output.has_result());
  EXPECT_FALSE(output.has_candidate_window());

  const commands::Result& result2 = output.result();
  EXPECT_EQ(result2.value(), "いうえ");
  EXPECT_EQ(result2.key(), "いうえ");
  preedit = composer_->GetStringForPreedit();
  EXPECT_EQ(preedit, "お");
}

TEST_F(EngineConverterTest, CommandCandidate) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  SetAiueo(&segments);
  composer_->InsertCharacterPreedit("あいうえお");
  FillT13Ns(&segments, composer_.get());
  // set COMMAND_CANDIDATE.
  SetCommandCandidate(&segments, 0, 0, converter::Candidate::DEFAULT_COMMAND);
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit(kChars_Aiueo);
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  converter.Commit(*composer_, Context::default_instance());
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_FALSE(output.has_result());
}

TEST_F(EngineConverterTest, CommandCandidateWithCommitCommands) {
  const std::string kKamabokono = "かまぼこの";
  const std::string kInbou = "いんぼう";
  composer_->InsertCharacterPreedit(kKamabokono + kInbou);

  {
    // The first candidate is a command candidate, so
    // CommitFirstSegment resets all conversion.
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    Segments segments;
    SetKamaboko(&segments);
    SetCommandCandidate(&segments, 0, 0, converter::Candidate::DEFAULT_COMMAND);
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    converter.Convert(*composer_, Context::default_instance());

    size_t committed_size = 0;
    converter.CommitFirstSegment(*composer_, Context::default_instance(),
                                 &committed_size);
    EXPECT_EQ(committed_size, 0);

    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(converter.IsActive());
    EXPECT_FALSE(output.has_result());
  }

  {
    // The second candidate is a command candidate, so
    // CommitFirstSegment commits all conversion.
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    Segments segments;
    SetKamaboko(&segments);
    SetCommandCandidate(&segments, 1, 0, converter::Candidate::DEFAULT_COMMAND);
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    converter.Convert(*composer_, Context::default_instance());
    EXPECT_FALSE(converter.CanResumeLiveEditing());

    EXPECT_CALL(*mock_converter, CommitSegments(_, ::testing::ElementsAre(0)))
        .WillOnce([](Segments* segs, absl::Span<const int>) {
          segs->mutable_conversion_segment(0)->set_segment_type(
              Segment::SUBMITTED);
          return true;
        });
    size_t committed_size = 0;
    converter.CommitFirstSegment(*composer_, Context::default_instance(),
                                 &committed_size);
    EXPECT_EQ(committed_size, Util::CharsLen(kKamabokono));

    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(converter.IsActive());
    EXPECT_TRUE(output.has_result());
  }

  {
    // The selected suggestion with Id is a command candidate.
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    Segments segments;
    SetAiueo(&segments);
    SetCommandCandidate(&segments, 0, 0, converter::Candidate::DEFAULT_COMMAND);
    EXPECT_CALL(*mock_converter, StartPrediction(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    converter.Suggest(*composer_, Context::default_instance());

    size_t committed_size = 0;
    EXPECT_EQ(converter.CommitSuggestionById(
                  0, *composer_, Context::default_instance(), &committed_size),
              EngineConverter::SuggestionCommit::kCommand);
    EXPECT_EQ(committed_size, 0);
  }

  {
    // The selected suggestion with Index is a command candidate.
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    Segments segments;
    SetAiueo(&segments);
    SetCommandCandidate(&segments, 0, 1, converter::Candidate::DEFAULT_COMMAND);
    EXPECT_CALL(*mock_converter, StartPrediction(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    converter.Suggest(*composer_, Context::default_instance());

    size_t committed_size = 0;
    EXPECT_EQ(converter.CommitSuggestionByIndex(
                  1, *composer_, Context::default_instance(), &committed_size),
              EngineConverter::SuggestionCommit::kCommand);
    EXPECT_EQ(committed_size, 0);
  }
}

TEST_F(EngineConverterTest, ExecuteCommandCandidate) {
  // Enable Incognito mode
  {
    config_->set_incognito_mode(false);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);

    Segments segments;
    SetAiueo(&segments);
    SetCommandCandidate(&segments, 0, 0,
                        converter::Candidate::ENABLE_INCOGNITO_MODE);
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    composer_->InsertCharacterPreedit(kChars_Aiueo);
    EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

    converter.Commit(*composer_, Context::default_instance());
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());

    // The config in the |output| has only the updated value, "off" included,
    // and |config_| keeps the previous value.
    EXPECT_TRUE(output.has_config());
    EXPECT_TRUE(output.config().has_incognito_mode());
    EXPECT_TRUE(output.config().incognito_mode());
    EXPECT_FALSE(config_->incognito_mode());
  }

  // Disable Incognito mode
  {
    config_->set_incognito_mode(false);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);

    Segments segments;
    SetAiueo(&segments);
    SetCommandCandidate(&segments, 0, 0,
                        converter::Candidate::DISABLE_INCOGNITO_MODE);
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    composer_->InsertCharacterPreedit(kChars_Aiueo);
    EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

    converter.Commit(*composer_, Context::default_instance());
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());

    // The config in the |output| has only the updated value, "off" included,
    // and |config_| keeps the previous value.
    EXPECT_TRUE(output.has_config());
    EXPECT_TRUE(output.config().has_incognito_mode());
    EXPECT_FALSE(output.config().incognito_mode());
    EXPECT_FALSE(config_->incognito_mode());
  }

  // Enable Presentation mode
  {
    config_->set_presentation_mode(false);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);

    Segments segments;
    SetAiueo(&segments);
    SetCommandCandidate(&segments, 0, 0,
                        converter::Candidate::ENABLE_PRESENTATION_MODE);
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    composer_->InsertCharacterPreedit(kChars_Aiueo);
    EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

    converter.Commit(*composer_, Context::default_instance());
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());

    // The config in the |output| has only the updated value, "off" included,
    // and |config_| keeps the previous value.
    EXPECT_TRUE(output.has_config());
    EXPECT_TRUE(output.config().has_presentation_mode());
    EXPECT_TRUE(output.config().presentation_mode());
    EXPECT_FALSE(config_->presentation_mode());
  }

  // Disable Presentation mode
  {
    config_->set_incognito_mode(true);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);

    Segments segments;
    SetAiueo(&segments);
    SetCommandCandidate(&segments, 0, 0,
                        converter::Candidate::DISABLE_PRESENTATION_MODE);
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    composer_->InsertCharacterPreedit(kChars_Aiueo);
    EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

    converter.Commit(*composer_, Context::default_instance());
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());

    // The config in the |output| has only the updated value, "off" included,
    // and |config_| keeps the previous value.
    EXPECT_TRUE(output.has_config());
    EXPECT_TRUE(output.config().has_presentation_mode());
    EXPECT_FALSE(output.config().presentation_mode());
    EXPECT_FALSE(config_->presentation_mode());
  }
}

TEST_F(EngineConverterTest, ExecuteLiveCommandCandidates) {
  using Candidate = converter::Candidate;
  const Candidate::Command commands_to_test[] = {
      Candidate::ENABLE_LIVE_CONVERSION,
      Candidate::DISABLE_LIVE_CONVERSION,
  };
  for (const bool live : {false, true}) {
    for (const Candidate::Command command : commands_to_test) {
      SCOPED_TRACE(::testing::Message()
                   << "live=" << live
                   << " command=" << command);
      config_->set_use_live_conversion(live);
      const Config before = *config_;
      Config expected;
      switch (command) {
        case Candidate::ENABLE_LIVE_CONVERSION:
          expected.set_use_live_conversion(true);
          break;
        case Candidate::DISABLE_LIVE_CONVERSION:
          expected.set_use_live_conversion(false);
          break;
        default:
          FAIL() << "Unexpected command";
      }
      auto mock_converter = std::make_shared<MockConverter>();
      EngineConverter converter(mock_converter, request_, config_);
      Segments segments;
      SetAiueo(&segments);
      SetCommandCandidate(&segments, 0, 0, command);
      EXPECT_CALL(*mock_converter, StartConversion(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
      EXPECT_CALL(*mock_converter, CommitSegmentValue(_, _, _)).Times(0);
      EXPECT_CALL(*mock_converter, FinishConversion(_, _)).Times(0);
      composer_->Reset();
      composer_->InsertCharacterPreedit(kChars_Aiueo);
      ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
      EXPECT_FALSE(converter.CanResumeLiveEditing());
      commands::Output output;
      converter.FillOutput(*composer_, &output);
      EXPECT_FALSE(output.has_config());
      converter.Commit(*composer_, Context::default_instance());
      output.Clear();
      converter.PopOutput(*composer_, &output);
      EXPECT_FALSE(output.has_result());
      ASSERT_TRUE(output.has_config());
      EXPECT_EQ(output.config().SerializeAsString(),
                expected.SerializeAsString());
      EXPECT_EQ(config_->SerializeAsString(), before.SerializeAsString());
      output.Clear();
      converter.PopOutput(*composer_, &output);
      EXPECT_FALSE(output.has_config());
    }
  }
}

TEST_F(EngineConverterTest, PropagateConfigToRenderer) {
  // Disable information_list_config()
  {
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    Segments segments;
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    commands::Output output;
    composer_->InsertCharacterPreedit(kChars_Aiueo);
    converter.Convert(*composer_, Context::default_instance());

    EXPECT_FALSE(IsCandidateListVisible(converter));
    output.Clear();
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_config());

    converter.CandidateNext(*composer_, Context::default_instance());
    EXPECT_TRUE(IsCandidateListVisible(converter));
    output.Clear();
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_config());
  }
}

TEST_F(EngineConverterTest, ConversionFail) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  // Conversion fails.
  {
    // segments doesn't have any candidates.
    Segments segments;
    segments.add_segment()->set_key(kChars_Aiueo);
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(false)));
    composer_->InsertCharacterPreedit(kChars_Aiueo);

    // Falls back to composition state.
    EXPECT_FALSE(converter.Convert(*composer_, Context::default_instance()));
    Mock::VerifyAndClearExpectations(&mock_converter);
    EXPECT_FALSE(IsCandidateListVisible(converter));
    EXPECT_TRUE(converter.CheckState(EngineConverterInterface::COMPOSITION));

    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());
    EXPECT_FALSE(IsCandidateListVisible(converter));
  }

  composer_->Reset();

  // Suggestion succeeds and conversion fails.
  {
    Segments segments;
    SetAiueo(&segments);
    EXPECT_CALL(*mock_converter, StartPrediction(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    composer_->InsertCharacterPreedit(kChars_Aiueo);

    EXPECT_TRUE(converter.Suggest(*composer_, Context::default_instance()));
    Mock::VerifyAndClearExpectations(&mock_converter);
    EXPECT_TRUE(IsCandidateListVisible(converter));
    EXPECT_TRUE(converter.CheckState(EngineConverterInterface::SUGGESTION));

    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_TRUE(output.has_candidate_window());

    segments.Clear();
    output.Clear();

    // segments doesn't have any candidates.
    segments.add_segment()->set_key(kChars_Aiueo);
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(false)));

    // Falls back to composition state.
    EXPECT_FALSE(converter.Convert(*composer_, Context::default_instance()));
    Mock::VerifyAndClearExpectations(&mock_converter);
    EXPECT_FALSE(IsCandidateListVisible(converter));
    EXPECT_TRUE(converter.CheckState(EngineConverterInterface::COMPOSITION));

    converter.FillOutput(*composer_, &output);
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());
  }
}

TEST_F(EngineConverterTest, ResetByClientRevision) {
  const int32_t kRevision = 0x1234;

  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Context context;

  // Initialize the session converter with given context age.
  EXPECT_CALL(*mock_converter, ResetConversion(_));
  context.set_revision(kRevision);
  converter.OnStartComposition(context);
  EXPECT_CALL(*mock_converter, RevertConversion(_, _));
  converter.RevertLearning(10, /*revert_all=*/false);

  // OnStartComposition with different context age causes Reset()
  EXPECT_CALL(*mock_converter, ResetConversion(_));
  context.set_revision(kRevision + 1);
  converter.OnStartComposition(context);
}

TEST_F(EngineConverterTest, GetHistoryValueJoinsTheHistorySegments) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  EXPECT_EQ(converter.GetHistoryValue(), "");

  Segments segments;
  for (const char* value : {"昨日", "彼"}) {
    Segment* segment = segments.add_segment();
    segment->set_segment_type(Segment::HISTORY);
    segment->set_key(value);
    segment->add_candidate()->value = value;
  }
  // The text being converted is not history.
  Segment* segment = segments.add_segment();
  segment->set_segment_type(Segment::FREE);
  segment->set_key("はいしゃです");
  segment->add_candidate()->value = "は医者です";
  SetSegments(segments, &converter);

  EXPECT_EQ(converter.GetHistoryValue(), "昨日彼");
}

TEST_F(EngineConverterTest, ResetByPrecedingText) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  // no preceding_text -> Reset should not be called.
  {
    Segments segments;
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());
    for (Segment& segment : segments) {
      segment.set_segment_type(Segment::HISTORY);
    }
    SetSegments(segments, &converter);
    converter.OnStartComposition(Context::default_instance());
    EXPECT_CALL(*mock_converter, RevertConversion(_, _));
    converter.RevertLearning(10, /*revert_all=*/false);
  }

  // preceding_text == history_segments -> Reset should not be called.
  {
    Segments segments;
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());
    for (Segment& segment : segments) {
      segment.set_segment_type(Segment::HISTORY);
    }
    SetSegments(segments, &converter);
    Context context;
    context.set_preceding_text(kChars_Aiueo);
    converter.OnStartComposition(context);
    EXPECT_CALL(*mock_converter, RevertConversion(_, _));
    converter.RevertLearning(10, /*revert_all=*/false);
  }

  // preceding_text == "" && history_segments != "" -> Reset should be called.
  {
    Segments segments;
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());
    for (Segment& segment : segments) {
      segment.set_segment_type(Segment::HISTORY);
    }
    SetSegments(segments, &converter);
    Context context;
    context.set_preceding_text("");
    EXPECT_CALL(*mock_converter, ResetConversion(_));
    converter.OnStartComposition(context);
    EXPECT_CALL(*mock_converter, RevertConversion(_, _));
    converter.RevertLearning(10, /*revert_all=*/false);
  }

  // preceding_text != "" && preceding_text.EndsWith(history_segments).
  //    -> Reset should not be called.
  {
    Segments segments;
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());
    for (Segment& segment : segments) {
      segment.set_segment_type(Segment::HISTORY);
    }
    SetSegments(segments, &converter);
    Context context;
    context.set_preceding_text(kChars_Aiueo);
    converter.OnStartComposition(context);
  }

  // preceding_text != "" && history_segments.EndsWith(preceding_text).
  //    -> Reset should not be called.
  {
    Segments segments;
    SetAiueo(&segments);
    composer_->InsertCharacterPreedit("あいうえお");
    FillT13Ns(&segments, composer_.get());
    for (Segment& segment : segments) {
      segment.set_segment_type(Segment::HISTORY);
    }
    SetSegments(segments, &converter);
    Context context;
    context.set_preceding_text(kChars_Aiueo);
    converter.OnStartComposition(context);
    EXPECT_CALL(*mock_converter, RevertConversion(_, _));
    converter.RevertLearning(10, /*revert_all=*/false);
  }
}

TEST_F(EngineConverterTest, ReconstructHistoryByPrecedingText) {
  constexpr uint16_t kId = 1234;
  constexpr char kKey[] = "1";
  constexpr char kValue[] = "1";

  // Set up the result which mock_converter.ReconstructHistory() returns.
  Segments mock_result;
  {
    Segment* segment = mock_result.add_segment();
    segment->set_key(kKey);
    segment->set_segment_type(Segment::HISTORY);
    converter::Candidate* candidate = segment->push_back_candidate();
    candidate->rid = kId;
    candidate->lid = kId;
    candidate->content_key = kKey;
    candidate->key = kKey;
    candidate->content_value = kValue;
    candidate->value = kValue;
    candidate->attributes = converter::Attribute::NO_LEARNING;
  }

  // With revision
  {
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);

    EXPECT_CALL(*mock_converter, ReconstructHistory(_, absl::string_view(kKey)))
        .WillOnce(DoAll(SetArgPointee<0>(mock_result), Return(true)));

    Context context;
    context.set_revision(0);
    context.set_preceding_text(kKey);
    // History segments should be reconstructed by this call.
    converter.OnStartComposition(context);
    EXPECT_THAT(GetSegments(converter), EqualsSegments(mock_result));

    // Increment the revision. Since the history segments for kKey was already
    // constructed, ReconstructHistory should not be called.
    context.set_revision(1);
    context.set_preceding_text(kKey);
    converter.OnStartComposition(context);
  }

  // Without revision
  {
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);

    EXPECT_CALL(*mock_converter, ReconstructHistory(_, absl::string_view(kKey)))
        .WillOnce(DoAll(SetArgPointee<0>(mock_result), Return(true)));

    Context context;
    context.set_preceding_text(kKey);
    converter.OnStartComposition(context);
    // History segments should be reconstructed by this call.
    converter.OnStartComposition(context);
    EXPECT_THAT(GetSegments(converter), EqualsSegments(mock_result));

    // Revision is not present but, since the history segments for kKey was
    // already constructed, ReconstructHistory should not be called.
    context.set_preceding_text(kKey);
    converter.OnStartComposition(context);
  }
}

// Test whether Request::candidate_page_size is correctly propagated to
// CandidateList.page_size in EngineConverter.  The tests for the behavior
// of CandidateList.page_size is in session/internal/candidate_list_test.cc
TEST_F(EngineConverterTest, CandidatePageSize) {
  constexpr size_t kPageSize = 3;
  request_->set_candidate_page_size(kPageSize);
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  EXPECT_EQ(GetCandidateList(converter).page_size(), kPageSize);
}

// Test output.result.tokens is filled on commit.
TEST_F(EngineConverterTest, ResultTokens) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  {
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key("きょうは");
    candidate = segment->add_candidate();
    candidate->key = "きょうは";
    candidate->value = "今日は";
    candidate->content_key = "きょう";
    candidate->content_value = "今日";
    candidate->lid = 100;
    candidate->rid = 101;
  }
  {
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key("はれ");
    candidate = segment->add_candidate();
    candidate->key = "はれ";
    candidate->value = "晴れ";
    candidate->content_key = candidate->key;
    candidate->content_value = candidate->value;
    candidate->lid = 200;
    candidate->rid = 201;
  }
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("きょうははれ");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.IsActive());

  commands::Output output;
  converter.Commit(*composer_, Context::default_instance());
  converter.FillOutput(*composer_, &output);

  EXPECT_TRUE(output.has_result());
  EXPECT_EQ(output.result().tokens_size(), 3);
  EXPECT_EQ(output.result().tokens(0).key(), "きょう");
  EXPECT_EQ(output.result().tokens(0).value(), "今日");
  EXPECT_EQ(output.result().tokens(0).lid(), 100);
  EXPECT_EQ(output.result().tokens(0).rid(), -1);

  EXPECT_EQ(output.result().tokens(1).key(), "は");
  EXPECT_EQ(output.result().tokens(1).value(), "は");
  EXPECT_EQ(output.result().tokens(1).lid(), -1);
  EXPECT_EQ(output.result().tokens(1).rid(), 101);

  EXPECT_EQ(output.result().tokens(2).key(), "はれ");
  EXPECT_EQ(output.result().tokens(2).value(), "晴れ");
  EXPECT_EQ(output.result().tokens(2).lid(), 200);
  EXPECT_EQ(output.result().tokens(2).rid(), 201);
}

TEST_F(EngineConverterTest, ResultTokensWithInnerSegements) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  {
    Segment* segment = segments.add_segment();
    converter::Candidate* candidate;
    segment->set_key("きょうははれ");
    candidate = segment->add_candidate();
    candidate->key = "きょうははれ";
    candidate->value = "今日は晴れ";
    candidate->content_key = "きょうははれ";
    candidate->content_value = "今日は晴れ";
    candidate->lid = 100;
    candidate->rid = 201;
    candidate->inner_segment_boundary = converter::BuildInnerSegmentBoundary(
        {// len("きょうは"), len("今日"), len("きょう"), len("今日")
         {12, 9, 9, 6},
         // len("はれ"), len("晴れ"), len("はれ"), len("晴れ")
         {6, 6, 6, 6}},
        candidate->key, candidate->value);
  }
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("きょうははれ");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.IsActive());

  commands::Output output;
  converter.Commit(*composer_, Context::default_instance());
  converter.FillOutput(*composer_, &output);

  EXPECT_TRUE(output.has_result());
  EXPECT_EQ(output.result().tokens_size(), 3);
  EXPECT_EQ(output.result().tokens(0).key(), "きょう");
  EXPECT_EQ(output.result().tokens(0).value(), "今日");
  EXPECT_EQ(output.result().tokens(0).lid(), 100);
  EXPECT_EQ(output.result().tokens(0).rid(), -1);

  EXPECT_EQ(output.result().tokens(1).key(), "は");
  EXPECT_EQ(output.result().tokens(1).value(), "は");
  EXPECT_EQ(output.result().tokens(1).lid(), -1);
  EXPECT_EQ(output.result().tokens(1).rid(), -1);

  EXPECT_EQ(output.result().tokens(2).key(), "はれ");
  EXPECT_EQ(output.result().tokens(2).value(), "晴れ");
  EXPECT_EQ(output.result().tokens(2).lid(), -1);
  EXPECT_EQ(output.result().tokens(2).rid(), 201);
}

TEST_F(EngineConverterTest, CommitContext) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  EXPECT_CALL(*mock_converter, CommitContext(_)).WillOnce(Return());
  converter.CommitContext(*composer_, Context::default_instance());
}

TEST_F(EngineConverterTest, FullSentenceCandidateInConversion) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  {
    Segment* seg0 = segments.add_segment();
    seg0->set_key("わたしは");
    converter::Candidate* cand0 = seg0->add_candidate();
    cand0->value = "私";
    cand0->key = "わたし";
    cand0->content_key = "わたし";

    converter::Candidate* cand1 = seg0->add_candidate();
    cand1->value = "私は";
    cand1->key = "わたしは";
    cand1->content_key = "わたしは";
    cand1->converted_segment_count = 2;
    cand1->lid = 10;
    cand1->rid = 20;

    Segment* seg1 = segments.add_segment();
    seg1->set_key("は");
    converter::Candidate* cand2 = seg1->add_candidate();
    cand2->value = "は";
    cand2->key = "は";
    cand2->content_key = "は";
  }

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("わたしは");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.IsActive());

  // Default: candidate 0 is focused -> 2 segments rendered
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_preedit());
    EXPECT_EQ(output.preedit().segment_size(), 2);
    EXPECT_EQ(output.preedit().segment(0).value(), "私");
    EXPECT_EQ(output.preedit().segment(1).value(), "は");
  }

  // Move candidate to candidate 1 (FULL_SENTENCE)
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());

  // Now candidate 1 is focused -> 1 segment rendered for the full sentence
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_preedit());
    EXPECT_EQ(output.preedit().segment_size(), 1);
    EXPECT_EQ(output.preedit().segment(0).value(), "私は");
  }

  // Commit the conversion with candidate 1 (FULL_SENTENCE)
  EXPECT_CALL(*mock_converter,
              CommitConversionSegments(_, ::testing::ElementsAre(1)))
      .WillOnce(Return(true));
  EXPECT_CALL(*mock_converter, FinishConversion(_, _)).WillOnce(Return());

  commands::Output output;
  converter.Commit(*composer_, Context::default_instance());
  converter.FillOutput(*composer_, &output);

  EXPECT_TRUE(output.has_result());
  EXPECT_EQ(output.result().value(), "私は");
  EXPECT_EQ(output.result().key(), "わたしは");
}

TEST_F(EngineConverterTest, MultiSegmentCandidateAtNonZeroIndex) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  {
    Segment* seg0 = segments.add_segment();
    seg0->set_key("きょう");
    converter::Candidate* cand0 = seg0->add_candidate();
    cand0->value = "今日";
    cand0->key = "きょう";
    cand0->content_key = "きょう";

    Segment* seg1 = segments.add_segment();
    seg1->set_key("はいい");
    converter::Candidate* cand1_0 = seg1->add_candidate();
    cand1_0->value = "は";
    cand1_0->key = "は";
    cand1_0->content_key = "は";

    converter::Candidate* cand1_1 = seg1->add_candidate();
    cand1_1->value = "は良い";
    cand1_1->key = "はいい";
    cand1_1->content_key = "はいい";
    cand1_1->converted_segment_count = 2;

    Segment* seg2 = segments.add_segment();
    seg2->set_key("いい");
    converter::Candidate* cand2_0 = seg2->add_candidate();
    cand2_0->value = "良い";
    cand2_0->key = "いい";
    cand2_0->content_key = "いい";
  }

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("きょうはいい");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.IsActive());

  // Focus segment 1
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 0))
      .WillOnce(Return(true));
  converter.SegmentFocusRight();

  // Select candidate 1 on segment 1 (converted_segment_count = 2)
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 1, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());

  // Preedit should show 2 segments: seg 0 ("今日", unfocused) and seg 1
  // ("は良い", focused)
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_preedit());
    EXPECT_EQ(output.preedit().segment_size(), 2);
    EXPECT_EQ(output.preedit().segment(0).value(), "今日");
    EXPECT_EQ(output.preedit().segment(1).value(), "は良い");
  }
}

TEST_F(EngineConverterTest, ResizeMultiSegmentCandidateWidth) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  {
    Segment* seg0 = segments.add_segment();
    seg0->set_key("わたしの");
    converter::Candidate* cand0_0 = seg0->add_candidate();
    cand0_0->value = "私の";
    cand0_0->key = "わたしの";
    cand0_0->content_key = "わたしの";

    converter::Candidate* cand0_1 = seg0->add_candidate();
    cand0_1->value = "私の名前は";
    cand0_1->key = "わたしのなまえは";
    cand0_1->content_key = "わたしのなまえは";
    cand0_1->converted_segment_count = 2;

    Segment* seg1 = segments.add_segment();
    seg1->set_key("なまえは");
    converter::Candidate* cand1_0 = seg1->add_candidate();
    cand1_0->value = "名前は";
    cand1_0->key = "なまえは";
    cand1_0->content_key = "なまえは";

    Segment* seg2 = segments.add_segment();
    seg2->set_key("なかのです");
    converter::Candidate* cand2_0 = seg2->add_candidate();
    cand2_0->value = "中野です";
    cand2_0->key = "なかのです";
    cand2_0->content_key = "なかのです";
  }

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("わたしのなまえはなかのです");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.IsActive());

  // Select candidate 1 on segment 0 ("私の名前は", key length = 8)
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());

  // Shrink segment width by 1.
  // Original segment 0 has key_len = 4, but selected candidate has key_len = 8.
  // Target key length is 8 - 1 = 7.
  EXPECT_CALL(*mock_converter,
              ResizeSegments(_, _, 0, ::testing::ElementsAre(7)))
      .WillOnce(Return(true));
  converter.SegmentWidthShrink(*composer_, Context::default_instance());
}

TEST_F(EngineConverterTest, ResizeMultiSegmentBackToExistingBoundary) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "きょう", "今日");
  auto* joined = segments.mutable_conversion_segment(0)->add_candidate();
  joined->key = joined->content_key = "きょうは";
  joined->value = joined->content_value = "今日は";
  joined->converted_segment_count = 2;
  AddSegmentWithSingleCandidate(&segments, "は", "は");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  composer_->InsertCharacterPreedit("きょうは");
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());
  ASSERT_EQ(GetSegmentSpan(converter, 0), 2);

  // The requested length is already the length of the first raw segment.
  // The rewriter may still offer the joined candidate after the resize.
  segments.mutable_conversion_segment(0)->move_candidate(1, 0);
  EXPECT_CALL(*mock_converter,
              ResizeSegments(_, _, 0, ::testing::ElementsAre(3)))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
  converter.SegmentWidthShrink(*composer_, Context::default_instance());
  ASSERT_EQ(GetSegmentSpan(converter, 0), 1);
  EXPECT_EQ(GetSegments(converter).conversion_segment(0).candidate(0).value,
            "今日");
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());
  EXPECT_EQ(GetSegmentSpan(converter, 0), 2);
}

TEST_F(EngineConverterTest, FocusRightAfterMultiSegmentCandidateSelection) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  {
    Segment* seg0 = segments.add_segment();
    seg0->set_key("わたしの");
    converter::Candidate* cand0_0 = seg0->add_candidate();
    cand0_0->value = "私の";
    cand0_0->key = "わたしの";
    cand0_0->content_key = "わたしの";

    converter::Candidate* cand0_1 = seg0->add_candidate();
    cand0_1->value = "私の名前は";
    cand0_1->key = "わたしのなまえは";
    cand0_1->content_key = "わたしのなまえは";
    cand0_1->converted_segment_count = 2;

    Segment* seg1 = segments.add_segment();
    seg1->set_key("なまえは");
    converter::Candidate* cand1_0 = seg1->add_candidate();
    cand1_0->value = "名前は";
    cand1_0->key = "なまえは";
    cand1_0->content_key = "なまえは";

    Segment* seg2 = segments.add_segment();
    seg2->set_key("なかのです");
    converter::Candidate* cand2_0 = seg2->add_candidate();
    cand2_0->value = "中野です";
    cand2_0->key = "なかのです";
    cand2_0->content_key = "なかのです";
  }

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("わたしのなまえはなかのです");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.IsActive());

  // Select candidate 1 on segment 0 ("私の名前は", converted_segment_count = 2)
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());

  // Focus right. SegmentFix commits segment 0 candidate 1.
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.SegmentFocusRight();

  // The focused segment should now be "なかのです" (index 2 in the 3-segment
  // list when converter mock does not resize segments). Shrinking this segment
  // should request four characters at index 2.
  EXPECT_CALL(*mock_converter,
              ResizeSegments(_, _, 2, ::testing::ElementsAre(4)))
      .WillOnce(Return(true));
  converter.SegmentWidthShrink(*composer_, Context::default_instance());
}

TEST_F(EngineConverterTest, KeepResizeFocusAfterRestoringMultiSegmentChoice) {
  config_->set_use_live_conversion(true);
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments initial;
  AddSegmentWithSingleCandidate(&initial, "わたしの", "私の");
  auto* joined = initial.mutable_conversion_segment(0)->add_candidate();
  joined->key = joined->content_key = "わたしのなまえは";
  joined->value = joined->content_value = "私の名前は";
  joined->converted_segment_count = 2;
  AddSegmentWithSingleCandidate(&initial, "なまえは", "名前は");
  AddSegmentWithSingleCandidate(&initial, "なかのです", "中野です");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(initial), Return(true)));
  composer_->InsertCharacterPreedit("わたしのなまえはなかのです");
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 1))
      .WillOnce(FixSegmentValue);
  converter.SegmentFocusRight();
  ASSERT_EQ(GetSegmentIndex(converter), 2);

  // Shrinking なかのです creates a fourth segment. Restoring the earlier
  // choice joins the first two, shifting なかので from index 2 to index 1.
  Segments shrunk;
  AddSegmentWithSingleCandidate(&shrunk, "わたしの", "私の");
  AddSegmentWithSingleCandidate(&shrunk, "なまえは", "名前は");
  AddSegmentWithSingleCandidate(&shrunk, "なかので", "中野で");
  AddSegmentWithSingleCandidate(&shrunk, "す", "す");
  EXPECT_CALL(*mock_converter,
              ResizeSegments(_, _, 2, ::testing::ElementsAre(4)))
      .WillOnce(DoAll(SetArgPointee<0>(shrunk), Return(true)));
  Segments restored;
  AddSegmentWithSingleCandidate(&restored, "わたしのなまえは", "わたしのなまえは");
  AddSegmentWithSingleCandidate(&restored, "なかので", "中野で");
  AddSegmentWithSingleCandidate(&restored, "す", "す");
  EXPECT_CALL(*mock_converter,
              ResizeSegments(_, _, 0, ::testing::ElementsAre(8, 4, 1)))
      .WillOnce(DoAll(SetArgPointee<0>(restored), Return(true)));
  converter.SegmentWidthShrink(*composer_, Context::default_instance());

  commands::Output output;
  converter.FillOutput(*composer_, &output);
  ASSERT_EQ(output.preedit().segment_size(), 3);
  EXPECT_EQ(output.preedit().segment(0).value(), "私の名前は");
  EXPECT_EQ(output.preedit().segment(1).key(), "なかので");
  EXPECT_EQ(output.preedit().segment(1).annotation(),
            commands::Preedit::Segment::HIGHLIGHT);
  EXPECT_EQ(output.preedit().segment(2).key(), "す");
  EXPECT_EQ(GetSegmentIndex(converter), 1);
}

TEST_F(EngineConverterTest, FocusLeftAfterMultiSegmentCandidateSelection) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  {
    Segment* seg0 = segments.add_segment();
    seg0->set_key("わたしの");
    converter::Candidate* cand0_0 = seg0->add_candidate();
    cand0_0->value = "私の";
    cand0_0->key = "わたしの";
    cand0_0->content_key = "わたしの";
    converter::Candidate* cand0_1 = seg0->add_candidate();
    cand0_1->value = "私の名前は";
    cand0_1->key = "わたしのなまえは";
    cand0_1->content_key = "わたしのなまえは";
    cand0_1->converted_segment_count = 2;

    Segment* seg1 = segments.add_segment();
    seg1->set_key("なまえは");
    converter::Candidate* cand1_0 = seg1->add_candidate();
    cand1_0->value = "名前は";
    cand1_0->key = "なまえは";
    cand1_0->content_key = "なまえは";

    Segment* seg2 = segments.add_segment();
    seg2->set_key("なかのです");
    converter::Candidate* cand2_0 = seg2->add_candidate();
    cand2_0->value = "中野です";
    cand2_0->key = "なかのです";
    cand2_0->content_key = "なかのです";
  }

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("わたしのなまえはなかのです");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.IsActive());

  // Select candidate 1 on segment 0 ("私の名前は", converted_segment_count = 2)
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());

  // Focus right -> moves to "中野です" (index 2).
  // CommitSegmentValue moves candidate to position 0 without erasing segments.
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 1))
      .WillOnce(FixSegmentValue);
  converter.SegmentFocusRight();
  EXPECT_EQ(GetSegmentIndex(converter), 2);

  // Focus left -> moves back to "私の名前は" (index 0) because
  // GetSegmentSpan(0) == 2.
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 2, 0))
      .WillOnce(Return(true));
  converter.SegmentFocusLeft();
  EXPECT_EQ(GetSegmentIndex(converter), 0);

  // Check preedit with "私の名前は" selected: [私の名前は] 中野です
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_preedit());
    EXPECT_EQ(output.preedit().segment_size(), 2);
    EXPECT_EQ(output.preedit().segment(0).value(), "私の名前は");
    EXPECT_EQ(output.preedit().segment(1).value(), "中野です");
  }

  // Enter must skip 名前は even though promoting ID 1 makes that ID refer
  // to the shorter 私の. Keep the original converter for the next-key case.
  {
    std::unique_ptr<EngineConverter> to_commit(converter.Clone());
    EXPECT_CALL(*mock_converter,
                CommitConversionSegments(_, ::testing::ElementsAre(1, 0)))
        .WillOnce(Return(true));
    to_commit->Commit(*composer_, Context::default_instance());
    EXPECT_EQ(GetResult(*to_commit).value(), "私の名前は中野です");
  }

  // Wrap to the original first candidate "私の".
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 0))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());

  // Preedit should now restore "名前は": [私の] 名前は 中野です
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_preedit());
    EXPECT_EQ(output.preedit().segment_size(), 3);
    EXPECT_EQ(output.preedit().segment(0).value(), "私の");
    EXPECT_EQ(output.preedit().segment(1).value(), "名前は");
    EXPECT_EQ(output.preedit().segment(2).value(), "中野です");
  }
}

TEST_F(EngineConverterTest, FocusNavigationWithSpan3Candidate) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  {
    Segment* seg0 = segments.add_segment();
    seg0->set_key("とうきょう");
    converter::Candidate* cand0_0 = seg0->add_candidate();
    cand0_0->value = "東京";
    cand0_0->key = "とうきょう";
    converter::Candidate* cand0_1 = seg0->add_candidate();
    cand0_1->value = "東京都渋谷区";
    cand0_1->key = "とうきょうとしぶやく";
    cand0_1->converted_segment_count = 3;

    Segment* seg1 = segments.add_segment();
    seg1->set_key("と");
    converter::Candidate* cand1_0 = seg1->add_candidate();
    cand1_0->value = "都";
    cand1_0->key = "と";

    Segment* seg2 = segments.add_segment();
    seg2->set_key("しぶやく");
    converter::Candidate* cand2_0 = seg2->add_candidate();
    cand2_0->value = "渋谷区";
    cand2_0->key = "しぶやく";

    Segment* seg3 = segments.add_segment();
    seg3->set_key("に");
    converter::Candidate* cand3_0 = seg3->add_candidate();
    cand3_0->value = "に";
    cand3_0->key = "に";
  }

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("とうきょうとしぶやくに");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.IsActive());

  // Select candidate 1 on segment 0 ("東京都渋谷区", converted_segment_count =
  // 3)
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());

  // Focus right -> moves to "に" (index 3).
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 1))
      .WillOnce(FixSegmentValue);
  converter.SegmentFocusRight();
  EXPECT_EQ(GetSegmentIndex(converter), 3);

  // Focus left -> moves back to "東京都渋谷区" (index 0) because
  // GetSegmentSpan(0) == 3.
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 3, 0))
      .WillOnce(Return(true));
  converter.SegmentFocusLeft();
  EXPECT_EQ(GetSegmentIndex(converter), 0);

  // Check preedit: [東京都渋谷区] に
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_preedit());
    EXPECT_EQ(output.preedit().segment_size(), 2);
    EXPECT_EQ(output.preedit().segment(0).value(), "東京都渋谷区");
    EXPECT_EQ(output.preedit().segment(1).value(), "に");
  }

  // Wrap to the original first candidate "東京".
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 0))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());

  // Preedit should restore all segments: [東京] 都 渋谷区 に
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_preedit());
    EXPECT_EQ(output.preedit().segment_size(), 4);
    EXPECT_EQ(output.preedit().segment(0).value(), "東京");
    EXPECT_EQ(output.preedit().segment(1).value(), "都");
    EXPECT_EQ(output.preedit().segment(2).value(), "渋谷区");
    EXPECT_EQ(output.preedit().segment(3).value(), "に");
  }
}

TEST_F(EngineConverterTest,
       FocusNavigationWithMiddleSegmentMultiSegmentCandidate) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  {
    Segment* seg0 = segments.add_segment();
    seg0->set_key("きょうは");
    converter::Candidate* cand0_0 = seg0->add_candidate();
    cand0_0->value = "今日は";
    cand0_0->key = "きょうは";

    Segment* seg1 = segments.add_segment();
    seg1->set_key("いい");
    converter::Candidate* cand1_0 = seg1->add_candidate();
    cand1_0->value = "良い";
    cand1_0->key = "いい";
    converter::Candidate* cand1_1 = seg1->add_candidate();
    cand1_1->value = "いい天気";
    cand1_1->key = "いいてんき";
    cand1_1->converted_segment_count = 2;

    Segment* seg2 = segments.add_segment();
    seg2->set_key("てんき");
    converter::Candidate* cand2_0 = seg2->add_candidate();
    cand2_0->value = "天気";
    cand2_0->key = "てんき";

    Segment* seg3 = segments.add_segment();
    seg3->set_key("ですね");
    converter::Candidate* cand3_0 = seg3->add_candidate();
    cand3_0->value = "ですね";
    cand3_0->key = "ですね";
  }

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("きょうはいいてんきですね");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.IsActive());

  // Focus right from seg 0 to seg 1.
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 0))
      .WillOnce(Return(true));
  converter.SegmentFocusRight();
  EXPECT_EQ(GetSegmentIndex(converter), 1);

  // Select candidate 1 on segment 1 ("いい天気", converted_segment_count = 2)
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 1, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());

  // Focus right -> moves to "ですね" (index 3).
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 1, 1))
      .WillOnce(FixSegmentValue);
  converter.SegmentFocusRight();
  EXPECT_EQ(GetSegmentIndex(converter), 3);

  // Focus left -> moves back to "いい天気" (index 1) because GetSegmentSpan(1)
  // == 2.
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 3, 0))
      .WillOnce(Return(true));
  converter.SegmentFocusLeft();
  EXPECT_EQ(GetSegmentIndex(converter), 1);

  // Check preedit: 今日は [いい天気] ですね
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_preedit());
    EXPECT_EQ(output.preedit().segment_size(), 3);
    EXPECT_EQ(output.preedit().segment(0).value(), "今日は");
    EXPECT_EQ(output.preedit().segment(1).value(), "いい天気");
    EXPECT_EQ(output.preedit().segment(2).value(), "ですね");
  }

  // Wrap to the original first candidate "良い".
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 1, 0))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());

  // Preedit should restore segment 2: 今日は [良い] 天気 ですね
  {
    commands::Output output;
    converter.FillOutput(*composer_, &output);
    EXPECT_TRUE(output.has_preedit());
    EXPECT_EQ(output.preedit().segment_size(), 4);
    EXPECT_EQ(output.preedit().segment(0).value(), "今日は");
    EXPECT_EQ(output.preedit().segment(1).value(), "良い");
    EXPECT_EQ(output.preedit().segment(2).value(), "天気");
    EXPECT_EQ(output.preedit().segment(3).value(), "ですね");
  }
}

TEST_F(EngineConverterTest, Commit_FullSentenceCandidate) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  Segment* seg0 = segments.add_segment();
  seg0->set_key("わたしは");
  converter::Candidate* cand0 = seg0->push_back_candidate();
  cand0->value = "私は中野です";
  cand0->key = "わたしはなかのです";
  cand0->converted_segment_count = 2;

  Segment* seg1 = segments.add_segment();
  seg1->set_key("なかのです");
  converter::Candidate* cand1 = seg1->push_back_candidate();
  cand1->value = "中野です";
  cand1->key = "なかのです";

  composer_->InsertCharacterPreedit("わたしはなかのです");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  // Commit with a full-sentence candidate selected on segment 0.
  EXPECT_CALL(*mock_converter,
              CommitConversionSegments(_, ::testing::ElementsAre(0)))
      .WillOnce(Return(true));
  EXPECT_CALL(*mock_converter, FinishConversion(_, _));
  converter.Commit(*composer_, commands::Context::default_instance());
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_TRUE(output.has_result());
  EXPECT_EQ(output.result().value(), "私は中野です");
}

TEST_F(EngineConverterTest, SameValueWithDifferentCoverageIsSelectable) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments original;
  AddSegmentWithSingleCandidate(&original, "1+", "1+");
  AddSegmentWithSingleCandidate(&original, "0=", "0=");
  composer_->InsertCharacterPreedit("1+0=");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(original), Return(true)));
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  // After the edit, the first digit and the result have the same spelling.
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "1", "1");
  segments.set_resized(true);
  segments.mutable_conversion_segment(0)->set_segment_type(
      Segment::FIXED_BOUNDARY);
  auto* result = segments.mutable_conversion_segment(0)->add_candidate();
  result->key = result->content_key = "1+0=";
  result->value = result->content_value = "1";
  result->converted_segment_count = 2;
  AddSegmentWithSingleCandidate(&segments, "+0=", "+0=");
  EXPECT_CALL(*mock_converter,
              ResizeSegments(_, _, 0, ::testing::ElementsAre(1)))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
  converter.SegmentWidthShrink(*composer_, Context::default_instance());
  ASSERT_EQ(GetSegmentSpan(converter, 0), 1);
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  ASSERT_TRUE(converter.CandidateMoveToId(1, *composer_));
  EXPECT_EQ(GetSegmentSpan(converter, 0), 2);
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  ASSERT_EQ(output.preedit().segment_size(), 1);
  EXPECT_EQ(output.preedit().segment(0).key(), "1+0=");
  EXPECT_EQ(output.preedit().segment(0).value(), "1");
}

TEST_F(EngineConverterTest, ResizeSkipsIneligibleNewFirstCandidate) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments original;
  AddSegmentWithSingleCandidate(&original, "あい", "愛");
  composer_->InsertCharacterPreedit("あい");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(original), Return(true)));
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  Segments resized;
  resized.set_resized(true);
  AddSegmentWithSingleCandidate(&resized, "あ", "設定");
  AddSegmentWithSingleCandidate(&resized, "い", "い");
  Segment* first = resized.mutable_conversion_segment(0);
  first->set_segment_type(Segment::FIXED_BOUNDARY);
  first->mutable_candidate(0)->attributes =
      converter::Attribute::COMMAND_CANDIDATE;
  auto* ordinary = first->add_candidate();
  ordinary->key = ordinary->content_key = "あ";
  ordinary->value = ordinary->content_value = "亜";
  EXPECT_CALL(*mock_converter,
              ResizeSegments(_, _, 0, ::testing::ElementsAre(1)))
      .WillOnce(DoAll(SetArgPointee<0>(resized), Return(true)));
  converter.SegmentWidthShrink(*composer_, Context::default_instance());
  const auto& selected = GetSegments(converter).conversion_segment(0);
  EXPECT_EQ(selected.candidate(0).value, "亜");
  EXPECT_EQ(selected.candidate(1).value, "設定");
  EXPECT_EQ(selected.segment_type(), Segment::FIXED_BOUNDARY);
}

TEST_F(EngineConverterTest, FocusFallsBackToReadingWithoutAutoSelectingCommands) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "あ", "あ");
  AddSegmentWithSingleCandidate(&segments, "い", "い");
  composer_->InsertCharacterPreedit("あい");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 0))
      .WillOnce([](Segments* segs, size_t, int) {
        Segment* first = segs->mutable_conversion_segment(0);
        first->mutable_candidate(0)->ranking_constraints =
            converter::RankingConstraint::NO_TOP;
        auto* command = first->add_candidate();
        command->value = "設定";
        command->attributes = converter::Attribute::COMMAND_CANDIDATE;
        auto* joined = first->push_front_candidate();
        joined->key = "あい";
        joined->value = "愛";
        joined->converted_segment_count = 2;
        first->set_segment_type(Segment::FIXED_VALUE);
        return true;
      });
  converter.SegmentFocusRight();
  const auto& first = GetSegments(converter).conversion_segment(0);
  EXPECT_EQ(first.candidate(0).value, "あ");
  EXPECT_EQ(first.candidate(0).attributes, converter::Attribute::NO_LEARNING);
  EXPECT_EQ(first.candidates_size(), 4);
  EXPECT_EQ(first.segment_type(), Segment::FIXED_BOUNDARY);
}

TEST_F(EngineConverterTest, FocusKeepsExplicitChoiceReservedForSelection) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "あ", "あ");
  auto* choice = segments.mutable_conversion_segment(0)->add_candidate();
  choice->key = choice->content_key = "あ";
  choice->value = choice->content_value = "亜";
  choice->ranking_constraints = converter::RankingConstraint::NO_TOP;
  AddSegmentWithSingleCandidate(&segments, "い", "い");
  composer_->InsertCharacterPreedit("あい");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  ASSERT_TRUE(converter.CandidateMoveToId(1, *composer_));
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 1))
      .WillOnce(FixSegmentValue);
  converter.SegmentFocusRight();
  const auto& first = GetSegments(converter).conversion_segment(0);
  EXPECT_EQ(first.candidate(0).value, "亜");
  EXPECT_EQ(first.segment_type(), Segment::FIXED_VALUE);
}

TEST_F(EngineConverterTest, FocusKeepsWholeCandidatesOnEachSide) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  Segment* seg0 = segments.add_segment();
  seg0->set_key("きょうは");
  converter::Candidate* cand0 = seg0->push_back_candidate();
  cand0->value = "今日は";
  cand0->key = "きょうは";
  cand0->converted_segment_count = 1;

  Segment* seg1 = segments.add_segment();
  seg1->set_key("いいてんき");
  converter::Candidate* cand1 = seg1->push_back_candidate();
  cand1->value = "いい天気ですね";
  cand1->key = "いいてんきですね";
  cand1->converted_segment_count = 2;

  Segment* seg2 = segments.add_segment();
  seg2->set_key("ですね");
  converter::Candidate* cand2 = seg2->push_back_candidate();
  cand2->value = "ですね";
  cand2->key = "ですね";
  cand2->converted_segment_count = 1;

  composer_->InsertCharacterPreedit("きょうはいいてんきですね");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  // Initially focus is at seg0.
  EXPECT_EQ(GetSegmentIndex(converter), 0);
  EXPECT_EQ(GetSegmentSpan(converter, 0), 1);
  EXPECT_EQ(GetSegmentSpan(converter, 1), 2);
  EXPECT_EQ(GetSegmentSpan(converter, 2), 1);

  // Simulate a new automatic candidate crossing the requested focus.
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 0))
      .WillOnce([](Segments* segs, size_t, int) {
        auto* joined = segs->mutable_conversion_segment(0)->push_front_candidate();
        joined->key = "きょうはいいてんき";
        joined->value = "今日はいい天気";
        joined->converted_segment_count = 2;
        return true;
      });
  converter.SegmentFocusRight();
  EXPECT_EQ(GetSegmentIndex(converter), 1);

  // The converter itself must see the same choice as the preedit. Truncating
  // just the displayed span would let CommitSegments merge the next segment.
  const Segment& first = GetSegments(converter).conversion_segment(0);
  EXPECT_EQ(first.candidate(0).effective_converted_segment_count(), 1);
  EXPECT_EQ(first.candidate(0).key, "きょうは");
  EXPECT_EQ(first.candidate(1).effective_converted_segment_count(), 2);
  EXPECT_EQ(GetSegmentSpan(converter, 0), 1);
  // GetSegmentSpan for current and later segments should return their normal
  // counts.
  EXPECT_EQ(GetSegmentSpan(converter, 1), 2);
  EXPECT_EQ(GetSegmentSpan(converter, 2), 1);

  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_TRUE(output.has_preedit());
  ASSERT_EQ(output.preedit().segment_size(), 2);
  EXPECT_EQ(output.preedit().segment(0).value(), "今日は");
  EXPECT_EQ(output.preedit().segment(1).value(), "いい天気ですね");
  EXPECT_EQ(output.preedit().segment(1).annotation(),
            commands::Preedit::Segment::HIGHLIGHT);
}

TEST_F(EngineConverterTest, GetPreeditWithMultiSegmentCandidateKey) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  Segment* seg0 = segments.add_segment();
  seg0->set_key("わたし");
  converter::Candidate* cand0 = seg0->push_back_candidate();
  cand0->value = "私の名前は";
  cand0->key = "わたしのなまえは";
  cand0->converted_segment_count = 2;

  Segment* seg1 = segments.add_segment();
  seg1->set_key("のなまえは");
  converter::Candidate* cand1 = seg1->push_back_candidate();
  cand1->value = "の名前は";
  cand1->key = "のなまえは";

  Segment* seg2 = segments.add_segment();
  seg2->set_key("なかのです");
  converter::Candidate* cand2 = seg2->push_back_candidate();
  cand2->value = "中野です";
  cand2->key = "なかのです";
  cand2->converted_segment_count = 1;

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("わたしのなまえはなかのです");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  // Multi-segment candidate on segment 0 (span = 2) + single segment 2:
  std::string preedit;
  GetPreedit(converter, 0, 3, &preedit);
  EXPECT_EQ(preedit, "わたしのなまえはなかのです");

  // Partial ranges:
  preedit.clear();
  GetPreedit(converter, 0, 2, &preedit);
  EXPECT_EQ(preedit, "わたしのなまえは");

  preedit.clear();
  GetPreedit(converter, 2, 1, &preedit);
  EXPECT_EQ(preedit, "なかのです");
}

TEST_F(EngineConverterTest, GetPreedit_FallbackWhenCandidateKeyIsEmpty) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  Segment* seg0 = segments.add_segment();
  seg0->set_key("わたしは");
  converter::Candidate* cand0 = seg0->push_back_candidate();
  cand0->value = "私は";
  cand0->key = "";  // Empty candidate key with converted_segment_count = 2.
  cand0->converted_segment_count = 2;

  Segment* seg1 = segments.add_segment();
  seg1->set_key("なかのです");
  converter::Candidate* cand1 = seg1->push_back_candidate();
  cand1->value = "中野です";
  cand1->key = "なかのです";
  cand1->converted_segment_count = 1;

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("わたしはなかのです");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  // When cand0->key is empty on a 2-span candidate, it falls back to
  // segment(0).key() ("わたしは") and advances span (2), so only "わたしは"
  // is returned for range [0, 2).
  std::string preedit;
  GetPreedit(converter, 0, 2, &preedit);
  EXPECT_EQ(preedit, "わたしは");
}

TEST_F(EngineConverterTest, IsFullSentenceCandidateSelected) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  Segment* seg0 = segments.add_segment();
  seg0->set_key("わたしは");
  converter::Candidate* cand0 = seg0->push_back_candidate();
  cand0->value = "私は中野です";
  cand0->key = "わたしはなかのです";
  cand0->converted_segment_count = 3;

  converter::Candidate* cand1 = seg0->push_back_candidate();
  cand1->value = "私の名前は";
  cand1->key = "わたしのなまえは";
  cand1->converted_segment_count = 2;

  converter::Candidate* cand2 = seg0->push_back_candidate();
  cand2->value = "私は";
  cand2->key = "わたしは";
  cand2->converted_segment_count = 1;

  Segment* seg1 = segments.add_segment();
  seg1->set_key("なか");
  converter::Candidate* cand1_0 = seg1->push_back_candidate();
  cand1_0->value = "中";
  cand1_0->key = "なか";

  Segment* seg2 = segments.add_segment();
  seg2->set_key("のです");
  converter::Candidate* cand2_0 = seg2->push_back_candidate();
  cand2_0->value = "野です";
  cand2_0->key = "のです";

  composer_->InsertCharacterPreedit("わたしはなかのです");
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  // 1. Full-sentence candidate covering all 3 segments (cand0, count = 3 >= 3).
  EXPECT_TRUE(IsFullSentenceCandidateSelected(converter));

  // 2. Partial multi-segment candidate (cand1, count = 2 < 3): returns false.
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 1))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());
  EXPECT_FALSE(IsFullSentenceCandidateSelected(converter));

  // 3. Single-segment candidate (cand2, count = 1 < 3): returns false.
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 0, 2))
      .WillOnce(Return(true));
  converter.CandidateNext(*composer_, Context::default_instance());
  EXPECT_FALSE(IsFullSentenceCandidateSelected(converter));

  // 4. Focus right to segment 1. Now segment_index_ != 0, so returns false.
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 2))
      .WillOnce(Return(true));
  converter.SegmentFocusRight();
  EXPECT_EQ(GetSegmentIndex(converter), 1);
  EXPECT_FALSE(IsFullSentenceCandidateSelected(converter));
}

TEST_F(EngineConverterTest, CommitFirstSegmentFullSentenceCandidate) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  Segment* seg0 = segments.add_segment();
  seg0->set_key("きょうは");
  converter::Candidate* cand0 = seg0->push_back_candidate();
  cand0->value = "今日は良い天気ですね";
  cand0->key = "きょうはいいてんきですね";
  cand0->converted_segment_count = 2;

  Segment* seg1 = segments.add_segment();
  seg1->set_key("いいてんきですね");
  converter::Candidate* cand1 = seg1->push_back_candidate();
  cand1->value = "良い天気ですね";
  cand1->key = "いいてんきですね";

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("きょうはいいてんきですね");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  // When full-sentence candidate is selected at segment 0, CommitFirstSegment
  // should commit all segments at once via Commit().
  EXPECT_CALL(*mock_converter,
              CommitConversionSegments(_, ::testing::ElementsAre(0)))
      .WillOnce(Return(true));
  EXPECT_CALL(*mock_converter, FinishConversion(_, _));

  commands::Context context;
  size_t consumed_key_size = 12345;
  converter.CommitFirstSegment(*composer_, context, &consumed_key_size);
  EXPECT_FALSE(converter.IsActive());
  EXPECT_EQ(consumed_key_size, 0);
}

TEST_F(EngineConverterTest, CommitFirstSegmentSingleSegmentCandidate) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  Segment* seg0 = segments.add_segment();
  seg0->set_key("きょうは");
  converter::Candidate* cand0 = seg0->push_back_candidate();
  cand0->value = "今日は";
  cand0->key = "きょうは";
  cand0->converted_segment_count = 1;

  Segment* seg1 = segments.add_segment();
  seg1->set_key("いいてんきですね");
  converter::Candidate* cand1 = seg1->push_back_candidate();
  cand1->value = "良い天気ですね";
  cand1->key = "いいてんきですね";

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("きょうはいいてんきですね");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  // Single-segment candidate at segment 0 commits only the first segment.
  EXPECT_CALL(*mock_converter, CommitSegments(_, _)).WillOnce(Return(true));

  commands::Context context;
  size_t consumed_key_size = 0;
  converter.CommitFirstSegment(*composer_, context, &consumed_key_size);
  EXPECT_TRUE(converter.IsActive());
  EXPECT_EQ(consumed_key_size, Util::CharsLen("きょうは"));
}

TEST_F(EngineConverterTest, RejectedCommitKeepsBothChoicesAndReading) {
  using Commit = EngineConverterInterface::ConversionCommit;
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    config_->set_use_live_conversion(live);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    Segments segments;
    AddSegmentWithSingleCandidate(&segments, "こ", "子");
    auto* joined = segments.mutable_conversion_segment(0)->mutable_candidate(0);
    joined->key = joined->content_key = "この";
    joined->value = joined->content_value = "此の";
    joined->converted_segment_count = 2;
    AddSegmentWithSingleCandidate(&segments, "の", "の");
    AddSegmentWithSingleCandidate(&segments, "はし", "橋");
    auto* chopsticks = segments.mutable_conversion_segment(2)->add_candidate();
    chopsticks->key = chopsticks->content_key = "はし";
    chopsticks->value = chopsticks->content_value = "箸";
    AddSegmentWithSingleCandidate(&segments, "を", "を");
    composer_->Reset();
    composer_->InsertCharacterPreedit("このはしを");
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
    EXPECT_CALL(*mock_converter, CommitSegmentValue(_, 0, 0))
        .WillOnce(FixSegmentValue);
    converter.SegmentFocusRight();
    EXPECT_CALL(*mock_converter, FocusSegmentValue(_, 2, 1))
        .WillOnce(Return(true));
    ASSERT_TRUE(converter.CandidateMoveToId(1, *composer_));
    converter.SetCandidateListVisible(true);
    commands::Output before;
    converter.FillOutput(*composer_, &before);
    ASSERT_TRUE(before.has_candidate_window());

    EXPECT_CALL(*mock_converter, CommitSegments(_, ::testing::ElementsAre(0, 1)))
        .WillOnce(Return(false));
    EXPECT_CALL(*mock_converter,
                CommitConversionSegments(_, ::testing::ElementsAre(0, 1, 0)))
        .WillOnce(Return(false));
    EXPECT_CALL(*mock_converter, FinishConversion(_, _)).Times(0);
    size_t consumed = 99;
    EXPECT_EQ(converter.CommitHeadToFocusedSegments(
                  *composer_, Context::default_instance(), &consumed),
              Commit::kRejected);
    EXPECT_EQ(consumed, 0);
    EXPECT_EQ(converter.Commit(*composer_, Context::default_instance()),
              Commit::kRejected);
    EXPECT_EQ(GetSegmentIndex(converter), 2);
    EXPECT_EQ(GetSegmentSpan(converter, 0), 2);
    commands::Output after;
    converter.FillOutput(*composer_, &after);
    EXPECT_FALSE(after.has_result());
    EXPECT_EQ(after.preedit().SerializeAsString(),
              before.preedit().SerializeAsString());
    EXPECT_EQ(after.candidate_window().SerializeAsString(),
              before.candidate_window().SerializeAsString());
    EXPECT_EQ(composer_->GetQueryForConversion(), "このはしを");
  }
}

TEST_F(EngineConverterTest, CommitFirstSegmentPartialMultiSegmentCandidate) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  Segment* seg0 = segments.add_segment();
  seg0->set_key("ここでは");
  converter::Candidate* cand0 = seg0->push_back_candidate();
  cand0->value = "ここで履物を";
  cand0->key = "ここではきものを";
  cand0->converted_segment_count = 2;

  Segment* seg1 = segments.add_segment();
  seg1->set_key("きものを");
  converter::Candidate* cand1 = seg1->push_back_candidate();
  cand1->value = "着物を";
  cand1->key = "きものを";

  Segment* seg2 = segments.add_segment();
  seg2->set_key("ぬぐ");
  converter::Candidate* cand2 = seg2->push_back_candidate();
  cand2->value = "脱ぐ";
  cand2->key = "ぬぐ";

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("ここではきものをぬぐ");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));

  EXPECT_CALL(*mock_converter, CommitSegments(_, ::testing::ElementsAre(0)))
      .WillOnce([](Segments* segs, absl::Span<const int> ids) {
        segs->mutable_conversion_segment(0)->set_segment_type(
            Segment::SUBMITTED);
        segs->erase_segments(segs->history_segments_size(), 1);
        return true;
      });

  commands::Context context;
  size_t consumed_key_size = 0;
  converter.CommitFirstSegment(*composer_, context, &consumed_key_size);
  EXPECT_TRUE(converter.IsActive());
  EXPECT_EQ(consumed_key_size, Util::CharsLen("ここではきものを"));

  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_EQ(output.result().value(), "ここで履物を");
  EXPECT_EQ(output.result().key(), "ここではきものを");
}

TEST_F(EngineConverterTest, CommitHeadToFocusedSegmentsMultiSegmentCandidate) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  Segments segments;
  Segment* seg0 = segments.add_segment();
  seg0->set_key("ここでは");
  converter::Candidate* cand0 = seg0->push_back_candidate();
  cand0->value = "ここでは";
  cand0->key = "ここでは";
  converter::Candidate* cand0_multi = seg0->push_back_candidate();
  cand0_multi->value = "ここで履物を";
  cand0_multi->key = "ここではきものを";
  cand0_multi->converted_segment_count = 2;

  Segment* seg1 = segments.add_segment();
  seg1->set_key("きものを");
  converter::Candidate* cand1 = seg1->push_back_candidate();
  cand1->value = "着物を";
  cand1->key = "きものを";

  Segment* seg2 = segments.add_segment();
  seg2->set_key("ぬぐ");
  converter::Candidate* cand2 = seg2->push_back_candidate();
  cand2->value = "脱ぐ";
  cand2->key = "ぬぐ";

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  composer_->InsertCharacterPreedit("ここではきものをぬぐ");
  EXPECT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.CandidateMoveToId(1, *composer_));

  EXPECT_CALL(*mock_converter, CommitSegments(_, ::testing::ElementsAre(1)))
      .WillOnce([](Segments* segs, absl::Span<const int> ids) {
        segs->mutable_conversion_segment(0)->set_segment_type(
            Segment::SUBMITTED);
        segs->erase_segments(segs->history_segments_size(), 1);
        return true;
      });

  commands::Context context;
  size_t consumed_key_size = 0;
  converter.CommitHeadToFocusedSegments(*composer_, context,
                                        &consumed_key_size);
  EXPECT_TRUE(converter.IsActive());
  EXPECT_EQ(consumed_key_size, Util::CharsLen("ここではきものを"));

  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_EQ(output.result().value(), "ここで履物を");
  EXPECT_EQ(output.result().key(), "ここではきものを");
}

TEST_F(EngineConverterTest, ConvertWithContext) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  commands::Context context;
  context.set_preceding_text("left_context");
  context.set_following_text("right_context");

  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce([&](const ConversionRequest& req, Segments* segments) {
        EXPECT_EQ(req.context().preceding_text(), "left_context");
        EXPECT_EQ(req.context().following_text(), "right_context");
        SetAiueo(segments);
        return true;
      });

  composer_->InsertCharacterPreedit(kChars_Aiueo);
  EXPECT_TRUE(converter.Convert(*composer_, context));
}

TEST_F(EngineConverterTest, PredictUsesReadingWithoutEditingTheDisplay) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  for (char c : std::string("taberu")) {
    composer_->InsertCharacter(std::string(1, c));
  }
  struct Case {
    transliteration::TransliterationType mode;
    absl::string_view displayed;
    absl::string_view key;
    uint32_t display_cursor;
    size_t query_cursor;
  };
  constexpr Case cases[] = {
      {transliteration::FULL_KATAKANA, "タベル", "たべる", 1, 1},
      {transliteration::HALF_KATAKANA, "ﾀﾍﾞﾙ", "たべる", 3, 2},
      {transliteration::HALF_KATAKANA, "ﾀﾍﾞﾙ", "たべる", 4, 3},
      {transliteration::HALF_ASCII, "taberu", "taberu", 1, 1},
  };
  for (const Case& c : cases) {
    SCOPED_TRACE(c.displayed);
    SCOPED_TRACE(c.display_cursor);
    composer_->SetOutputMode(c.mode);
    composer_->MoveCursorTo(c.display_cursor);
    ASSERT_EQ(composer_->GetStringForPreedit(), c.displayed);
    EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(_, _, _))
        .WillOnce([&](const ConversionRequest& request, const Segment&,
                      Segments*) {
          EXPECT_EQ(request.key(), c.key);
          EXPECT_EQ(request.composer().GetQueryForPrediction(), c.key);
          EXPECT_EQ(request.composer().GetCursor(), c.query_cursor);
          EXPECT_EQ(request.composer().GetInputMode(), composer_->GetInputMode());
          return false;
        });
    EXPECT_FALSE(converter.Predict(*composer_, Context::default_instance()));
    EXPECT_EQ(composer_->GetStringForPreedit(), c.displayed);
    EXPECT_EQ(composer_->GetCursor(), c.display_cursor);
  }
}

TEST_F(EngineConverterTest, PredictWithContext) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);

  commands::Context context;
  context.set_preceding_text("left_context");
  context.set_following_text("right_context");

  EXPECT_CALL(*mock_converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillOnce([&](const ConversionRequest& req,
                    const Segment& previous_suggestions, Segments* segments) {
        EXPECT_EQ(req.context().preceding_text(), "left_context");
        EXPECT_EQ(req.context().following_text(), "right_context");
        SetAiueo(segments);
        return true;
      });

  composer_->InsertCharacterPreedit(kChars_Aiueo);
  EXPECT_TRUE(converter.Predict(*composer_, context));
}

TEST_F(EngineConverterTest, ConvertForCheckChangesNothing) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterPreedit(kChars_Aiueo);

  // The segments the user committed before stay in the check's conversion.
  Segments history;
  Segment* committed = history.add_segment();
  committed->set_key("きょう");
  committed->set_segment_type(Segment::HISTORY);
  converter::Candidate* candidate = committed->add_candidate();
  candidate->key = candidate->content_key = "きょう";
  candidate->value = candidate->content_value = "今日";
  SetSegments(history, &converter);

  Segments result;
  SetAiueo(&result);
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce([&result](const ConversionRequest& request,
                          Segments* segments) {
        EXPECT_TRUE(request.options().without_side_effects);
        EXPECT_EQ(segments->history_segments_size(), 1);
        *segments = result;
        return true;
      });
  const std::optional<ConversionForCheck> value = converter.ConvertForCheck(
      *composer_, Context::default_instance(),
      converter.conversion_preferences(), nullptr, nullptr);
  ASSERT_TRUE(value.has_value());
  EXPECT_EQ(value->value, "あいうえお");
  EXPECT_TRUE(value->user_ranges.empty());

  // The converter's own state did not move.
  EXPECT_FALSE(converter.IsActive());
  const Segments& kept = GetSegments(converter);
  EXPECT_EQ(kept.segments_size(), 1);
  EXPECT_EQ(kept.segment(0).key(), "きょう");
}

TEST_F(EngineConverterTest, ImmediateLiveRanksOnlyUnprotectedCurrentWords) {
  config_->set_use_live_conversion(true);
  config_->set_use_zenz_live_correction(true);
  composer_->InsertCharacterPreedit("きのうをついか");
  Segments source;
  Segment* head = source.add_segment();
  head->set_key("きのうを");
  for (const char* word : {"昨日", "機能"}) {
    auto* row = head->add_candidate();
    row->key = "きのうを";
    row->value = std::string(word) + "を";
    row->content_key = "きのう";
    row->content_value = word;
  }
  head->mutable_candidate(0)->attributes |=
      converter::Attribute::BEST_CANDIDATE;
  Segment* tail = source.add_segment();
  tail->set_key("ついか");
  auto* added = tail->add_candidate();
  added->key = added->content_key = "ついか";
  added->value = added->content_value = "追加";
  Context context;
  const auto check = [&](bool immediate, const char* expected) {
    auto mock = std::make_shared<MockConverter>();
    EngineConverter engine(mock, request_, config_);
    auto preferences = engine.conversion_preferences();
    preferences.rank_immediate_live = immediate;
    EXPECT_CALL(*mock, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(source), Return(true)));
    ASSERT_TRUE(engine.Convert(*composer_, context, preferences));
    const auto& result = GetSegments(engine).conversion_segment(0);
    EXPECT_EQ(result.candidate(0).value, expected);
    EXPECT_EQ(result.candidate(0).attributes & converter::Attribute::RERANKED,
              0);
    ASSERT_EQ(result.candidates_size(), head->candidates_size());
    EXPECT_NE(
        result.candidate(0).attributes & converter::Attribute::BEST_CANDIDATE,
        0);
    EXPECT_EQ(
        result.candidate(1).attributes & converter::Attribute::BEST_CANDIDATE,
        0);
    EXPECT_EQ((result.candidate(0).attributes &
               converter::Attribute::CONTEXT_SENSITIVE) != 0,
              result.candidate(0).value == "機能を");
  };
  check(false, "昨日を");
  context.set_is_private_input(true);
  check(true, "昨日を");
  context.set_is_private_input(false);
  context.set_input_field_type(Context::PASSWORD);
  check(true, "昨日を");
  context.set_input_field_type(Context::NORMAL);
  config_->set_incognito_mode(true);
  check(true, "昨日を");
  config_->set_incognito_mode(false);
  config_->set_presentation_mode(true);
  check(true, "昨日を");
  config_->set_presentation_mode(false);
  check(true, "機能を");
  *head->add_candidate() = head->candidate(1);
  check(true, "昨日を");
  head->erase_candidate(2);
  head->mutable_candidate(0)->segment_history_match = true;
  check(true, "昨日を");
  head->mutable_candidate(0)->segment_history_match = false;
  head->mutable_candidate(1)->segment_history_match = true;
  check(true, "昨日を");
  head->mutable_candidate(1)->segment_history_match = false;
  head->mutable_candidate(1)->attributes |=
      converter::Attribute::USER_DICTIONARY;
  check(true, "昨日を");
  head->mutable_candidate(1)->attributes &=
      ~converter::Attribute::USER_DICTIONARY;
  composer_->Reset();
  composer_->InsertCharacterPreedit("きのうをついかりょうきん");
  tail->set_key("ついかりょうきん");
  added->key = added->content_key = "ついかりょうきん";
  added->value = added->content_value = "追加料金";
  check(true, "昨日を");
  composer_->Reset();
  composer_->InsertCharacterPreedit("きのうからついか");
  head->set_key("きのうから");
  for (auto* row : head->candidates()) {
    row->key = "きのうから";
    row->value = row->content_value + "から";
  }
  tail->set_key("ついか");
  added->key = added->content_key = "ついか";
  added->value = added->content_value = "追加";
  check(true, "昨日から");
}

TEST_F(EngineConverterTest, ImmediateLiveRequiresWholeLeftWordAndVerbStem) {
  config_->set_use_live_conversion(true);
  config_->set_use_zenz_live_correction(true);
  enum class Guard {
    kNone,
    kLeft,
    kVerb,
    kRight,
    kDuplicate,
    kProtectedDuplicate,
    kLiteral,
    kSplit,
    kManualLeft,
    kManualRight,
    kMultiple
  };
  const auto check = [&](const char* left, const char* reading,
                         const char* verb, const char* expected,
                         const char* suffix = "", Guard guard = Guard::kNone) {
    composer_->Reset();
    const std::string pair = std::string(reading) + verb;
    composer_->InsertCharacterPreedit(
        (guard == Guard::kMultiple ? pair + pair : pair) + suffix);
    if (guard == Guard::kLiteral) composer_->ClosePendingInput();
    SCOPED_TRACE(suffix);
    SCOPED_TRACE(composer_->GetPendingRomanInputLength());
    Segments source;
    auto* noun = source.add_segment();
    noun->set_key(reading);
    auto* first = noun->add_candidate();
    first->key = first->content_key = reading;
    first->value = first->content_value = left;
    auto* part = source.add_segment();
    part->set_key(verb);
    for (const char* word : {"売って", "打って"}) {
      auto* row = part->add_candidate();
      row->key = row->content_key = verb;
      row->value = row->content_value = word;
    }
    if (guard == Guard::kDuplicate || guard == Guard::kProtectedDuplicate) {
      auto* duplicate = part->add_candidate();
      *duplicate = part->candidate(1);
      if (guard == Guard::kProtectedDuplicate)
        duplicate->attributes |= converter::Attribute::USER_DICTIONARY;
    }
    part->mutable_candidate(0)->segment_history_match = guard == Guard::kVerb;
    first->segment_history_match = guard == Guard::kLeft;
    if (guard == Guard::kManualLeft)
      first->attributes |= converter::Attribute::RERANKED;
    if (guard == Guard::kMultiple) {
      *source.add_segment() = *noun;
      *source.add_segment() = *part;
    }
    if (guard == Guard::kSplit) {
      ASSERT_EQ(composer_->GetPendingRomanInputLength(), 1);
      const auto add = [&](const char* key, const char* value) {
        auto* part = source.add_segment();
        part->set_key(key);
        auto* row = part->add_candidate();
        row->key = row->content_key = key;
        row->value = row->content_value = value;
      };
      add("きに", "気に");
      add("なった", "なった");
      const char* pending = absl::string_view(suffix).ends_with("n") ? "ん" : "k";
      add(pending, pending);
    } else if (*suffix) {
      auto* tail = source.add_segment();
      tail->set_key(suffix);
      auto* row = tail->add_candidate();
      row->key = row->content_key = suffix;
      row->value = row->content_value = suffix;
      row->segment_history_match = guard == Guard::kRight;
      if (guard == Guard::kManualRight)
        row->attributes |= converter::Attribute::RERANKED;
    }
    auto mock = std::make_shared<MockConverter>();
    EngineConverter engine(mock, request_, config_);
    auto preferences = engine.conversion_preferences();
    preferences.rank_immediate_live = true;
    EXPECT_CALL(*mock, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(source), Return(true)));
    ASSERT_TRUE(engine.Convert(*composer_, Context(), preferences));
    const auto& result = GetSegments(engine).conversion_segment(1);
    if (guard == Guard::kMultiple) {
      EXPECT_EQ(GetSegments(engine).conversion_segment(3).candidate(0).value,
                expected);
    }
    ASSERT_EQ(result.candidates_size(),
              guard == Guard::kDuplicate || guard == Guard::kProtectedDuplicate
                  ? 3 : 2);
    EXPECT_EQ(result.candidate(0).value, expected);
    EXPECT_EQ(result.candidate(0).attributes & converter::Attribute::RERANKED,
              0);
    if (result.candidate(0).value == "打って") {
      EXPECT_NE(result.candidate(0).attributes &
                    converter::Attribute::CONTEXT_SENSITIVE,
                0);
      EXPECT_NE(
          result.candidate(0).attributes & converter::Attribute::BEST_CANDIDATE,
          0);
    }
  };
  check("キーを", "きーを", "うって", "打って");
  check("キーを", "きーを", "うって", "打って", "", Guard::kDuplicate);
  check("キーを", "きーを", "うって", "売って", "", Guard::kProtectedDuplicate);
  check("キーを", "きーを", "うって", "打って", "にゅう");
  check("キーを", "きーを", "うって", "売って", "にゅう", Guard::kRight);
  check("キーを", "きーを", "うって", "売って", "にゅうきん");
  check("キーを", "きーを", "うって", "売って", "にゅうりょくし");
  check("チャットを", "ちゃっとを", "うって", "売って", "きん");
  check("チャットを", "ちゃっとを", "うって", "打って", "きになったn",
        Guard::kSplit);
  check("チャットを", "ちゃっとを", "うって", "打って", "きになったk",
        Guard::kSplit);
  check("チャットを", "ちゃっとを", "うって", "売って", "k", Guard::kLiteral);
  check("クッキーを", "くっきーを", "うって", "売って");
  check("キーを", "きーを", "うっちゃって", "売って");
  check("チャットを", "ちゃっとを", "うって", "打って", "。");
  check("チャットを", "ちゃっとを", "うって", "打って", "、");
  for (const auto guard :
       {Guard::kLeft, Guard::kVerb, Guard::kRight, Guard::kManualLeft,
        Guard::kManualRight, Guard::kMultiple}) {
    check("チャットを", "ちゃっとを", "うって", "売って", "。", guard);
  }
  config_->set_incognito_mode(true);
  check("チャットを", "ちゃっとを", "うって", "売って", "。");
  config_->set_incognito_mode(false);
  check("クッキーを", "くっきーを", "うって", "売って", "。");
  check("キーを", "きーを", "うって", "売って", "、");
  check("キーを", "きーを", "うって", "売って", "りえきをえた");
  check("チャットを", "ちゃっとを", "うって", "売って", "いるおみせ");
}

TEST_F(EngineConverterTest, HomophonesKeepEligibleSpellingsAndRespectHistory) {
  config_->set_use_zenz_live_correction(true);
  config_->set_use_rinna_reranking(true);
  auto mock = std::make_shared<MockConverter>();
  EngineConverter engine(mock, request_, config_);
  composer_->InsertCharacterPreedit("こうしょう");
  Context context;
  context.set_preceding_text("価格の");
  Segments source;
  auto* part = source.add_segment();
  part->set_key("こうしょう");
  for (const char* value :
       {"交渉", "工廠", "工廠", "こうしょう", "考証", "高尚", "口承", "公称",
        "公称", "鉱床", "校章", "校正", "交渉中", "高翔", "工商", "工匠"}) {
    auto* row = part->add_candidate();
    row->key = row->content_key = "こうしょう";
    row->value = row->content_value = value;
  }
  part->mutable_candidate(1)->attributes |=
      converter::Attribute::USER_DICTIONARY;
  part->mutable_candidate(4)->proper_noun_spans.push_back(
      {0, 0, "こうしょう", "考証", {"こうしょう"}});
  part->mutable_candidate(5)->corrected_reading = "べつ";
  part->mutable_candidate(6)->content_key = "こう";
  const auto collect = [&] {
    EXPECT_CALL(*mock, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(source), Return(true)));
    return engine.ConvertForCheck(
        *composer_, context, engine.conversion_preferences(), nullptr, nullptr);
  };
  auto initial = collect();
  ASSERT_TRUE(initial);
  EXPECT_THAT(initial->homophones,
              ::testing::ElementsAre("交渉", "公称", "鉱床", "校章", "校正",
                                     "交渉中", "高翔", "工商"));
  part->mutable_candidate(15)->segment_history_match = true;
  auto learned = collect();
  ASSERT_TRUE(learned);
  EXPECT_TRUE(learned->homophones.empty());
  part->mutable_candidate(15)->segment_history_match = false;
  auto* meta = part->add_meta_candidate();
  meta->key = meta->content_key = "こうしょう";
  meta->value = meta->content_value = "コウショウ";
  meta->segment_history_match = true;
  auto learned_meta = collect();
  ASSERT_TRUE(learned_meta);
  EXPECT_FALSE(learned_meta->plain_homophone);
  EXPECT_TRUE(learned_meta->homophones.empty());
  meta->segment_history_match = false;
  auto unlearned = collect();
  ASSERT_TRUE(unlearned);
  EXPECT_EQ(unlearned->homophones, initial->homophones);
  context.set_is_private_input(true);
  auto hidden = collect();
  ASSERT_TRUE(hidden);
  EXPECT_TRUE(hidden->homophones.empty());
}

TEST_F(EngineConverterTest, HomophonesUseRecentKanjiOnlyInTheFinalSlot) {
  config_->set_use_zenz_live_correction(true);
  config_->set_use_rinna_reranking(true);
  auto mock = std::make_shared<MockConverter>();
  EngineConverter engine(mock, request_, config_);
  composer_->InsertCharacterPreedit("こうしょう");
  Context context;
  Segments source;
  auto* part = source.add_segment();
  part->set_key("こうしょう");
  const auto add = [&](const char* value) {
    auto* row = part->add_candidate();
    row->key = row->content_key = "こうしょう";
    row->value = row->content_value = value;
  };
  for (const char* word :
       {"交渉", "公証", "公称", "考証", "鉱床", "高尚", "工廠", "口承", "交渉",
        "校章", "校章", "校章入り", "校正", "工商", "工匠"})
    add(word);
  part->mutable_candidate(9)->attributes |=
      converter::Attribute::USER_DICTIONARY;
  part->mutable_candidate(12)->corrected_reading = "こうせい";
  const auto expect = [&](const char* left, const char* last) {
    SCOPED_TRACE(left);
    context.set_preceding_text(left);
    EXPECT_CALL(*mock, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(source), Return(true)));
    auto result = engine.ConvertForCheck(
        *composer_, context, engine.conversion_preferences(), nullptr, nullptr);
    ASSERT_TRUE(result);
    EXPECT_THAT(result->homophones,
                ::testing::ElementsAre("交渉", "公証", "公称", "考証", "鉱床",
                                       "高尚", "工廠", last));
  };
  expect("職人の匠の", "口承");
  expect("工業の", "工商");
  expect("口の工事", "口承");
  expect("工事の承諾を", "口承");
  // A repeated head, a rejected spelling and its duplicate, another form,
  // and a reading correction cannot supply the final slot.
  expect("学校での交流", "口承");
  expect("工あいうえおかき", "工商");
  expect("工あいうえおかきく", "口承");
  while (part->candidates_size() < 31) add("交渉");
  add("高翔");
  add("公傷");
  expect("高く", "高翔");
  expect("公務での", "口承");
  context.set_zenz_preceding_text("別の前文");
  context.set_preceding_text("工業の");
  EXPECT_CALL(*mock, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(source), Return(true)));
  auto hidden = engine.ConvertForCheck(
      *composer_, context, engine.conversion_preferences(), nullptr, nullptr);
  ASSERT_TRUE(hidden);
  EXPECT_TRUE(hidden->homophones.empty());
}

TEST_F(EngineConverterTest, HomophonesKeepKanjiCountAndExactKanaEnding) {
  config_->set_use_zenz_live_correction(true);
  config_->set_use_rinna_reranking(true);
  auto mock = std::make_shared<MockConverter>();
  EngineConverter engine(mock, request_, config_);
  Context context;
  context.set_preceding_text("税を");
  const auto collect = [&](const std::string& key,
                           const std::vector<std::string>& words) {
    composer_->Reset();
    composer_->InsertCharacterPreedit(key);
    Segments source;
    auto* part = source.add_segment();
    part->set_key(key);
    for (const auto& value : words) {
      auto* row = part->add_candidate();
      row->key = row->content_key = key;
      row->value = row->content_value = value;
    }
    if (key == "おさめる") {
      part->mutable_candidate(1)->content_key = "おさ";
      part->mutable_candidate(3)->corrected_reading = "べつ";
    }
    EXPECT_CALL(*mock, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(source), Return(true)));
    auto result = engine.ConvertForCheck(
        *composer_, context, engine.conversion_preferences(), nullptr, nullptr);
    EXPECT_TRUE(result);
    return result ? result->homophones : std::vector<std::string>{};
  };
  EXPECT_THAT(collect("おさめる", {"収める", "治める", "治める", "修める",
                                   "収まる", "納める", "納メル", "収納める"}),
              ::testing::ElementsAre("収める", "納める"));
  EXPECT_THAT(
      collect("こうしょうにん", {"公証人", "交渉", "交渉にん", "交渉人"}),
      ::testing::ElementsAre("公証人", "交渉人"));
  EXPECT_TRUE(collect("おさまる", {"収める", "納める"}).empty());
  EXPECT_TRUE(collect("にせんえんさつ", {"二千円札", "弐千円札"}).empty());
  EXPECT_TRUE(collect("かきだす", {"書き出す", "描き出す"}).empty());
  EXPECT_TRUE(collect("こうしょうにん", {"公証人候補", "交渉人候補"}).empty());
  EXPECT_THAT(collect("かいてください", {"書いてください", "描いてください"}),
              ::testing::IsEmpty());
  EXPECT_THAT(collect("かいてほしい", {"書いてほしい", "描いてほしい"}),
              ::testing::ElementsAre("書いてほしい", "描いてほしい"));
}

TEST_F(EngineConverterTest, DoNotReplayProtectedSentences) {
  auto mock = std::make_shared<MockConverter>();
  EngineConverter engine(mock, request_, config_);
  composer_->InsertCharacterPreedit("そのはしです");
  for (uint32_t attribute :
       {converter::Attribute::USER_DICTIONARY,
        converter::Attribute::USER_SEGMENT_HISTORY_REWRITER,
        converter::Attribute::USER_HISTORY_PREDICTION}) {
    Segments source;
    AddSegmentWithSingleCandidate(&source, "その", "その");
    AddSegmentWithSingleCandidate(&source, "はし", "橋");
    AddSegmentWithSingleCandidate(&source, "です", "です");
    source.mutable_conversion_segment(1)->mutable_candidate(0)->attributes |=
        attribute;
    EXPECT_CALL(*mock, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(source), Return(true)));
    const auto checked = engine.ConvertForCheck(*composer_, Context(),
                                                engine.conversion_preferences(),
                                                nullptr, nullptr);
    ASSERT_TRUE(checked);
    ASSERT_EQ(checked->focus_groups.size(), 3);
    EXPECT_FALSE(checked->user_ranges.empty());
    EXPECT_TRUE(checked->checked_heads.empty());
  }
}

TEST_F(EngineConverterTest, RerankRetainsShortPathWithoutReadingCorrections) {
  config_->set_use_rinna_reranking(true);
  config_->set_use_live_conversion(false);
  config_->set_use_zenz_live_correction(true);
  auto mock = std::make_shared<MockConverter>();
  EngineConverter engine(mock, request_, config_);
  composer_->InsertCharacterPreedit("あめです");
  Segments source;
  AddSegmentWithSingleCandidate(&source, "あめ", "雨");
  AddSegmentWithSingleCandidate(&source, "です", "です");
  auto* segment = source.mutable_conversion_segment(0);
  for (const char* value : {"豆", "飴"}) {
    auto* c = segment->add_candidate();
    c->key = c->content_key = "あめ";
    c->value = c->content_value = value;
  }
  auto* retry = segment->mutable_candidate(1);
  retry->reading_correction = converter::Candidate::ReadingCorrection::kRetried;
  retry->corrected_reading = "まめ";
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    config_->set_use_live_conversion(live);
    for (bool enabled : {false, true}) {
      SCOPED_TRACE(enabled);
      config_->set_use_rinna_reranking(enabled);
      EXPECT_CALL(*mock, StartConversion(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(source), Return(true)));
      const auto checked = engine.ConvertForCheck(
          *composer_, Context(), engine.conversion_preferences(), nullptr,
          nullptr);
      ASSERT_TRUE(checked);
      EXPECT_TRUE(checked->focus_groups.empty());
      ASSERT_EQ(checked->checked_heads.size(), enabled ? 2 : 0);
      ASSERT_EQ(checked->review_groups.size(), enabled ? 2 : 0);
      if (enabled) {
        EXPECT_THAT(checked->review_groups[0],
                    ::testing::ElementsAre("雨", "", "飴"));
      }
    }
  }
}

TEST_F(EngineConverterTest,
       LongReviewCountsDifferentSpellingsAndKeepsExclusions) {
  auto mock = std::make_shared<MockConverter>();
  EngineConverter engine(mock, request_, config_);
  const std::string first = "まいにちしりょうをかくにんしていますが、";
  for (bool long_reading : {false, true}) {
    SCOPED_TRACE(long_reading);
    // The reading, not the shorter displayed text, crosses 40 characters.
    const std::string last = long_reading
                                 ? "がみじかいためもっとじかんがほしい。"
                                 : "がみじかいためもっとじかんがほしい";
    composer_->Reset();
    composer_->InsertCharacterPreedit(first + "きかん" + last);
    Segments source;
    AddSegmentWithSingleCandidate(&source, first,
                                  "毎日資料を確認していますが、");
    AddSegmentWithSingleCandidate(&source, "きかん", "機関");
    AddSegmentWithSingleCandidate(&source, last, last);
    auto* middle = source.mutable_conversion_segment(1);
    // The same spelling can occur on multiple dictionary paths. The
    // ordinary pass continues to use the first eight raw positions.
    for (const char* value :
         {"機関", "帰還", "帰還", "基幹", "器官", "季刊", "気管", "旗艦",
          "気候", "貴館", "貴館", "帰還", "期間", "奇観"}) {
      auto* c = middle->add_candidate();
      c->key = c->content_key = "きかん";
      c->value = c->content_value = value;
    }
    auto* other = middle->mutable_candidate(9);
    other->key = other->content_key = "きこう";
    middle->mutable_candidate(10)->attributes |=
        converter::Attribute::USER_DICTIONARY;
    EXPECT_CALL(*mock, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(source), Return(true)));
    const auto checked = engine.ConvertForCheck(*composer_, Context(),
                                                engine.conversion_preferences(),
                                                nullptr, nullptr);
    ASSERT_TRUE(checked);
    ASSERT_EQ(checked->focus_groups.size(), 3);
    EXPECT_THAT(checked->focus_groups[1],
                ::testing::ElementsAre("機関", "機関", "帰還", "帰還", "基幹",
                                       "器官", "季刊", "気管"));
    if (long_reading) {
      // The second 貴館 has no attribute. It must not resurrect the
      // dictionary spelling or take a second slot. 期間 is raw rank 14
      // but distinct rank 10. 奇観 is the first outside the limit.
      ASSERT_EQ(checked->review_groups.size(), 3);
      EXPECT_THAT(checked->review_groups[1],
                  ::testing::ElementsAre("機関", "帰還", "基幹", "器官", "季刊",
                                         "気管", "旗艦", "", "", "期間"));
    } else {
      EXPECT_TRUE(checked->review_groups.empty());
    }
  }
}

TEST_F(EngineConverterTest, LongReviewKeepsNamesAndRejectsUserChoices) {
  auto mock = std::make_shared<MockConverter>();
  EngineConverter engine(mock, request_, config_);
  engine.SetConfig(config_, /*live_conversion=*/true);
  const std::string first = "やまだたろうは";
  const std::string second = "まいにちしりょうをかくにんしていますが、";
  const std::string last = "がみじかいためもっとじかんがほしい。";
  composer_->InsertCharacterPreedit(first + second + "きかん" + last);
  Segments source;
  AddSegmentWithSingleCandidate(&source, first, "山田太郎は");
  AddSegmentWithSingleCandidate(&source, second,
                                "毎日資料を確認していますが、");
  AddSegmentWithSingleCandidate(&source, "きかん", "機関");
  AddSegmentWithSingleCandidate(&source, last,
                                "が短いためもっと時間が欲しい。");
  auto* name = source.mutable_conversion_segment(0)->mutable_candidate(0);
  name->proper_noun_spans.push_back(
      {0, 0, "やまだたろう", "山田太郎", {"やまだ", "たろう"}, true});
  auto* period = source.mutable_conversion_segment(2)->add_candidate();
  period->key = period->content_key = "きかん";
  period->value = period->content_value = "期間";
  EXPECT_CALL(*mock, StartConversion(_, _))
      .WillRepeatedly([&](const ConversionRequest&, Segments* out) {
        *out = source;
        return true;
      });
  auto prefs = engine.conversion_preferences();
  const auto check = [&] {
    return engine.ConvertForCheck(*composer_, Context(), prefs, nullptr,
                                  nullptr);
  };
  const auto baseline = check();
  ASSERT_TRUE(baseline);
  ASSERT_EQ(baseline->checked_heads.size(), 4);
  EXPECT_EQ(baseline->focus_groups.size(), 4);
  ASSERT_EQ(baseline->checked_heads[0].proper_noun_spans.size(), 1);
  auto plan = std::make_shared<CheckedSegmentPlan>();
  plan->original = baseline->checked_heads;
  plan->changed = {{2, "期間"}};
  plan->require_exact_replay = true;
  prefs.checked_plan = plan;
  SurfacePrefixConstraint constraint;
  constraint.prefix =
      "山田太郎は毎日資料を確認していますが、期間が短いため"
      "もっと時間が欲しい。";
  Segments replay = source;
  replay.mutable_conversion_segment(2)->move_candidate(1, 0);
  EXPECT_CALL(*mock, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([&](const ConversionRequest&,
                          const SurfacePrefixConstraint&, Segments* out,
                          SurfacePrefixOutcome* status) {
        *out = replay;
        *status = SurfacePrefixOutcome::kApplied;
        return true;
      });
  const auto validate = [&] {
    SurfacePrefixOutcome outcome;
    return engine.ConvertForCheck(*composer_, Context(), prefs, &constraint,
                                  &outcome);
  };
  const auto fixed = validate();
  ASSERT_TRUE(fixed);
  EXPECT_EQ(fixed->value, constraint.prefix);
  EXPECT_TRUE(fixed->focus_groups.empty());
  EXPECT_TRUE(fixed->review_groups.empty());
  EXPECT_TRUE(fixed->checked_heads.empty());
  ASSERT_EQ(fixed->proper_nouns.size(), 1);
  EXPECT_EQ(fixed->proper_nouns.front().value, "山田太郎");
  // The same key and spelling may now represent a corrected reading.
  config_->set_use_rinna_reranking(true);
  config_->set_use_live_conversion(false);
  config_->set_use_zenz_live_correction(true);
  auto* edited = replay.mutable_conversion_segment(2)->mutable_candidate(0);
  edited->reading_correction = converter::Candidate::ReadingCorrection::kTyping;
  edited->corrected_reading = "きがん";
  EXPECT_FALSE(validate());
  edited->reading_correction = converter::Candidate::ReadingCorrection::kNone;
  edited->corrected_reading.clear();
  EXPECT_TRUE(validate());
  config_->set_use_rinna_reranking(false);
  // Same visible spelling without proof of the same name is insufficient.
  auto* top = replay.mutable_conversion_segment(0)->mutable_candidate(0);
  top->proper_noun_spans.clear();
  EXPECT_FALSE(validate());
  *top = *name;
  top->proper_noun_spans.front().verified_personal_full_name = false;
  EXPECT_FALSE(validate());
  // A plan cannot itself designate the name as an edit, even if the
  // converter would supply the exact replacement.
  top->proper_noun_spans.clear();
  top->value = top->content_value = "山田太朗は";
  plan->changed.emplace_back(0, top->value);
  constraint.prefix.replace(0, name->value.size(), top->value);
  EXPECT_FALSE(validate());

  prefs.checked_plan.reset();
  auto* other = source.mutable_conversion_segment(1)->mutable_candidate(0);
  other->attributes |= converter::Attribute::USER_DICTIONARY;
  const auto dictionary = check();
  ASSERT_TRUE(dictionary);
  EXPECT_TRUE(dictionary->checked_heads.empty());
  other->attributes &= ~converter::Attribute::USER_DICTIONARY;
  ASSERT_TRUE(engine.Convert(*composer_, Context()));
  EXPECT_CALL(*mock, CommitSegmentValue(_, _, _))
      .WillRepeatedly(FixSegmentValue);
  EXPECT_CALL(*mock, FocusSegmentValue(_, 0, 0)).WillOnce(Return(true));
  ASSERT_TRUE(engine.CandidateMoveToId(0, *composer_));
  const auto manual = check();
  ASSERT_TRUE(manual);
  EXPECT_FALSE(manual->user_ranges.empty());
  EXPECT_TRUE(manual->checked_heads.empty());
}

TEST_F(EngineConverterTest, TwoWordReplayRequiresBothExactUnprotectedEdits) {
  config_->set_use_rinna_reranking(true);
  config_->set_use_live_conversion(false);
  config_->set_use_zenz_live_correction(true);
  auto mock = std::make_shared<MockConverter>();
  EngineConverter engine(mock, request_, config_);
  composer_->InsertCharacterPreedit("こうえんをきく");
  Segments initial;
  AddSegmentWithSingleCandidate(&initial, "こうえんを", "公園を");
  AddSegmentWithSingleCandidate(&initial, "きく", "聞く");
  auto plan = std::make_shared<CheckedSegmentPlan>();
  for (const auto& part : initial.conversion_segments())
    plan->original.push_back(part.candidate(0));
  plan->changed = {{0, "講演を"}, {1, "聴く"}};
  plan->require_exact_replay = true;
  plan->replay = SegmentReplay::kReplaceBoth;
  Segments replay;
  AddSegmentWithSingleCandidate(&replay, "こうえんを", "講演を");
  AddSegmentWithSingleCandidate(&replay, "きく", "聴く");
  EXPECT_CALL(*mock, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([&](const ConversionRequest&,
                          const SurfacePrefixConstraint&, Segments* out,
                          SurfacePrefixOutcome* status) {
        *out = replay;
        *status = SurfacePrefixOutcome::kApplied;
        return true;
      });
  auto prefs = engine.conversion_preferences();
  prefs.checked_plan = plan;
  SurfacePrefixConstraint constraint;
  constraint.prefix = "講演を聴く";
  const auto validate = [&] {
    SurfacePrefixOutcome outcome;
    return engine.ConvertForCheck(*composer_, Context(), prefs, &constraint,
                                  &outcome);
  };
  ASSERT_TRUE(validate());
  plan->replay = SegmentReplay::kStandard;
  EXPECT_FALSE(validate());
  plan->replay = SegmentReplay::kReplaceBoth;
  plan->require_exact_replay = false;
  EXPECT_FALSE(validate());
  plan->require_exact_replay = true;
  for (auto* word :
       {&plan->original[0],
        replay.mutable_conversion_segment(1)->mutable_candidate(0)}) {
    const auto saved = *word;
    word->attributes |= converter::Attribute::USER_DICTIONARY;
    EXPECT_FALSE(validate());
    *word = saved;
    word->key = "べつ";
    EXPECT_FALSE(validate());
    *word = saved;
  }
  plan->changed.pop_back();
  EXPECT_FALSE(validate());

  // A separately scored single edit must replay from its own source.
  plan->original[1] = replay.conversion_segment(1).candidate(0);
  plan->replay = SegmentReplay::kStandard;
  EXPECT_FALSE(validate());
  plan->replay = SegmentReplay::kShortPair;
  ASSERT_TRUE(validate());
  plan->require_exact_replay = false;
  EXPECT_FALSE(validate());
  plan->require_exact_replay = true;
  plan->restore_focus_source = true;
  EXPECT_FALSE(validate());
  plan->restore_focus_source = false;
  auto* edited = replay.mutable_conversion_segment(0)->mutable_candidate(0);
  edited->value = edited->content_value = "公園を";
  EXPECT_FALSE(validate());
}

TEST_F(EngineConverterTest, JoinedReplayRequiresTheExactUnprotectedPath) {
  config_->set_use_rinna_reranking(true);
  config_->set_use_live_conversion(false);
  config_->set_use_zenz_live_correction(true);
  auto mock = std::make_shared<MockConverter>();
  EngineConverter engine(mock, request_, config_);
  composer_->InsertCharacterPreedit("かいかんのこうえんかんであう");
  Segments initial;
  AddSegmentWithSingleCandidate(&initial, "かいかん", "快感");
  AddSegmentWithSingleCandidate(&initial, "の", "の");
  AddSegmentWithSingleCandidate(&initial, "こうえん", "公園");
  AddSegmentWithSingleCandidate(&initial, "かんで", "感で");
  AddSegmentWithSingleCandidate(&initial, "あう", "会う");
  auto plan = std::make_shared<CheckedSegmentPlan>();
  for (const auto& part : initial.conversion_segments())
    plan->original.push_back(part.candidate(0));
  plan->changed = {{0, "会館"}, {2, "講演"}, {3, "館で"}};
  plan->require_exact_replay = true;
  plan->replay = SegmentReplay::kJoinLastEdits;
  EXPECT_TRUE(plan->MatchesJoinedPath(2, "こうえんかんで", "講演館で"));
  EXPECT_TRUE(plan->MatchesJoinedPath(3, "あう", "会う"));
  EXPECT_FALSE(plan->MatchesJoinedPath(4, "あう", "会う"));
  EXPECT_FALSE(plan->MatchesJoinedPath(2, "こうえん", "講演館で"));
  EXPECT_FALSE(plan->MatchesJoinedPath(2, "こうえんかんで", "講演館"));
  EXPECT_FALSE(plan->MatchesJoinedPath(3, "あう", "合う"));
  const auto edits = plan->changed;
  for (size_t stem : {0, 1, 3, 4, 5}) {
    plan->changed[1].first = stem;
    EXPECT_FALSE(plan->MatchesJoinedPath(0, "かいかん", "会館"));
  }
  plan->changed = edits;
  plan->changed[2].second.clear();
  EXPECT_FALSE(plan->MatchesJoinedPath(0, "かいかん", "会館"));
  plan->changed = edits;
  Segments replay;
  AddSegmentWithSingleCandidate(&replay, "かいかん", "会館");
  AddSegmentWithSingleCandidate(&replay, "の", "の");
  AddSegmentWithSingleCandidate(&replay, "こうえんかんで", "講演館で");
  AddSegmentWithSingleCandidate(&replay, "あう", "会う");
  EXPECT_CALL(*mock, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([&](const ConversionRequest&,
                          const SurfacePrefixConstraint&, Segments* out,
                          SurfacePrefixOutcome* status) {
        *out = replay;
        *status = SurfacePrefixOutcome::kApplied;
        return true;
      });
  auto prefs = engine.conversion_preferences();
  prefs.checked_plan = plan;
  SurfacePrefixConstraint constraint;
  constraint.prefix = "会館の講演館で会う";
  const auto validate = [&] {
    SurfacePrefixOutcome outcome;
    return engine.ConvertForCheck(*composer_, Context(), prefs, &constraint,
                                  &outcome);
  };
  ASSERT_TRUE(validate());
  plan->replay = SegmentReplay::kStandard;
  EXPECT_FALSE(validate());
  plan->replay = SegmentReplay::kJoinLastEdits;
  plan->require_exact_replay = false;
  EXPECT_FALSE(validate());
  plan->require_exact_replay = true;
  plan->restore_focus_source = true;
  EXPECT_FALSE(validate());
  plan->restore_focus_source = false;
  config_->set_use_rinna_reranking(false);
  EXPECT_FALSE(validate());
  config_->set_use_rinna_reranking(true);
  for (auto* word :
       {&plan->original[3],
        replay.mutable_conversion_segment(2)->mutable_candidate(0)}) {
    const auto saved = *word;
    word->attributes |= converter::Attribute::USER_DICTIONARY;
    EXPECT_FALSE(validate());
    *word = saved;
    word->reading_correction = converter::Candidate::ReadingCorrection::kTyping;
    word->corrected_reading = "かん";
    EXPECT_FALSE(validate());
    *word = saved;
    word->user_dictionary_spans.push_back({0, 0, "かん", "館", 10, 11});
    EXPECT_FALSE(validate());
    *word = saved;
    word->proper_noun_spans.push_back({0, 0, "かん", "館", {"かん"}});
    EXPECT_FALSE(validate());
    *word = saved;
  }
  ASSERT_TRUE(validate());
  constraint.prefix += "。";
  EXPECT_FALSE(validate());
}

TEST_F(EngineConverterTest, CheckAndReplayPreserveAnUnchangedSegment) {
  auto mock = std::make_shared<MockConverter>();
  EngineConverter engine(mock, request_, config_);
  composer_->InsertCharacterPreedit("みっかにはしをわたる");
  Segments initial;
  const auto add = [&](const char* key, const char* word) {
    auto* part = initial.add_segment();
    part->set_key(key);
    auto* c = part->add_candidate();
    c->key = c->content_key = key;
    c->value = c->content_value = word;
    return part;
  };
  add("みっかに", "3日に");
  auto* middle = add("はしを", "端を");
  auto* alt = middle->add_candidate();
  alt->key = alt->content_key = "はしを";
  alt->value = alt->content_value = "橋を";
  add("わたる", "渡る");
  EXPECT_CALL(*mock, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(initial), Return(true)));
  auto prefs = engine.conversion_preferences();
  auto baseline =
      engine.ConvertForCheck(*composer_, Context(), prefs, nullptr, nullptr);
  ASSERT_TRUE(baseline);
  auto plan = std::make_shared<CheckedSegmentPlan>();
  plan->original = baseline->checked_heads;
  ASSERT_EQ(plan->original.size(), 3);
  plan->changed = {{1, "橋を"}};
  prefs.checked_plan = plan;
  SurfacePrefixConstraint constraint;
  constraint.prefix = "3日に橋を渡る";
  SurfacePrefixOutcome outcome;
  bool protect = false;
  bool existing = false;
  bool wrong_boundary = false;
  EXPECT_CALL(*mock, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([&](const ConversionRequest&,
                          const SurfacePrefixConstraint&, Segments* out,
                          SurfacePrefixOutcome* status) {
        *out = initial;
        auto* c = out->mutable_conversion_segment(0)->mutable_candidate(0);
        c->value = c->content_value = "三日に";
        c->proper_noun_spans.push_back({0, 0, "みっか", "三日", {"みっか"}});
        if (protect) c->attributes |= converter::Attribute::USER_DICTIONARY;
        if (existing) {
          *out->mutable_conversion_segment(0)->add_candidate() =
              initial.conversion_segment(0).candidate(0);
        }
        if (wrong_boundary) out->mutable_conversion_segment(2)->set_key("わた");
        out->mutable_conversion_segment(1)->move_candidate(1, 0);
        *status = SurfacePrefixOutcome::kApplied;
        return true;
      });
  for (bool from_user : {true, false}) {
    protect = from_user;
    auto checked = engine.ConvertForCheck(*composer_, Context(), prefs,
                                          &constraint, &outcome);
    ASSERT_TRUE(checked);
    EXPECT_EQ(checked->value, from_user ? "三日に橋を渡る" : "3日に橋を渡る");
  }
  config_->set_use_rinna_reranking(true);
  config_->set_use_live_conversion(false);
  config_->set_use_zenz_live_correction(true);
  plan->require_exact_replay = true;
  const auto exact = [&] {
    return engine.ConvertForCheck(*composer_, Context(), prefs, &constraint,
                                  &outcome);
  };
  EXPECT_FALSE(exact());
  plan->restore_focus_source = true;
  ASSERT_TRUE(exact());
  EXPECT_EQ(exact()->value, constraint.prefix);
  protect = true;
  EXPECT_FALSE(exact());
  protect = false;
  auto& correction = plan->original[0].reading_correction;
  const auto saved = correction;
  correction = converter::Candidate::ReadingCorrection::kTyping;
  plan->original[0].corrected_reading = "さんにちに";
  EXPECT_FALSE(exact());
  plan->original[0].corrected_reading.clear();
  correction = saved;
  plan->restore_focus_source = false;
  plan->require_exact_replay = false;
  config_->set_use_rinna_reranking(false);
  plan->original[0].proper_noun_spans.push_back(
      {0, 0, "みっか", "3日", {"みっか"}});
  auto protected_name = engine.ConvertForCheck(*composer_, Context(), prefs,
                                               &constraint, &outcome);
  ASSERT_TRUE(protected_name);
  EXPECT_EQ(protected_name->value, "三日に橋を渡る");
  plan->original[0].proper_noun_spans.clear();
  // Same text with the wrong edit plan must not move an unrelated word.
  plan->changed = {{2, "橋を"}};
  auto wrong_edit = engine.ConvertForCheck(*composer_, Context(), prefs,
                                           &constraint, &outcome);
  ASSERT_TRUE(wrong_edit);
  EXPECT_EQ(wrong_edit->value, "三日に橋を渡る");
  plan->changed = {{1, "橋を"}};
  wrong_boundary = true;
  auto mismatch = engine.ConvertForCheck(*composer_, Context(), prefs,
                                         &constraint, &outcome);
  ASSERT_TRUE(mismatch);
  EXPECT_EQ(mismatch->value, "三日に橋を渡る");
  wrong_boundary = false;
  existing = true;
  // Neither the restored candidate nor the replacement may be a name.
  for (int index : {0, 1}) {
    auto* candidate =
        initial.mutable_conversion_segment(index)->mutable_candidate(index);
    candidate->proper_noun_spans.push_back(
        {0, 0, candidate->key, candidate->value, {candidate->key}});
    auto guarded = engine.ConvertForCheck(*composer_, Context(), prefs,
                                          &constraint, &outcome);
    ASSERT_TRUE(guarded);
    EXPECT_EQ(guarded->value, "三日に橋を渡る");
    candidate->proper_noun_spans.clear();
  }
  EXPECT_CALL(*mock, ResizeSegments(_, _, 0, _)).WillOnce(Return(false));
  ASSERT_TRUE(engine.ConvertWithSurfacePrefix(*composer_, Context(), prefs,
                                              constraint, &outcome));
  EXPECT_EQ(outcome, SurfacePrefixOutcome::kApplied);
  const auto& current = GetSegments(engine);
  EXPECT_EQ(current.conversion_segment(0).candidate(0).value, "3日に");
  ASSERT_EQ(current.conversion_segment(0).candidates_size(), 2);
  EXPECT_EQ(current.conversion_segment(0).candidate(1).value, "三日に");
  EXPECT_EQ(current.conversion_segment(1).candidate(0).value, "橋を");
  EXPECT_TRUE(current.conversion_segment(0).candidate(0).attributes &
              converter::Attribute::NO_LEARNING);
}

TEST_F(EngineConverterTest, ConvertForCheckMarksTheUsersWords) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterPreedit("きょうはあめ");
  Segments result;
  for (const auto& [key, value, attributes] :
       std::vector<std::tuple<std::string, std::string, uint32_t>>{
           {"きょうは", "今日は", 0},
           {"あめ", "飴", converter::Attribute::USER_DICTIONARY}}) {
    Segment* segment = result.add_segment();
    segment->set_key(key);
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = candidate->content_key = key;
    candidate->value = candidate->content_value = value;
    candidate->attributes = attributes;
  }
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(result), Return(true)));
  const std::optional<ConversionForCheck> check = converter.ConvertForCheck(
      *composer_, Context::default_instance(),
      converter.conversion_preferences(), nullptr, nullptr);
  ASSERT_TRUE(check.has_value());
  EXPECT_EQ(check->value, "今日は飴");
  ASSERT_EQ(check->user_ranges.size(), 1);
  EXPECT_EQ(check->user_ranges[0].first, 3);
  EXPECT_EQ(check->user_ranges[0].second, 4);
}

// Only the user's word in a segment is marked: the content word, not the
// words after it, unless the content word cannot be placed in the segment.
TEST_F(EngineConverterTest, ConvertForCheckMarksOnlyTheUsersWordInASegment) {
  struct Case {
    const char* value;
    const char* content_value;
    size_t from;
    size_t to;
  };
  constexpr Case kCases[] = {
      {"戻り値の方", "戻り値", 0, 3},   // The word, not の方.
      {"お戻り値の方", "戻り値", 1, 4}, // A prefix before it.
      {"戻り値", "戻り値", 0, 3},       // The whole segment is the word.
      {"値の値", "値", 0, 3},           // Twice: the whole segment.
      {"戻り値の方", "", 0, 5},         // No content word: the whole.
  };
  for (const Case& test_case : kCases) {
    SCOPED_TRACE(test_case.value);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    composer_->Reset();
    composer_->InsertCharacterPreedit("もどりちのかた");
    Segments result;
    Segment* segment = result.add_segment();
    segment->set_key("もどりちのかた");
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = "もどりちのかた";
    candidate->content_key = "もどりち";
    candidate->value = test_case.value;
    candidate->content_value = test_case.content_value;
    candidate->attributes = converter::Attribute::USER_DICTIONARY;
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(result), Return(true)));
    const std::optional<ConversionForCheck> check = converter.ConvertForCheck(
        *composer_, Context::default_instance(),
        converter.conversion_preferences(), nullptr, nullptr);
    ASSERT_TRUE(check.has_value());
    ASSERT_EQ(check->user_ranges.size(), 1);
    EXPECT_EQ(check->user_ranges[0].first, test_case.from);
    EXPECT_EQ(check->user_ranges[0].second, test_case.to);
  }
}

TEST_F(EngineConverterTest, ConvertForCheckReportsProperNouns) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterPreedit("ぶたいはもくさじんじゃ");
  Segments result;
  Segment* segment = result.add_segment();
  segment->set_key("ぶたいは");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = candidate->content_key = "ぶたいは";
  candidate->value = candidate->content_value = "舞台は";
  segment = result.add_segment();
  segment->set_key("もくさじんじゃ");
  candidate = segment->add_candidate();
  candidate->key = candidate->content_key = "もくさじんじゃ";
  candidate->value = candidate->content_value = "儛草神社";
  converter::ProperNounSpan name;
  name.key = "もくさ";
  name.value = "儛草";
  candidate->proper_noun_spans.push_back(name);
  converter::ProperNounSpan stale;
  stale.key = "もくさ";
  stale.value = "木佐";
  candidate->proper_noun_spans.push_back(stale);
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(result), Return(true)));
  const std::optional<ConversionForCheck> check = converter.ConvertForCheck(
      *composer_, Context::default_instance(),
      converter.conversion_preferences(), nullptr, nullptr);
  ASSERT_TRUE(check.has_value());
  // Offsets are in the whole reading and text; a span the candidate does not
  // have is left out.
  ASSERT_EQ(check->proper_nouns.size(), 1);
  EXPECT_EQ(check->proper_nouns[0].value, "儛草");
  EXPECT_EQ(check->proper_nouns[0].key_offset, std::string("ぶたいは").size());
  EXPECT_EQ(check->proper_nouns[0].value_offset, std::string("舞台は").size());
}

TEST_F(EngineConverterTest, NameOffsetsAfterAnEmptyCandidateKey) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterPreedit("きょうははやしとはやし");
  Segments result;
  Segment* first = result.add_segment();
  first->set_key("きょうは");
  first->add_candidate()->value = "今日は";
  for (const std::string suffix : {"と", ""}) {
    Segment* segment = result.add_segment();
    segment->set_key("はやし" + suffix);
    auto* top = segment->add_candidate();
    top->key = segment->key();
    top->value = "林" + suffix;
    converter::ProperNounSpan name;
    name.key = "はやし";
    name.value = "林";
    name.token_readings = {"はやし"};
    top->proper_noun_spans.push_back(name);
  }
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(result), Return(true)));
  const auto check = converter.ConvertForCheck(
      *composer_, Context::default_instance(),
      converter.conversion_preferences(), nullptr, nullptr);
  ASSERT_TRUE(check.has_value());
  ASSERT_EQ(check->proper_nouns.size(), 2);
  EXPECT_EQ(check->proper_nouns[0].key_offset, std::string("きょうは").size());
  EXPECT_EQ(check->proper_nouns[1].key_offset,
            std::string("きょうははやしと").size());
}

TEST_F(EngineConverterTest, ConvertForCheckFailsWhereConvertWould) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  composer_->InsertCharacterPreedit(kChars_Aiueo);
  EXPECT_CALL(*mock_converter, StartConversion(_, _)).WillOnce(Return(false));
  EXPECT_FALSE(converter
                   .ConvertForCheck(*composer_, Context::default_instance(),
                                    converter.conversion_preferences(),
                                    nullptr, nullptr)
                   .has_value());
}

// The retry key: which words it is given, and which it leaves to the user.
TEST_F(EngineConverterTest, RetrySegmentsAcrossSeveralSegments) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(live);
    config_->set_use_live_conversion(live);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    Segments segments;
    AddSegmentWithSingleCandidate(&segments, "わたしの", "私の");
    Segment* const first = segments.mutable_conversion_segment(0);
    const auto add = [](Segment* segment, const std::string& key,
                        const std::string& value) {
      converter::Candidate* const candidate = segment->add_candidate();
      candidate->key = candidate->content_key = key;
      candidate->value = candidate->content_value = value;
      return candidate;
    };
    add(first, "わたしのなまえは", "私の名前は")->converted_segment_count = 2;
    add(first, "わたしの", "渡しの");
    add(first, "わたしの", "設定をオン")->attributes |=
        converter::Attribute::COMMAND_CANDIDATE;
    add(first, "わたしの", "20261225")->attributes |=
        converter::Attribute::NO_LEARNING;
    add(first, "わたくしの", "私くしの");
    AddSegmentWithSingleCandidate(&segments, "なまえは", "名前は");
    add(segments.mutable_conversion_segment(1), "なまえは", "生絵は");
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    EXPECT_CALL(*mock_converter, FocusSegmentValue(_, _, _))
        .WillRepeatedly(Return(true));
    EXPECT_CALL(*mock_converter, CommitSegmentValue(_, _, _))
        .WillRepeatedly(FixSegmentValue);
    composer_->Reset();
    composer_->InsertCharacterPreedit("わたしのなまえは");
    ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));

    const std::vector<RetrySegment> original = converter.GetRetrySegments();
    ASSERT_EQ(original.size(), 2);
    std::vector<std::string> values;
    for (const RetryAlternative& word : original[0].alternatives) {
      values.push_back(word.value);
    }
    EXPECT_THAT(values, ::testing::ElementsAre("私の", "私の名前は", "渡しの"));

    // Put there by the key: replaced again by it.
    const std::unique_ptr<EngineConverterInterface> wide(converter.Clone());
    const std::vector<RetryReplacement> joined = {{0, "私の名前は", 2}};
    ASSERT_TRUE(wide->ReplaceForRetry(joined));
    EXPECT_FALSE(wide->IsCandidateListVisible());
    std::vector<RetrySegment> shown = wide->GetRetrySegments();
    EXPECT_EQ(shown[0].value, "私の名前は");
    EXPECT_EQ(shown[0].span, 2);
    EXPECT_FALSE(shown[0].fixed);
    EXPECT_FALSE(shown[0].alternatives.empty());
    ASSERT_TRUE(
        wide->ReplaceForRetry(std::vector<RetryReplacement>{{0, "渡しの", 1}}));
    EXPECT_EQ(wide->GetRetrySegments()[0].value, "渡しの");
    // The converter it was made from is as it was.
    EXPECT_EQ(converter.GetRetrySegments(), original);
    // No such word.
    for (const char* value : {"私", "設定をオン"}) {
      const std::unique_ptr<EngineConverterInterface> copy(converter.Clone());
      EXPECT_FALSE(
          copy->ReplaceForRetry(std::vector<RetryReplacement>{{0, value, 1}}));
    }

    // Chosen by the user: neither it nor what it covers.
    converter.CandidateNext(*composer_, Context::default_instance());
    shown = converter.GetRetrySegments();
    ASSERT_EQ(shown[0].value, "私の名前は");
    EXPECT_TRUE(shown[0].fixed);
    EXPECT_TRUE(shown[1].fixed);
    EXPECT_TRUE(shown[0].alternatives.empty());
    converter.CandidatePrev();
    shown = converter.GetRetrySegments();
    EXPECT_EQ(shown[0].value, "私の");
    EXPECT_TRUE(shown[0].fixed);
    EXPECT_FALSE(shown[1].fixed);
  }
}

// The text of another reading, put in the list below what the reading typed
// is converted to.
TEST_F(EngineConverterTest, RetryShowsAnotherReading) {
  using Change = RetryReadingChange;
  for (const bool live : {false, true}) {
    SCOPED_TRACE(live);
    config_->set_use_live_conversion(live);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    Segments segments;
    AddSegmentWithSingleCandidate(&segments, "かいぎの", "会議の");
    AddSegmentWithSingleCandidate(&segments, "しちょうを", "視聴を");
    AddSegmentWithSingleCandidate(&segments, "おくる", "送る");
    const auto add = [&](const std::string& value) {
      converter::Candidate* const row =
          segments.mutable_conversion_segment(1)->add_candidate();
      row->key = row->content_key = "しちょうを";
      row->value = row->content_value = value;
      return row;
    };
    add("市長を");
    converter::Candidate* const listed = add("支庁を");
    listed->reading_correction =
        converter::Candidate::ReadingCorrection::kTyping;
    listed->corrected_reading = "しちょおを";
    listed->attributes |= converter::Attribute::TYPING_CORRECTION |
                          converter::Attribute::NO_LEARNING;
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    EXPECT_CALL(*mock_converter, FocusSegmentValue(_, _, _))
        .WillRepeatedly(Return(true));
    EXPECT_CALL(*mock_converter, CommitSegmentValue(_, _, _))
        .WillRepeatedly(FixSegmentValue);
    composer_->Reset();
    composer_->InsertCharacterPreedit("かいぎのしちょうをおくる");
    ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));

    const auto shown_after = [&](const Change& change) {
      const std::unique_ptr<EngineConverterInterface> copy(converter.Clone());
      if (!copy->ReplaceReadingForRetry(change)) return std::string("no");
      EXPECT_FALSE(copy->IsCandidateListVisible());
      commands::Output output;
      copy->FillOutput(*composer_, &output);
      std::string text;
      for (const auto& segment : output.preedit().segment()) {
        absl::StrAppend(&text, segment.value());
        if (!segment.corrected_reading().empty()) {
          absl::StrAppend(&text, "(", segment.key(), ">",
                          segment.corrected_reading(),
                          segment.shows_corrected_reading() ? "" : "?", ")");
        }
      }
      return text;
    };
    Change change = {1, 1, "しちょうを", "しりょうを", "資料を"};
    EXPECT_EQ(shown_after(change), "会議の資料を(しちょうを>しりょうを)送る");
    // The row that is there already.
    EXPECT_EQ(shown_after({1, 1, "しちょうを", "しちょおを", "支庁を"}),
              "会議の支庁を(しちょうを>しちょおを)送る");
    // A word of the reading typed, another reading's row, another range.
    EXPECT_EQ(shown_after({1, 1, "しちょうを", "しりょうを", "市長を"}), "no");
    EXPECT_EQ(shown_after({1, 1, "しちょうを", "しりょうを", "支庁を"}), "no");
    EXPECT_EQ(shown_after({0, 1, "しちょうを", "しりょうを", "資料を"}), "no");
    EXPECT_EQ(shown_after({2, 2, "しちょうを", "しりょうを", "資料を"}), "no");
    // Over two segments.
    EXPECT_EQ(shown_after({0, 2, "かいぎのしちょうを", "かいぎのしりょうを",
                           "会議の資料を"}),
              "会議の資料を(かいぎのしちょうを>かいぎのしりょうを)送る");

    // The list tells a typing error, and not a particle.
    for (const bool particle : {false, true}) {
      const std::unique_ptr<EngineConverterInterface> copy(converter.Clone());
      change.particle = particle;
      ASSERT_TRUE(copy->ReplaceReadingForRetry(change));
      ASSERT_TRUE(copy->RestoreTypedReadings());
      EXPECT_EQ(copy->GetRetrySegments()[1].value, "視聴を");
      EXPECT_FALSE(copy->RestoreTypedReadings());
      copy->SetCandidateListVisible(true);
      commands::Output output;
      copy->FillOutput(*composer_, &output);
      ASSERT_GT(output.candidate_window().candidate_size(), 1);
      EXPECT_EQ(output.candidate_window().candidate(0).value(), "視聴を");
      const auto& row = output.candidate_window().candidate(1);
      EXPECT_EQ(row.value(), "資料を");
      EXPECT_EQ(row.annotation().prefix().empty(), particle);
    }

    // A word over two segments goes as a whole.
    {
      const std::unique_ptr<EngineConverterInterface> copy(converter.Clone());
      ASSERT_TRUE(copy->ReplaceReadingForRetry(
          {0, 2, "かいぎのしちょうを", "かいぎのしりょうを", "会議の資料を"}));
      EXPECT_FALSE(copy->ReplaceReadingForRetry(change));
    }

    // Neither what the user chose nor a segment with the user's length.
    converter.SegmentFocusRight();
    converter.CandidateNext(*composer_, Context::default_instance());
    EXPECT_EQ(shown_after({1, 1, "しちょうを", "しりょうを", "資料を"}), "no");
  }
}

// A word over two segments put there by the key: a partial commit uses the
// reading of both once and leaves only the rest.
TEST_F(EngineConverterTest, RetryWordOverSegmentsIsCommittedOnce) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "わたしの", "私の");
  AddSegmentWithSingleCandidate(&segments, "なまえは", "名前は");
  AddSegmentWithSingleCandidate(&segments, "なかの", "中野");
  converter::Candidate* const joined =
      segments.mutable_conversion_segment(0)->add_candidate();
  joined->key = joined->content_key = "わたしのなまえは";
  joined->value = joined->content_value = "渡しの名前は";
  joined->converted_segment_count = 2;
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, _, _))
      .WillRepeatedly(Return(true));
  EXPECT_CALL(*mock_converter, CommitSegments(_, ::testing::ElementsAre(1)))
      .WillOnce([](Segments* segments, absl::Span<const int>) {
        for (int i = 0; i < 2; ++i) {
          segments->mutable_segment(i)->set_segment_type(Segment::SUBMITTED);
        }
        return true;
      });
  composer_->Reset();
  composer_->InsertCharacterPreedit("わたしのなまえはなかの");
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  ASSERT_TRUE(converter.ReplaceForRetry(
      std::vector<RetryReplacement>{{0, "渡しの名前は", 2}}));
  size_t size = 0;
  converter.CommitFirstSegment(*composer_, Context::default_instance(), &size);
  EXPECT_EQ(size, Util::CharsLen("わたしのなまえは"));
  commands::Output output;
  converter.FillOutput(*composer_, &output);
  EXPECT_EQ(output.result().value(), "渡しの名前は");
  const std::vector<RetrySegment> rest = converter.GetRetrySegments();
  ASSERT_EQ(rest.size(), 1);
  EXPECT_EQ(rest[0].value, "中野");
}

// Converted again: the user's word stays, the key's own only when asked, and
// Convert() without live conversion keeps neither.
TEST_F(EngineConverterTest, ConvertKeepingEditsKeepsTheUsersWord) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(live);
    config_->set_use_live_conversion(live);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    Segments segments;
    AddSegmentWithSingleCandidate(&segments, "きかい", "機会");
    AddSegmentWithSingleCandidate(&segments, "しちょう", "視聴");
    for (const auto& [i, key, value] :
         {std::tuple{0, "きかい", "機械"}, {1, "しちょう", "市長"}}) {
      converter::Candidate* const candidate =
          segments.mutable_conversion_segment(i)->add_candidate();
      candidate->key = candidate->content_key = key;
      candidate->value = candidate->content_value = value;
    }
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));
    EXPECT_CALL(*mock_converter, FocusSegmentValue(_, _, _))
        .WillRepeatedly(Return(true));
    EXPECT_CALL(*mock_converter, CommitSegmentValue(_, _, _))
        .WillRepeatedly(FixSegmentValue);
    composer_->Reset();
    composer_->InsertCharacterPreedit("きかいしちょう");
    const Context& context = Context::default_instance();
    ASSERT_TRUE(converter.Convert(*composer_, context));
    converter.CandidateNext(*composer_, context);
    ASSERT_TRUE(converter.ReplaceForRetry(
        std::vector<RetryReplacement>{{1, "市長", 1}}));
    for (const bool keep_retried : {false, true}) {
      const std::unique_ptr<EngineConverterInterface> copy(converter.Clone());
      ASSERT_TRUE(copy->ConvertKeepingEdits(
          *composer_, context, copy->conversion_preferences(), keep_retried));
      const std::vector<RetrySegment> shown = copy->GetRetrySegments();
      ASSERT_EQ(shown.size(), 2);
      EXPECT_EQ(shown[0].value, "機械");
      EXPECT_TRUE(shown[0].fixed);
      EXPECT_EQ(shown[1].value, keep_retried ? "市長" : "視聴");
      EXPECT_FALSE(shown[1].fixed);
      // Only for that conversion: the setting is as it was.
      EXPECT_EQ(copy->HasLiveChoices(), live);
    }
    if (!live) {
      ASSERT_TRUE(converter.Convert(*composer_, context));
      EXPECT_EQ(converter.GetRetrySegments()[0].value, "機会");
    }
  }
}

// The key's word goes, the length the user gave the segment stays.
TEST_F(EngineConverterTest, ConvertKeepingEditsKeepsTheLengthUnderARetry) {
  config_->set_use_live_conversion(false);
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments joined;
  AddSegmentWithSingleCandidate(&joined, "きかい", "機会");
  Segments split;
  AddSegmentWithSingleCandidate(&split, "きか", "気化");
  converter::Candidate* const other =
      split.mutable_conversion_segment(0)->add_candidate();
  other->key = other->content_key = "きか";
  other->value = other->content_value = "帰化";
  AddSegmentWithSingleCandidate(&split, "い", "胃");
  split.set_resized(true);
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(joined), Return(true)));
  EXPECT_CALL(*mock_converter, ResizeSegment(_, _, _, _))
      .WillRepeatedly(DoAll(SetArgPointee<0>(split), Return(true)));
  EXPECT_CALL(*mock_converter, ResizeSegments(_, _, _, _))
      .WillRepeatedly(DoAll(SetArgPointee<0>(split), Return(true)));
  EXPECT_CALL(*mock_converter, FocusSegmentValue(_, _, _))
      .WillRepeatedly(Return(true));
  EXPECT_CALL(*mock_converter, CommitSegmentValue(_, _, _))
      .WillRepeatedly(FixSegmentValue);
  composer_->Reset();
  composer_->InsertCharacterPreedit("きかい");
  const Context& context = Context::default_instance();
  ASSERT_TRUE(converter.Convert(*composer_, context));
  converter.SegmentWidthShrink(*composer_, context);
  ASSERT_EQ(converter.GetRetrySegments().size(), 2);
  ASSERT_TRUE(
      converter.ReplaceForRetry(std::vector<RetryReplacement>{{0, "帰化", 1}}));
  ASSERT_TRUE(converter.ConvertKeepingEdits(*composer_, context,
                                            converter.conversion_preferences(),
                                            /*keep_retried=*/false));
  const std::vector<RetrySegment> shown = converter.GetRetrySegments();
  ASSERT_EQ(shown.size(), 2);
  EXPECT_EQ(shown[0].key, "きか");
  EXPECT_EQ(shown[0].value, "気化");
}

// A word that lacks the end of the one shown, with a particle or without. One
// written with fewer kana inside is another spelling.
TEST_F(EngineConverterTest, SearchesReadingsOnlyOfTheDefaultRomaji) {
  commands::Context context;
  context.set_is_private_input(true);
  const auto asked = [&](const config::Config& config,
                         transliteration::TransliterationType mode) {
    auto mock_converter = std::make_shared<MockConverter>();
    auto shared = std::make_shared<config::Config>(config);
    EngineConverter converter(mock_converter, request_, shared);
    composer_->Reset();
    composer_->InsertCharacterPreedit("あ");
    Segments segments;
    AddSegmentWithSingleCandidate(&segments, "あ", "亜");
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    int calls = 0;
    ON_CALL(*mock_converter, SearchReadings(_, _, _))
        .WillByDefault([&](const ConversionRequest& request, const Segments&,
                           const std::vector<bool>&) {
          EXPECT_TRUE(request.context().is_private_input());
          EXPECT_TRUE(request.options().without_side_effects);
          ++calls;
          return nullptr;
        });
    converter.SearchReadings(*composer_, context);  // Nothing is converted.
    EXPECT_EQ(calls, 0);
    EXPECT_TRUE(converter.Convert(*composer_, commands::Context()));
    composer_->SetInputMode(mode);
    converter.SearchReadings(*composer_, context);
    return calls == 1;
  };
  config::Config config = *config_;
  EXPECT_TRUE(asked(config, transliteration::HIRAGANA));
  EXPECT_FALSE(asked(config, transliteration::HALF_ASCII));
  EXPECT_FALSE(asked(config, transliteration::FULL_KATAKANA));
  config.set_custom_roman_table("a\tい\n");
  EXPECT_FALSE(asked(config, transliteration::HIRAGANA));
  config = *config_;
  config.set_roman_table_preset_id("azik");
  EXPECT_FALSE(asked(config, transliteration::HIRAGANA));
  config = *config_;
  config.set_preedit_method(config::Config::KANA);
  EXPECT_FALSE(asked(config, transliteration::HIRAGANA));
}

TEST_F(EngineConverterTest, RetrySegmentsLeaveOutAWordCutShort) {
  for (const std::string& particle : {std::string(), std::string("が")}) {
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    Segments segments;
    AddSegmentWithSingleCandidate(&segments, "つづく" + particle,
                                  "続く" + particle);
    AddSegmentWithSingleCandidate(&segments, "かわる" + particle,
                                  "変わる" + particle);
    for (const auto& [i, key, value] : {std::tuple{0, "つづく", "続"},
                                        {0, "つづく", "都築"},
                                        {1, "かわる", "変る"}}) {
      converter::Candidate* const candidate =
          segments.mutable_conversion_segment(i)->add_candidate();
      candidate->content_key = key;
      candidate->content_value = value;
      candidate->key = key + particle;
      candidate->value = value + particle;
    }
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    composer_->Reset();
    composer_->InsertCharacterPreedit("つづく" + particle + "かわる" +
                                      particle);
    ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
    const std::vector<RetrySegment> shown = converter.GetRetrySegments();
    ASSERT_EQ(shown.size(), 2);
    ASSERT_EQ(shown[0].alternatives.size(), 2);
    EXPECT_EQ(shown[0].alternatives[1].value, "都築" + particle);
    ASSERT_EQ(shown[1].alternatives.size(), 2);
    EXPECT_EQ(shown[1].alternatives[1].value, "変る" + particle);
  }
}

// The particle does not go into the word, but it can come out of it.
TEST_F(EngineConverterTest, RetrySegmentsKeepTheParticle) {
  struct Word {
    const char* content_key;
    const char* content_value;
    const char* value;
  };
  const Word today{"きょう", "今日", "今日は"};
  const Word sect{"きょうは", "教派", "教派"};
  const Word capital{"きょう", "京", "京は"};
  const Word whole{"きょうは", "強は", "強は"};
  for (const auto& [words, expected] :
       {std::pair{std::vector{today, sect, capital, whole},
                  std::vector<std::string>{"今日は", "京は", "強は"}},
        {std::vector{sect, today}, {"教派", "今日は"}},
        {std::vector{whole, sect, today}, {"強は", "教派", "今日は"}}}) {
    SCOPED_TRACE(words[0].value);
    auto mock_converter = std::make_shared<MockConverter>();
    EngineConverter converter(mock_converter, request_, config_);
    Segments segments;
    Segment* const segment = segments.add_segment();
    segment->set_key("きょうは");
    for (const Word& word : words) {
      converter::Candidate* const candidate = segment->add_candidate();
      candidate->key = "きょうは";
      candidate->value = word.value;
      candidate->content_key = word.content_key;
      candidate->content_value = word.content_value;
    }
    EXPECT_CALL(*mock_converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    composer_->Reset();
    composer_->InsertCharacterPreedit("きょうは");
    ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
    const std::vector<RetrySegment> shown = converter.GetRetrySegments();
    ASSERT_EQ(shown.size(), 1);
    std::vector<std::string> values;
    for (const RetryAlternative& word : shown[0].alternatives) {
      values.push_back(word.value);
    }
    EXPECT_EQ(values, expected);
  }
}

TEST_F(EngineConverterTest, RetrySegmentsTellTheUsersOwnWords) {
  auto mock_converter = std::make_shared<MockConverter>();
  EngineConverter converter(mock_converter, request_, config_);
  Segments segments;
  AddSegmentWithSingleCandidate(&segments, "ふいんき", "雰囲気");
  Segment* const segment = segments.mutable_conversion_segment(0);
  segment->mutable_candidate(0)->corrected_reading = "ふんいき";
  for (const uint32_t attributes :
       {0u, static_cast<uint32_t>(converter::Attribute::USER_DICTIONARY),
        static_cast<uint32_t>(
            converter::Attribute::USER_SEGMENT_HISTORY_REWRITER)}) {
    converter::Candidate* const candidate = segment->add_candidate();
    candidate->key = candidate->content_key = "ふんいき";
    candidate->value = candidate->content_value =
        absl::StrCat("語", attributes);
    candidate->attributes = attributes;
  }
  EXPECT_CALL(*mock_converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  composer_->Reset();
  composer_->InsertCharacterPreedit("ふいんき");
  ASSERT_TRUE(converter.Convert(*composer_, Context::default_instance()));
  const std::vector<RetrySegment> shown = converter.GetRetrySegments();
  ASSERT_EQ(shown.size(), 1);
  // What Zenz reads: the corrected reading, as its check does.
  EXPECT_EQ(shown[0].reading, "ふんいき");
  ASSERT_EQ(shown[0].alternatives.size(), 4);
  EXPECT_FALSE(shown[0].alternatives[1].own);
  EXPECT_TRUE(shown[0].alternatives[2].own);
  EXPECT_TRUE(shown[0].alternatives[3].own);
}

}  // namespace engine
}  // namespace mozc
