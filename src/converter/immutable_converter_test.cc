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

#include "converter/immutable_converter.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "absl/log/check.h"
#include "absl/strings/string_view.h"
#include "base/util.h"
#include "converter/attribute.h"
#include "converter/candidate.h"
#include "converter/inner_segment.h"
#include "converter/lattice.h"
#include "converter/node.h"
#include "converter/segments.h"
#include "converter/segments_matchers.h"
#include "data_manager/testing/mock_data_manager.h"
#include "dictionary/dictionary_interface.h"
#include "engine/modules.h"
#include "protocol/commands.pb.h"
#include "request/conversion_request.h"
#include "request/options.h"
#include "request/request_test_util.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/test_peer.h"

namespace mozc {

class ImmutableConverterTestPeer : testing::TestPeer<ImmutableConverter> {
 public:
  explicit ImmutableConverterTestPeer(ImmutableConverter& converter)
      : testing::TestPeer<ImmutableConverter>(converter) {}

  // Make them public via peer class.
  PEER_METHOD(MakeLattice);
  PEER_METHOD(FixPathForSurfacePrefix);
  PEER_METHOD(Viterbi);
  PEER_METHOD(AddParallelCompound);
  PEER_METHOD(PreferIntervalNumbers);
  PEER_METHOD(InsertDummyCandidates);
  PEER_METHOD(ApplyFunctionalKanaGuard);
  PEER_METHOD(ApplyAdministrativeRitsuGuard);
  PEER_METHOD(ApplyPlaceSuffixGuard);
  PEER_METHOD(ApplyAdverbialNiGuard);
  PEER_METHOD(ApplyPrefixSuffixPenalty);
};

namespace {

using converter::Attribute;
using converter::Candidate;
using dictionary::DictionaryInterface;
using ::testing::StrEq;

void SetCandidate(std::string key, std::string value, Segment* segment) {
  segment->set_key(key);
  Candidate* candidate = segment->add_candidate();
  candidate->key = key;
  candidate->value = value;
  candidate->content_key = std::move(key);
  candidate->content_value = std::move(value);
}

int GetCandidateIndexByValue(absl::string_view value, const Segment& segment) {
  for (size_t i = 0; i < segment.candidates_size(); ++i) {
    if (segment.candidate(i).value == value) {
      return i;
    }
  }
  return -1;  // not found
}

class MockDataAndImmutableConverter {
 public:
  // Initializes data and immutable converter with given dictionaries. If
  // nullptr is passed, the default mock dictionary is used. This class owns the
  // first argument dictionary but doesn't the second because the same
  // dictionary may be passed to the arguments.
  MockDataAndImmutableConverter() {
    modules_ =
        engine::Modules::Create(std::make_unique<testing::MockDataManager>())
            .value();
    immutable_converter_ = std::make_unique<ImmutableConverter>(*modules_);
    CHECK(immutable_converter_);
  }

  MockDataAndImmutableConverter(
      std::unique_ptr<DictionaryInterface> dictionary,
      std::unique_ptr<DictionaryInterface> suffix_dictionary) {
    modules_ = engine::ModulesPresetBuilder()
                   .PresetDictionary(std::move(dictionary))
                   .PresetSuffixDictionary(std::move(suffix_dictionary))
                   .Build(std::make_unique<testing::MockDataManager>())
                   .value();
    immutable_converter_ = std::make_unique<ImmutableConverter>(*modules_);
    CHECK(immutable_converter_);
  }

  ImmutableConverter* GetConverter() { return immutable_converter_.get(); }
  const dictionary::PosMatcher& GetPosMatcher() const {
    return modules_->GetPosMatcher();
  }
  int Transition(uint16_t rid, uint16_t lid) const {
    return modules_->GetConnector().GetTransitionCost(rid, lid);
  }
  ImmutableConverterTestPeer GetConverterTestPeer() {
    return ImmutableConverterTestPeer(*immutable_converter_);
  }

 private:
  std::unique_ptr<engine::Modules> modules_;
  std::unique_ptr<ImmutableConverter> immutable_converter_;
};

}  // namespace

TEST(ImmutableConverterTest, KeepKeyForPrediction) {
  std::unique_ptr<MockDataAndImmutableConverter> data_and_converter =
      std::make_unique<MockDataAndImmutableConverter>();
  Segments segments;
  const ConversionRequest request =
      ConversionRequestBuilder()
          .SetOptions({.request_type = ConversionRequest::PREDICTION,
                       .max_conversion_candidates_size = 10})
          .Build();
  Segment* segment = segments.add_segment();
  const std::string kRequestKey = "よろしくおねがいしま";
  segment->set_key(kRequestKey);
  EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                          &segments));
  EXPECT_EQ(segments.segments_size(), 1);
  EXPECT_GT(segments.segment(0).candidates_size(), 0);
  EXPECT_EQ(segments.segment(0).key(), kRequestKey);
}

TEST(ImmutableConverterTest, ResegmentTest) {
  std::unique_ptr<MockDataAndImmutableConverter> data_and_converter =
      std::make_unique<MockDataAndImmutableConverter>();
  Segments segments;
  const ConversionRequest request =
      ConversionRequestBuilder()
          .SetOptions({.request_type = ConversionRequest::CONVERSION,
                       .max_conversion_candidates_size = 10})
          .Build();

  {
    segments.Clear();
    Segment* segment = segments.add_segment();
    const std::string kRequestKey = "1ねんせい";
    segment->set_key(kRequestKey);
    EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                            &segments));
    EXPECT_EQ(segments.segments_size(), 2);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "1");
    EXPECT_EQ(segments.segment(1).candidate(0).value, "年生");
  }

  {
    segments.Clear();
    Segment* segment = segments.add_segment();
    const std::string kRequestKey = "ちゅう2";
    segment->set_key(kRequestKey);
    EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                            &segments));
    EXPECT_EQ(segments.segments_size(), 2);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "中");
    EXPECT_EQ(segments.segment(1).candidate(0).value, "2");
  }
}

TEST(ImmutableConverterTest, DummyCandidatesCost) {
  std::unique_ptr<MockDataAndImmutableConverter> data_and_converter =
      std::make_unique<MockDataAndImmutableConverter>();
  Segment segment;
  SetCandidate("てすと", "test", &segment);
  data_and_converter->GetConverterTestPeer().InsertDummyCandidates(&segment,
                                                                   10);
  EXPECT_GE(segment.candidates_size(), 3);
  EXPECT_LT(segment.candidate(0).wcost, segment.candidate(1).wcost);
  EXPECT_LT(segment.candidate(0).wcost, segment.candidate(2).wcost);
}

TEST(ImmutableConverterTest, DummyCandidatesInnerSegmentBoundary) {
  std::unique_ptr<MockDataAndImmutableConverter> data_and_converter =
      std::make_unique<MockDataAndImmutableConverter>();
  Segment segment;
  SetCandidate("てすと", "test", &segment);
  Candidate* c = segment.mutable_candidate(0);
  c->inner_segment_boundary = converter::BuildInnerSegmentBoundary(
      {{3, 2, 3, 2}, {6, 2, 6, 2}}, c->key, c->value);
  EXPECT_EQ(c->inner_segment_boundary.size(), 2);

  data_and_converter->GetConverterTestPeer().InsertDummyCandidates(&segment,
                                                                   10);
  ASSERT_GE(segment.candidates_size(), 3);
  for (size_t i = 1; i < 3; ++i) {
    EXPECT_TRUE(segment.candidate(i).inner_segment_boundary.empty());
  }
}

namespace {
class KeyCheckDictionary : public DictionaryInterface {
 public:
  explicit KeyCheckDictionary(absl::string_view query)
      : target_query_(query), received_target_query_(false) {}
  ~KeyCheckDictionary() override = default;

  bool HasKey(absl::string_view key) const override { return false; }
  bool HasValue(absl::string_view value) const override { return false; }

  void LookupPredictive(absl::string_view key, const ConversionOptions& options,
                        Callback* callback) const override {
    if (key == target_query_) {
      received_target_query_ = true;
    }
  }

  void LookupPrefix(absl::string_view key, const ConversionOptions& options,
                    Callback* callback) const override {
    // No check
  }

  void LookupExact(absl::string_view key, const ConversionOptions& options,
                   Callback* callback) const override {
    // No check
  }

  void LookupReverse(absl::string_view str, const ConversionOptions& options,
                     Callback* callback) const override {
    // No check
  }

  bool received_target_query() const { return received_target_query_; }

  void clear_received_target_query() { received_target_query_ = false; }

 private:
  const std::string target_query_;
  mutable bool received_target_query_;
};
}  // namespace

TEST(ImmutableConverterTest, InnerSegmenBoundaryForPrediction) {
  std::unique_ptr<MockDataAndImmutableConverter> data_and_converter =
      std::make_unique<MockDataAndImmutableConverter>();
  Segments segments;
  Segment* segment = segments.add_segment();
  const std::string kRequestKey = "わたしのなまえはなかのです";
  segment->set_key(kRequestKey);
  const ConversionRequest request =
      ConversionRequestBuilder()
          .SetOptions({.request_type = ConversionRequest::PREDICTION,
                       .max_conversion_candidates_size = 1})
          .Build();
  EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                          &segments));
  ASSERT_EQ(1, segments.segments_size());
  ASSERT_EQ(1, segments.segment(0).candidates_size());

  // Result will be, "私の|名前は|中ノです" with mock dictionary.
  const Candidate& cand = segments.segment(0).candidate(0);
  std::vector<absl::string_view> keys, values, content_keys, content_values;
  for (const auto& iter : cand.inner_segments()) {
    keys.push_back(iter.GetKey());
    values.push_back(iter.GetValue());
    content_keys.push_back(iter.GetContentKey());
    content_values.push_back(iter.GetContentValue());
  }
  ASSERT_EQ(keys.size(), 3);
  EXPECT_EQ(keys[0], "わたしの");
  EXPECT_EQ(keys[1], "なまえは");
  EXPECT_EQ(keys[2], "なかのです");

  ASSERT_EQ(values.size(), 3);
  EXPECT_EQ(values[0], "私の");
  EXPECT_EQ(values[1], "名前は");
  EXPECT_EQ(values[2], "中ノです");

  ASSERT_EQ(3, content_keys.size());
  EXPECT_EQ(content_keys[0], "わたし");
  EXPECT_EQ(content_keys[1], "なまえ");
  EXPECT_EQ(content_keys[2], "なかの");

  ASSERT_EQ(content_values.size(), 3);
  EXPECT_EQ(content_values[0], "私");
  EXPECT_EQ(content_values[1], "名前");
  EXPECT_EQ(content_values[2], "中ノ");
}

TEST(ImmutableConverterTest, NoInnerSegmenBoundaryForConversion) {
  std::unique_ptr<MockDataAndImmutableConverter> data_and_converter =
      std::make_unique<MockDataAndImmutableConverter>();
  Segments segments;
  Segment* segment = segments.add_segment();
  const std::string kRequestKey = "わたしのなまえはなかのです";
  segment->set_key(kRequestKey);
  const ConversionRequest request =
      ConversionRequestBuilder()
          .SetRequestType(ConversionRequest::CONVERSION)
          .Build();
  EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                          &segments));
  EXPECT_LE(1, segments.segments_size());
  EXPECT_LT(0, segments.segment(0).candidates_size());
  for (size_t i = 0; i < segments.segment(0).candidates_size(); ++i) {
    const Candidate& cand = segments.segment(0).candidate(i);
    EXPECT_TRUE(cand.inner_segment_boundary.empty());
  }
}

TEST(ImmutableConverterTest, MakeLatticeKatakana) {
  std::unique_ptr<MockDataAndImmutableConverter> data_and_converter =
      std::make_unique<MockDataAndImmutableConverter>();
  ImmutableConverterTestPeer converter =
      data_and_converter->GetConverterTestPeer();

  Segments segments;

  Segment* segment = segments.add_segment();
  segment->set_segment_type(Segment::FREE);
  segment->set_key("カタカナです");

  Lattice lattice;
  lattice.SetKey("カタカナです");
  const ConversionRequest request;
  converter.MakeLattice(request.options(), &segments, &lattice);

  // If the first character of a node is `ALPHABET` or `KATAKANA`,
  // `AddCharacterTypeBasedNodes` should create a node of the character type.
  const Node* node = lattice.begin_nodes(0).back();
  EXPECT_EQ(node->key, "カタカナ");
  EXPECT_EQ(node->value, "カタカナ");
}

TEST(ImmutableConverterTest,
     SharedIncomingCostsRespectConstraintsAndBoundaries) {
  MockDataAndImmutableConverter fixture;
  const auto& pos = fixture.GetPosMatcher();
  const auto noun = pos.GetGeneralNounId();
  const auto verb = pos.GetContentWordWithConjugationId();
  Segments segments;
  Segment* first = segments.add_segment();
  first->set_segment_type(Segment::FIXED_BOUNDARY);
  first->set_key("ab");
  segments.add_segment()->set_key("c");
  Lattice lattice;
  lattice.SetKey("abc");
  const auto add = [&](size_t start, std::string key, uint16_t id, int cost) {
    Node* node = lattice.NewNode();
    node->key = std::move(key);
    node->lid = node->rid = id;
    node->wcost = cost;
    lattice.Insert(start, node);
    return node;
  };
  Node* left = add(0, "a", noun, 0);
  Node* tied = add(0, "a", noun, 0);
  Node* right = add(1, "b", verb, 10);
  Node* forced = add(1, "b", verb, 20);
  forced->constrained_prev = tied;
  Node* crossing = add(1, "bc", verb, -100);
  Node* cheaper = add(1, "b", verb, -5);
  Node* last = add(2, "c", verb, 1);

  for (int bonus : {0, 500}) {
    ConversionOptions options;
    options.particle_omission_transition_cost_bonus = bonus;
    ASSERT_TRUE(
        fixture.GetConverterTestPeer().Viterbi(options, segments, &lattice));
    const int incoming =
        left->cost + std::max(0, fixture.Transition(noun, verb) - bonus);
    EXPECT_EQ(right->prev, left);
    EXPECT_EQ(right->cost, incoming + 10);
    EXPECT_EQ(forced->prev, tied);
    EXPECT_EQ(forced->cost, incoming + 20);
    EXPECT_EQ(crossing->prev, nullptr);
    EXPECT_EQ(cheaper->prev, left);
    EXPECT_EQ(cheaper->cost, incoming - 5);
    EXPECT_EQ(last->prev, cheaper);
    EXPECT_EQ(last->cost, cheaper->cost + fixture.Transition(verb, verb) + 1);
  }
}

TEST(ImmutableConverterTest, NotConnectedTest) {
  std::unique_ptr<MockDataAndImmutableConverter> data_and_converter =
      std::make_unique<MockDataAndImmutableConverter>();
  ImmutableConverterTestPeer converter =
      data_and_converter->GetConverterTestPeer();

  Segments segments;

  Segment* segment = segments.add_segment();
  segment->set_segment_type(Segment::FIXED_BOUNDARY);
  segment->set_key("しょうめい");

  segment = segments.add_segment();
  segment->set_segment_type(Segment::FREE);
  segment->set_key("できる");

  Lattice lattice;
  lattice.SetKey("しょうめいできる");
  const ConversionRequest request;
  converter.MakeLattice(request.options(), &segments, &lattice);

  converter.Viterbi(request.options(), segments, &lattice);

  // Intentionally segmented position - 1
  const size_t pos = strlen("しょうめ");
  bool tested = false;
  for (const Node* rnode : lattice.begin_nodes(pos)) {
    if (Util::CharsLen(rnode->key) <= 1) {
      continue;
    }
    // If len(rnode->value) > 1, that node should cross over the boundary
    EXPECT_EQ(rnode->prev, nullptr);
    tested = true;
  }
  EXPECT_TRUE(tested);
}

TEST(ImmutableConverterTest, HistoryKeyLengthIsVeryLong) {
  // "あ..." (100 times)
  const std::string kA100 =
      "あああああああああああああああああああああああああ"
      "あああああああああああああああああああああああああ"
      "あああああああああああああああああああああああああ"
      "あああああああああああああああああああああああああ";

  // Set up history segments.
  Segments segments;
  for (int i = 0; i < 4; ++i) {
    Segment* segment = segments.add_segment();
    segment->set_key(kA100);
    segment->set_segment_type(Segment::HISTORY);
    Candidate* candidate = segment->add_candidate();
    candidate->key = kA100;
    candidate->value = kA100;
  }

  // Set up a conversion segment.
  Segment* segment = segments.add_segment();
  const std::string kRequestKey = "あ";
  segment->set_key(kRequestKey);

  // Verify that history segments are cleared due to its length limit and at
  // least one candidate is generated.
  std::unique_ptr<MockDataAndImmutableConverter> data_and_converter =
      std::make_unique<MockDataAndImmutableConverter>();
  const ConversionRequest request =
      ConversionRequestBuilder()
          .SetRequestType(ConversionRequest::CONVERSION)
          .Build();
  EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                          &segments));
  EXPECT_EQ(segments.history_segments_size(), 0);
  ASSERT_EQ(segments.conversion_segments_size(), 1);
  EXPECT_GT(segments.segment(0).candidates_size(), 0);
  EXPECT_EQ(segments.segment(0).key(), kRequestKey);
}

namespace {
bool AutoPartialSuggestionTestHelper(const ConversionRequest& request) {
  std::unique_ptr<MockDataAndImmutableConverter> data_and_converter =
      std::make_unique<MockDataAndImmutableConverter>();
  Segments segments;
  ConversionRequest::Options options = request.options();
  options.request_type = ConversionRequest::PREDICTION;
  options.max_conversion_candidates_size = 10;
  const ConversionRequest conversion_request =
      ConversionRequestBuilder()
          .SetConversionRequest(request)
          .SetOptions(std::move(options))
          .Build();
  Segment* segment = segments.add_segment();
  const std::string kRequestKey = "わたしのなまえはなかのです";
  segment->set_key(kRequestKey);
  EXPECT_TRUE(data_and_converter->GetConverter()->Convert(
      conversion_request.options(), &segments));
  EXPECT_EQ(segments.conversion_segments_size(), 1);
  EXPECT_LT(0, segments.segment(0).candidates_size());
  bool includes_only_first = false;
  absl::string_view segment_key = segments.segment(0).key();
  for (size_t i = 0; i < segments.segment(0).candidates_size(); ++i) {
    const Candidate& cand = segments.segment(0).candidate(i);
    if (cand.key.size() < segment_key.size() &&
        segment_key.starts_with(cand.key)) {
      includes_only_first = true;
      break;
    }
  }
  return includes_only_first;
}
}  // namespace

TEST(ImmutableConverterTest, EnableAutoPartialSuggestion) {
  const ConversionRequest conversion_request =
      ConversionRequestBuilder()
          .SetOptions({.create_partial_candidates = true})
          .Build();
  EXPECT_TRUE(conversion_request.options().create_partial_candidates);
  EXPECT_TRUE(AutoPartialSuggestionTestHelper(conversion_request));
}

TEST(ImmutableConverterTest, DisableAutoPartialSuggestion) {
  const ConversionRequest conversion_request =
      ConversionRequestBuilder()
          .SetOptions({.create_partial_candidates = false})
          .Build();
  EXPECT_FALSE(AutoPartialSuggestionTestHelper(conversion_request));
}

TEST(ImmutableConverterTest, AutoPartialSuggestionDefault) {
  const ConversionRequest conversion_request;
  EXPECT_FALSE(AutoPartialSuggestionTestHelper(conversion_request));
}

TEST(ImmutableConverterTest, FirstInnerSegment) {
  commands::Request request;
  request_test_util::FillMobileRequest(&request);
  const ConversionRequest conversion_request =
      ConversionRequestBuilder()
          .SetRequest(request)
          .SetOptions({
              .request_type = ConversionRequest::PREDICTION,
              .max_conversion_candidates_size = 100,
              .create_partial_candidates = true,
          })
          .Build();

  auto data_and_converter = std::make_unique<MockDataAndImmutableConverter>();

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("くるまでこうどうした");
  EXPECT_TRUE(data_and_converter->GetConverter()->Convert(
      conversion_request.options(), &segments));

  constexpr auto KeyIs = [](const auto& key) {
    return Field(&Candidate::key, StrEq(key));
  };

  EXPECT_THAT(*segment, ContainsCandidate(KeyIs("くるまでこうどうした")));
  EXPECT_THAT(*segment, ContainsCandidate(KeyIs("くるまで")));
  EXPECT_THAT(*segment, ContainsCandidate(KeyIs("くる")));
}

TEST(ImmutableConverterTest, FirstInnerSegmentFiltering) {
  commands::Request request;
  request_test_util::FillMobileRequest(&request);
  const ConversionRequest conversion_request =
      ConversionRequestBuilder()
          .SetRequest(request)
          .SetOptions({
              .request_type = ConversionRequest::PREDICTION,
              .max_conversion_candidates_size = 100,
              .create_partial_candidates = true,
          })
          .Build();

  auto data_and_converter = std::make_unique<MockDataAndImmutableConverter>();
  constexpr auto ValueIs = [](const auto& value) {
    return Field(&Candidate::value, StrEq(value));
  };

  {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("したとき");
    EXPECT_TRUE(data_and_converter->GetConverter()->Convert(
        conversion_request.options(), &segments));

    EXPECT_THAT(*segment, ContainsCandidate(ValueIs("した時")));
    // The same segment structure, but included by char coverage rule.
    EXPECT_THAT(*segment, ContainsCandidate(ValueIs("したとき")));
  }
  {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("のとき");
    EXPECT_TRUE(data_and_converter->GetConverter()->Convert(
        conversion_request.options(), &segments));

    EXPECT_THAT(*segment, ContainsCandidate(ValueIs("の時")));
    // The same segment structure, included by char coverage.
    EXPECT_THAT(*segment, ContainsCandidate(ValueIs("のとき")));
  }
  {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("かえる");
    EXPECT_TRUE(data_and_converter->GetConverter()->Convert(
        conversion_request.options(), &segments));

    EXPECT_THAT(*segment, ContainsCandidate(ValueIs("換える")));
    EXPECT_THAT(*segment, ContainsCandidate(ValueIs("代える")));
    EXPECT_THAT(*segment, ContainsCandidate(ValueIs("買える")));
    // Included by cost diff
    EXPECT_THAT(*segment, ContainsCandidate(ValueIs("飼える")));
  }
  {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("くるまでこうどうした");
    EXPECT_TRUE(data_and_converter->GetConverter()->Convert(
        conversion_request.options(), &segments));

    EXPECT_THAT(*segment, ContainsCandidate(ValueIs("車で行動した")));
    EXPECT_THAT(*segment, ContainsCandidate(ValueIs("車で")));
    EXPECT_THAT(*segment, ContainsCandidate(ValueIs("来るまで")));
    EXPECT_THAT(*segment, ContainsCandidate(ValueIs("くるまで")));
  }
}

// Confirm t13n (Hiragana to English) conversions twice work (b/427316871).
TEST(ImmutableConverterTest, T13nConversionTwice) {
  std::unique_ptr<MockDataAndImmutableConverter> data_and_converter =
      std::make_unique<MockDataAndImmutableConverter>();
  Segments segments;
  {
    Segment* segment = segments.add_segment();
    segment->set_key("ぐうぐる");
  }
  const ConversionRequest request;
  EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                          &segments));
  ASSERT_EQ(segments.segments_size(), 1);

  const int index =
      GetCandidateIndexByValue("Google", segments.conversion_segment(0));
  ASSERT_NE(index, -1);

  {  // Make the existing segment HISTORY
    Segment& segment = *segments.mutable_segment(0);
    segment.set_segment_type(Segment::HISTORY);
    segment.move_candidate(index, 0);
    if (index != 0) {
      segment.mutable_candidate(0)->attributes |= Attribute::RERANKED;
    }
  }

  {  // Add a new segment for t13n conversion again.
    Segment* segment = segments.add_segment();
    segment->set_key("ぐーぐる");
  }
  EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                          &segments));
  ASSERT_EQ(segments.segments_size(), 2);
  ASSERT_EQ(segments.conversion_segments_size(), 1);

  ASSERT_NE(GetCandidateIndexByValue("Google", segments.conversion_segment(0)),
            -1);
}

TEST(ImmutableConverterTest, ParticleOmissionBonusTest) {
  auto data_and_converter = std::make_unique<MockDataAndImmutableConverter>();
  const std::string kRequestKey = "あんけーとひかえる";

  int cost_bonus_2000 = 0;
  {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key(kRequestKey);

    commands::Request request_proto;
    request_proto.mutable_decoder_experiment_params()
        ->set_particle_omission_transition_cost_bonus(2000);

    const ConversionRequest request =
        ConversionRequestBuilder()
            .SetRequest(request_proto)
            .SetRequestType(ConversionRequest::CONVERSION)
            .Build();

    EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                            &segments));
    ASSERT_GT(segments.segments_size(), 0);
    ASSERT_GT(segments.segment(0).candidates_size(), 0);
    std::string converted_value;
    for (size_t i = 0; i < segments.segments_size(); ++i) {
      converted_value += segments.segment(i).candidate(0).value;
    }
    EXPECT_EQ(converted_value, "アンケート控える");
    cost_bonus_2000 = segments.segment(0).candidate(0).cost;
  }

  int cost_bonus_2001 = 0;
  {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key(kRequestKey);

    commands::Request request_proto;
    request_proto.mutable_decoder_experiment_params()
        ->set_particle_omission_transition_cost_bonus(2001);

    const ConversionRequest request =
        ConversionRequestBuilder()
            .SetRequest(request_proto)
            .SetRequestType(ConversionRequest::CONVERSION)
            .Build();

    EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                            &segments));
    ASSERT_GT(segments.segments_size(), 0);
    ASSERT_GT(segments.segment(0).candidates_size(), 0);
    std::string converted_value;
    for (size_t i = 0; i < segments.segments_size(); ++i) {
      converted_value += segments.segment(i).candidate(0).value;
    }
    EXPECT_EQ(converted_value, "アンケート控える");
    cost_bonus_2001 = segments.segment(0).candidate(0).cost;
  }

  // Cost of the first segment should be reduced by 1 for bonus 2001 compared to
  // 2000.
  EXPECT_EQ(cost_bonus_2000 - cost_bonus_2001, 1);
}

TEST(ImmutableConverterTest, ParticleOmissionBonusPredictionTest) {
  auto data_and_converter = std::make_unique<MockDataAndImmutableConverter>();
  const std::string kRequestKey = "あんけーとひかえる";

  int cost_bonus_2000 = 0;
  {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key(kRequestKey);

    commands::Request request_proto;
    request_proto.mutable_decoder_experiment_params()
        ->set_particle_omission_transition_cost_bonus(2000);

    const ConversionRequest request =
        ConversionRequestBuilder()
            .SetRequest(request_proto)
            .SetRequestType(ConversionRequest::PREDICTION)
            .Build();

    EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                            &segments));
    ASSERT_GT(segments.segments_size(), 0);
    ASSERT_GT(segments.segment(0).candidates_size(), 0);
    std::string converted_value;
    for (size_t i = 0; i < segments.segments_size(); ++i) {
      converted_value += segments.segment(i).candidate(0).value;
    }
    EXPECT_EQ(converted_value, "アンケート控える");
    cost_bonus_2000 = segments.segment(0).candidate(0).cost;
  }

  int cost_bonus_2001 = 0;
  {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key(kRequestKey);

    commands::Request request_proto;
    request_proto.mutable_decoder_experiment_params()
        ->set_particle_omission_transition_cost_bonus(2001);

    const ConversionRequest request =
        ConversionRequestBuilder()
            .SetRequest(request_proto)
            .SetRequestType(ConversionRequest::PREDICTION)
            .Build();

    EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                            &segments));
    ASSERT_GT(segments.segments_size(), 0);
    ASSERT_GT(segments.segment(0).candidates_size(), 0);
    std::string converted_value;
    for (size_t i = 0; i < segments.segments_size(); ++i) {
      converted_value += segments.segment(i).candidate(0).value;
    }
    EXPECT_EQ(converted_value, "アンケート控える");
    cost_bonus_2001 = segments.segment(0).candidate(0).cost;
  }

  // Cost of the first segment should be reduced by 1 for bonus 2001 compared to
  // 2000.
  EXPECT_EQ(cost_bonus_2000 - cost_bonus_2001, 1);
}

TEST(ImmutableConverterTest,
     NormalizeHistorySegmentsClearsInconsistentInnerSegmentBoundary) {
  auto data_and_converter = std::make_unique<MockDataAndImmutableConverter>();
  Segments segments;

  Segment* history_segment = segments.add_segment();
  history_segment->set_key("１２");
  history_segment->set_segment_type(Segment::HISTORY);
  Candidate* history_cand = history_segment->add_candidate();
  history_cand->key = "１２";
  history_cand->value = "１２";
  history_cand->content_key = "１２";
  history_cand->content_value = "１２";
  history_cand->inner_segment_boundary =
      converter::BuildInnerSegmentBoundary({{6, 6, 6, 6}}, "１２", "１２");
  ASSERT_FALSE(history_cand->inner_segment_boundary.empty());

  Segment* conversion_segment = segments.add_segment();
  conversion_segment->set_key("がつ");

  const ConversionRequest request =
      ConversionRequestBuilder()
          .SetRequestType(ConversionRequest::CONVERSION)
          .Build();
  EXPECT_TRUE(data_and_converter->GetConverter()->Convert(request.options(),
                                                          &segments));
  ASSERT_EQ(segments.history_segments_size(), 1);
  EXPECT_EQ(segments.history_segment(0).key(), "2");
  EXPECT_EQ(segments.history_segment(0).candidate(0).key, "12");
  EXPECT_EQ(segments.history_segment(0).candidate(0).value, "2");
  EXPECT_TRUE(
      segments.history_segment(0).candidate(0).inner_segment_boundary.empty());
}

namespace {

// The cost that ApplyPrefixSuffixPenalty adds to a particle and to a noun at
// the beginning of the conversion key "はい", typed after the history "かれ"
// whose POS is |history_rid|. Both nodes end before the key does, so that no
// suffix penalty is mixed in.
struct PrefixPenalties {
  int32_t particle = 0;
  int32_t noun = 0;
};

PrefixPenalties GetPrefixPenaltiesAfterHistory(
    MockDataAndImmutableConverter* fixture, uint16_t history_rid,
    const ConversionOptions& options) {
  const dictionary::PosMatcher& pos = fixture->GetPosMatcher();
  const uint16_t particle_id = pos.GetAcceptableParticleAtBeginOfSegmentId();
  const uint16_t noun_id = pos.GetGeneralNounId();
  const std::string history_key = "かれ";

  Lattice lattice;
  lattice.SetKey("かれはい");
  Node* history = lattice.NewNode();
  history->key = history_key;
  history->value = "彼";
  history->lid = history_rid;
  history->rid = history_rid;
  history->node_type = Node::HIS_NODE;
  lattice.Insert(0, history);

  Node* particle = lattice.NewNode();
  particle->key = "は";
  particle->value = "は";
  particle->lid = particle_id;
  particle->rid = particle_id;
  particle->node_type = Node::NOR_NODE;
  particle->attributes |= Node::STARTS_WITH_PARTICLE;
  lattice.Insert(history_key.size(), particle);

  Node* noun = lattice.NewNode();
  noun->key = "は";
  noun->value = "歯";
  noun->lid = noun_id;
  noun->rid = noun_id;
  noun->node_type = Node::NOR_NODE;
  lattice.Insert(history_key.size(), noun);

  fixture->GetConverterTestPeer().ApplyPrefixSuffixPenalty(options, "はい",
                                                           &lattice);
  return {particle->wcost, noun->wcost};
}

}  // namespace

TEST(ImmutableConverterTest, ParticleAfterNounHistoryGetsHalfPrefixPenalty) {
  auto fixture = std::make_unique<MockDataAndImmutableConverter>();
  const dictionary::PosMatcher& pos = fixture->GetPosMatcher();
  const uint16_t particle_id = pos.GetAcceptableParticleAtBeginOfSegmentId();
  ASSERT_TRUE(pos.IsContentNoun(pos.GetGeneralNounId()));
  ASSERT_FALSE(pos.IsContentNoun(particle_id));
  ASSERT_FALSE(pos.IsPronoun(particle_id));

  ConversionOptions conversion;
  conversion.request_type = RequestType::CONVERSION;

  // After a particle ("の" then "なまえ"), nothing changes.
  const PrefixPenalties full =
      GetPrefixPenaltiesAfterHistory(fixture.get(), particle_id, conversion);
  ASSERT_GT(full.particle, 1);

  // After a noun, only the particle gets the relief.
  const PrefixPenalties after_noun = GetPrefixPenaltiesAfterHistory(
      fixture.get(), pos.GetGeneralNounId(), conversion);
  EXPECT_EQ(after_noun.particle, full.particle / 2);
  EXPECT_EQ(after_noun.noun, full.noun);

  // A number is not a noun that a particle continues here.
  const PrefixPenalties after_number = GetPrefixPenaltiesAfterHistory(
      fixture.get(), pos.GetNumberId(), conversion);
  EXPECT_EQ(after_number.particle, full.particle);
}

TEST(ImmutableConverterTest, ParticleReliefIsOnlyForConversion) {
  auto fixture = std::make_unique<MockDataAndImmutableConverter>();
  const dictionary::PosMatcher& pos = fixture->GetPosMatcher();
  const uint16_t particle_id = pos.GetAcceptableParticleAtBeginOfSegmentId();
  const uint16_t noun_id = pos.GetGeneralNounId();

  ConversionOptions conversion;
  conversion.request_type = RequestType::CONVERSION;
  const PrefixPenalties full =
      GetPrefixPenaltiesAfterHistory(fixture.get(), particle_id, conversion);
  ASSERT_GT(full.particle, 1);

  for (const RequestType type :
       {RequestType::PREDICTION,
        RequestType::SUGGESTION}) {
    ConversionOptions options;
    options.request_type = type;
    const PrefixPenalties after_noun =
        GetPrefixPenaltiesAfterHistory(fixture.get(), noun_id, options);
    EXPECT_EQ(after_noun.particle, full.particle);
  }

  // The realtime conversion inside the predictor asks for CONVERSION.
  ConversionOptions realtime = conversion;
  realtime.used_in_predictor_realtime_conversion = true;
  const PrefixPenalties after_noun =
      GetPrefixPenaltiesAfterHistory(fixture.get(), noun_id, realtime);
  EXPECT_EQ(after_noun.particle, full.particle);
}

TEST(ImmutableConverterTest, FunctionalNiShikaPenalizesKanjiHijack) {
  auto fixture = std::make_unique<MockDataAndImmutableConverter>();
  const dictionary::PosMatcher& pos = fixture->GetPosMatcher();
  const uint16_t particle_id = pos.GetAcceptableParticleAtBeginOfSegmentId();
  const uint16_t number_id = pos.GetKanjiNumberId();
  ASSERT_TRUE(pos.IsFunctional(particle_id));
  ASSERT_TRUE(pos.IsKanjiNumber(number_id));

  Lattice lattice;
  lattice.SetKey("にしか");
  Node* numeral = lattice.NewNode();
  numeral->key = "に";
  numeral->value = "二";
  numeral->lid = number_id;
  numeral->rid = number_id;
  numeral->node_type = Node::NOR_NODE;
  numeral->wcost = 0;
  lattice.Insert(0, numeral);

  Node* ni = lattice.NewNode();
  ni->key = "に";
  ni->value = "に";
  ni->lid = particle_id;
  ni->rid = particle_id;
  ni->node_type = Node::NOR_NODE;
  lattice.Insert(0, ni);

  Node* shika = lattice.NewNode();
  shika->key = "しか";
  shika->value = "しか";
  shika->lid = particle_id;
  shika->rid = particle_id;
  shika->node_type = Node::NOR_NODE;
  lattice.Insert(std::string("に").size(), shika);

  fixture->GetConverterTestPeer().ApplyFunctionalKanaGuard("", &lattice);
  EXPECT_GT(numeral->wcost, 0);
}

TEST(ImmutableConverterTest, FunctionalNiShikaNeedsRealKanaPath) {
  auto fixture = std::make_unique<MockDataAndImmutableConverter>();
  const dictionary::PosMatcher& pos = fixture->GetPosMatcher();
  Lattice lattice;
  lattice.SetKey("にしか");
  Node* numeral = lattice.NewNode();
  numeral->key = "に";
  numeral->value = "二";
  numeral->lid = pos.GetKanjiNumberId();
  numeral->rid = pos.GetKanjiNumberId();
  numeral->node_type = Node::NOR_NODE;
  numeral->wcost = 0;
  lattice.Insert(0, numeral);
  // With no alternate functional path, the guard must not change numeric cost.
  fixture->GetConverterTestPeer().ApplyFunctionalKanaGuard("", &lattice);
  EXPECT_EQ(numeral->wcost, 0);
}

TEST(ImmutableConverterTest, FunctionalNiShikaDoesNotBiasLongNumericReading) {
  auto fixture = std::make_unique<MockDataAndImmutableConverter>();
  const dictionary::PosMatcher& pos = fixture->GetPosMatcher();
  const uint16_t particle_id = pos.GetAcceptableParticleAtBeginOfSegmentId();
  const uint16_t number_id = pos.GetKanjiNumberId();
  ASSERT_TRUE(pos.IsFunctional(particle_id));
  ASSERT_TRUE(pos.IsKanjiNumber(number_id));

  for (const absl::string_view key : {"にしかない", "にしかできない"}) {
    Lattice lattice;
    lattice.SetKey(std::string(key));
    Node* numeral = lattice.NewNode();
    numeral->key = "に";
    numeral->value = "二";
    numeral->lid = number_id;
    numeral->rid = number_id;
    numeral->node_type = Node::NOR_NODE;
    numeral->wcost = 0;
    lattice.Insert(0, numeral);

    Node* ni = lattice.NewNode();
    ni->key = "に";
    ni->value = "に";
    ni->lid = particle_id;
    ni->rid = particle_id;
    ni->node_type = Node::NOR_NODE;
    lattice.Insert(0, ni);
    Node* shika = lattice.NewNode();
    shika->key = "しか";
    shika->value = "しか";
    shika->lid = particle_id;
    shika->rid = particle_id;
    shika->node_type = Node::NOR_NODE;
    lattice.Insert(std::string("に").size(), shika);
    fixture->GetConverterTestPeer().ApplyFunctionalKanaGuard("", &lattice);
    EXPECT_EQ(numeral->wcost, 0) << std::string(key);
  }
}

TEST(ImmutableConverterTest, GrammarGuardsUseNodeReadingsAndInputBoundaries) {
  MockDataAndImmutableConverter fixture;
  const auto& pos = fixture.GetPosMatcher();
  const auto noun = pos.GetGeneralNounId();
  auto peer = fixture.GetConverterTestPeer();
  Lattice lattice;
  const auto add = [&](size_t start, std::string key, std::string value,
                       uint16_t id) {
    Node* node = lattice.NewNode();
    node->key = std::move(key);
    node->value = std::move(value);
    node->lid = node->rid = id;
    lattice.Insert(start, node);
    return node;
  };

  // The node's corrected reading can differ from the literal input.
  for (bool particle : {false, true}) {
    lattice.SetKey("しがおき");
    Node* split = add(0, "し", "子", noun);
    Node* fused = add(0, "しが", "子が", noun);
    add(0, "しが", "滋賀", pos.GetUniqueNounId());
    add(fused->end_pos, "えき", "駅", noun);
    if (particle) {
      // Duplicate paths must not multiply the penalty.
      add(split->end_pos, "が", "が", pos.GetFunctionalId());
      add(split->end_pos, "が", "が", pos.GetFunctionalId());
    }
    peer.ApplyPlaceSuffixGuard("", &lattice);
    EXPECT_EQ(split->wcost, particle ? 2600 : 0);
    EXPECT_EQ(fused->wcost, 2600);
  }

  for (const std::string tail :
       {"にはありません", "にはございません", "にはできない", "にはいかない",
        "にもかかわらず", "にはならない"}) {
    SCOPED_TRACE(tail);
    lattice.SetKey("にどく" + tail);
    const std::string history = "に";
    Node* before = add(0, "にとく", "二得", noun);
    add(0, "にとくに", "二特に", noun);
    Node* target = add(history.size(), "とく", "得", noun);
    add(history.size(), "とくに", "特に", noun);
    peer.ApplyAdverbialNiGuard(history, &lattice);
    EXPECT_EQ(before->wcost, 0);
    EXPECT_EQ(target->wcost, tail == "にはならない" ? 0 : 4500);
  }

  for (bool suffix : {false, true}) {
    lattice.SetKey("けんりず");
    Node* history = add(0, "けん", "県", noun);
    history->node_type = Node::HIS_NODE;
    Node* rate = add(history->end_pos, "りつ", "率", noun);
    if (suffix) add(history->end_pos, "りつ", "立", noun);
    peer.ApplyAdministrativeRitsuGuard(history->key, &lattice);
    EXPECT_EQ(rate->wcost, suffix ? 2200 : 0);
  }
}

namespace {

std::string ConversionValue(const Segments& segments) {
  std::string value;
  for (const Segment& segment : segments.conversion_segments()) {
    if (segment.candidates_size() > 0) {
      value += segment.candidate(0).value;
    }
  }
  return value;
}

Segments SegmentsForKey(absl::string_view key) {
  Segments segments;
  segments.add_segment()->set_key(key);
  return segments;
}

}  // namespace

TEST(ImmutableConverterTest, OnlySkipsAnUnambiguousKanaRespelling) {
  MockDataAndImmutableConverter fixture;
  using Purpose = SurfacePrefixConstraint::Purpose;
  using Outcome = SurfacePrefixOutcome;
  using Check = SurfacePrefixConstraint::SpellingCheck;
  const auto check = [&](std::string reading, std::string word,
                         std::string alternate, Purpose purpose,
                         Check policy = Check::kWord) {
    Lattice lattice;
    lattice.SetKey(reading);
    const auto insert = [&](std::string value) {
      Node* node = lattice.NewNode();
      node->key = reading;
      node->value = value;
      node->lid = node->rid =
          fixture.GetPosMatcher().GetContentWordWithConjugationId();
      lattice.Insert(0, node);
      node->prev = lattice.bos_node();
      return node;
    };
    lattice.eos_node()->prev = insert(word);
    insert(reading);
    if (!alternate.empty()) insert(alternate);
    SurfacePrefixConstraint constraint;
    constraint.purpose = purpose;
    constraint.prefix = reading.substr(0, 3);
    constraint.reviewed_value = word;
    constraint.spelling_check = policy;
    return fixture.GetConverterTestPeer().FixPathForSurfacePrefix(constraint, 0,
                                                                  &lattice);
  };
  EXPECT_EQ(check("あずけ", "預け", "", Purpose::kCheckSuggestion),
            Outcome::kKeepSpelling);
  EXPECT_EQ(check("あずけ", "預け", "", Purpose::kConvert), Outcome::kApplied);
  EXPECT_EQ(check("あずけ", "預け", "", Purpose::kCheckSuggestion,
                  Check::kWholeReading),
            Outcome::kApplied);
  EXPECT_EQ(
      check("あずけ", "預け", "", Purpose::kCheckSuggestion, Check::kBoth),
      Outcome::kKeepSpelling);
  EXPECT_EQ(check("うたっ", "歌っ", "謳っ", Purpose::kCheckSuggestion),
            Outcome::kApplied);
}

TEST(ImmutableConverterTest,
     KeepsWholeDictionaryExpressionAgainstCostlierSplit) {
  MockDataAndImmutableConverter fixture;
  const auto& pos = fixture.GetPosMatcher();
  const auto noun = pos.GetGeneralNounId();
  const auto verb = pos.GetContentWordWithConjugationId();
  const auto particle = pos.GetFunctionalId();
  using Purpose = SurfacePrefixConstraint::Purpose;
  using Outcome = SurfacePrefixOutcome;
  struct Part {
    std::string key;
    std::string value;
    uint16_t id;
  };
  enum Case {
    kPlain,
    kHistory,
    kManual,
    kOtherText,
    kName,
    kNumber,
    kUser,
    kExpanded,
    kTie,
    kCheaper,
    kBoth,
    kWord,
    kStrongSplit
  };
  const auto check = [&](std::string value, const std::vector<Part>& parts,
                         Case test = kPlain) {
    std::string reading;
    for (const auto& part : parts) reading += part.key;
    const std::string history = test == kHistory ? "いま" : "";
    Lattice lattice;
    lattice.SetKey(history + reading);
    const auto insert = [&](Node* left, const Part& part) {
      Node* node = lattice.NewNode();
      node->key = part.key;
      node->value = part.value;
      node->lid = node->rid = part.id;
      lattice.Insert(left->end_pos, node);
      node->prev = left;
      return node;
    };
    Node* left = lattice.bos_node();
    if (!history.empty()) {
      left = insert(left, {history, "今", noun});
      left->node_type = Node::HIS_NODE;
    }
    Node* word = insert(left, {reading, value, noun});
    if (test == kName) word->rid = pos.GetUniqueNounId();
    if (test == kNumber) word->lid = pos.GetKanjiNumberId();
    if (test == kUser) word->attributes |= Node::USER_DICTIONARY;
    left->next = word;
    word->next = lattice.eos_node();
    word->next->prev = word;

    int cost = left->cost;
    for (const auto& part : parts) {
      cost += fixture.Transition(left->rid, part.id);
      left = insert(left, part);
    }
    if (test == kExpanded) left->attributes |= Node::KEY_EXPANDED;
    cost += fixture.Transition(left->rid, 0);
    lattice.eos_node()->cost = cost + (test == kTie       ? 0
                                       : test == kCheaper ? 1
                                                          : -1);
    SurfacePrefixConstraint constraint;
    constraint.purpose =
        test == kManual ? Purpose::kConvert : Purpose::kCheckSuggestion;
    using Check = SurfacePrefixConstraint::SpellingCheck;
    if (test == kBoth) constraint.spelling_check = Check::kBoth;
    if (test == kWord || test == kStrongSplit)
      constraint.spelling_check = Check::kWord;
    if (test == kStrongSplit) constraint.strong_split_evidence = true;
    for (const auto& part : parts) {
      constraint.prefix += part.value;
      if (!value.starts_with(constraint.prefix)) break;
    }
    constraint.reviewed_value = test == kOtherText ? "波にのる" : value;
    return fixture.GetConverterTestPeer().FixPathForSurfacePrefix(
        constraint, history.size(), &lattice);
  };

  const std::vector<Part> phrase = {
      {"なみ", "並", noun}, {"に", "に", particle}, {"のる", "乗る", verb}};
  for (Case test : {kPlain, kHistory, kManual, kOtherText, kName, kNumber,
                    kUser, kExpanded, kTie, kCheaper}) {
    SCOPED_TRACE(test);
    EXPECT_EQ(check("波に乗る", phrase, test),
              test == kPlain || test == kHistory ? Outcome::kKeptWord
                                                 : Outcome::kApplied);
  }
  auto content = phrase;
  content[1].id = noun;
  EXPECT_EQ(check("波に乗る", content), Outcome::kApplied);
  EXPECT_EQ(
      check("眼の前",
            {{"め", "目", noun}, {"の", "の", particle}, {"まえ", "前", noun}}),
      Outcome::kApplied);
  EXPECT_EQ(check("寝落ち電話",
                  {{"ねおち", "寝落ち", noun}, {"つうわ", "通話", noun}}),
            Outcome::kApplied);
  // Only the middle or final word changes between kana and kanji.
  const std::vector<Part> ending = {
      {"み", "身", noun}, {"に", "に", particle}, {"しみる", "染みる", verb}};
  EXPECT_EQ(check("身にしみる", ending), Outcome::kApplied);
  EXPECT_EQ(check("身に沁みる", ending), Outcome::kKeptWord);
  std::vector<Part> middle = {{"くさい", "臭い", verb}, {"もの", "もの", noun},
                              {"に", "に", particle},   {"ふた", "蓋", noun},
                              {"を", "を", particle},   {"する", "する", verb}};
  EXPECT_EQ(check("臭い物に蓋をする", middle), Outcome::kApplied);
  middle[3].value = "ふた";
  EXPECT_EQ(check("臭い物に蓋をする", middle), Outcome::kKeptWord);
  auto initial = phrase;
  initial.front().value = "なみ";
  EXPECT_EQ(check("波に乗る", initial), Outcome::kKeptWord);
  // A speculative lookup must not preempt the actual proposal's margin.
  const std::vector<Part> tree = {
      {"き", "木", noun}, {"に", "に", particle}, {"なる", "なる", verb}};
  EXPECT_EQ(check("気になる", tree, kBoth), Outcome::kKeptWord);
  EXPECT_EQ(check("気になる", tree, kWord), Outcome::kApplied);
  EXPECT_EQ(
      check(
          "気に入る",
          {{"き", "木", noun}, {"に", "に", particle}, {"いる", "いる", verb}},
          kWord),
      Outcome::kApplied);
  const std::vector<Part> event = {{"かいさい", "開催", noun},
                                   {"を", "を", particle},
                                   {"さけぶ", "叫ぶ", verb}};
  EXPECT_EQ(check("快哉を叫ぶ", event, kWord), Outcome::kKeptWord);
  EXPECT_EQ(check("快哉を叫ぶ", event, kStrongSplit), Outcome::kApplied);
  const std::vector<Part> compound = {{"かんかん", "カンカン", noun},
                                      {"がくがく", "ガクガク", noun}};
  EXPECT_EQ(check("侃々諤々", compound, kWord), Outcome::kKeptWord);
  EXPECT_EQ(check("侃々諤々", compound, kStrongSplit), Outcome::kApplied);
  EXPECT_EQ(check("意馬心猿", {{"い", "い", verb},
                               {"ば", "場", noun},
                               {"しんえん", "深淵", noun}}),
            Outcome::kKeptWord);
  // Even a single original kanji at a different position allows
  // reconsideration.
  EXPECT_EQ(check("意馬心猿", {{"い", "い", verb},
                               {"ば", "ば", particle},
                               {"しん", "しん", noun},
                               {"えん", "猿", noun}}),
            Outcome::kApplied);
}

TEST(ImmutableConverterTest, KeepsConjugatedWordAgainstCostlierKatakanaSplit) {
  MockDataAndImmutableConverter fixture;
  const auto& pos = fixture.GetPosMatcher();
  const auto verb = pos.GetContentWordWithConjugationId();
  const auto noun = pos.GetGeneralNounId();
  using Purpose = SurfacePrefixConstraint::Purpose;
  enum Case {
    kStandalone,
    kParticle,
    kContent,
    kManual,
    kContext,
    kLong,
    kReplay,
    kDifferentSource,
    kCompeting,
    kUser,
    kExpanded,
    kInflection,
    kSameEnding,
    kTie,
    kCheaper
  };
  for (Case test : {kStandalone, kParticle, kContent, kManual, kContext, kLong,
                    kReplay, kDifferentSource, kCompeting, kUser, kExpanded,
                    kInflection, kSameEnding, kTie, kCheaper}) {
    SCOPED_TRACE(test);
    Lattice lattice;
    const std::string tail = test == kParticle  ? "まで"
                             : test == kContent ? "ひと"
                                                : "";
    lattice.SetKey("ひがくれる" + tail);
    const auto insert = [&](Node* left, std::string key, std::string value,
                            uint16_t id) {
      Node* node = lattice.NewNode();
      node->key = key;
      node->value = value;
      node->lid = node->rid = id;
      lattice.Insert(left->end_pos, node);
      node->prev = left;
      return node;
    };
    Node* bos = lattice.bos_node();
    Node* eos = lattice.eos_node();
    Node* word = insert(bos, "ひがくれる", "日が暮れる", verb);
    bos->next = word;
    Node* last = word;
    if (!tail.empty()) {
      last = insert(word, tail, tail,
                    test == kParticle ? pos.GetFunctionalId() : noun);
      word->next = last;
    }
    last->next = eos;
    eos->prev = last;
    if (test == kCompeting) insert(bos, word->key, "日が昏れる", verb);
    Node* head = insert(bos, "ひが", "ヒガ", noun);
    Node* second =
        insert(head, "くれる", test == kSameEnding ? "暮れる" : "昏れる",
               test == kInflection ? noun : verb);
    if (test == kUser) head->attributes |= Node::USER_DICTIONARY;
    if (test == kExpanded) second->attributes |= Node::KEY_EXPANDED;
    // Balance the two paths including the connection into each word.
    // Both end with the same outgoing cost for the tie and cheaper cases.
    word->wcost = fixture.Transition(0, noun) + fixture.Transition(noun, verb);
    head->wcost = fixture.Transition(0, verb);
    second->wcost = test == kTie ? 0 : test == kCheaper ? -1 : 5000;
    eos->cost = fixture.Transition(0, verb) + word->wcost +
                fixture.Transition(verb, word->next->lid);
    if (last != word) eos->cost += fixture.Transition(last->rid, 0);
    SurfacePrefixConstraint constraint;
    constraint.purpose =
        test == kManual ? Purpose::kConvert : Purpose::kCheckSuggestion;
    constraint.keep_kanji_words = test != kLong;
    constraint.initial_standalone = test != kContext;
    constraint.prefix = test == kReplay ? "ヒガ昏れる" : "ヒ";
    constraint.reviewed_value =
        test == kDifferentSource ? "日がくれる" : word->value + tail;
    const bool keep = test == kStandalone || test == kParticle;
    EXPECT_EQ(fixture.GetConverterTestPeer().FixPathForSurfacePrefix(
                  constraint, 0, &lattice),
              keep ? SurfacePrefixOutcome::kKeptWord
                   : SurfacePrefixOutcome::kApplied);
  }
}

TEST(ImmutableConverterTest, KeepsUniqueSpellingOnlyDuringSuggestionCheck) {
  MockDataAndImmutableConverter data_and_converter;
  ImmutableConverter* converter = data_and_converter.GetConverter();
  const ConversionRequest request =
      ConversionRequestBuilder()
          .SetOptions({.request_type = ConversionRequest::CONVERSION})
          .Build();
  using Purpose = SurfacePrefixConstraint::Purpose;
  const auto kept = [&](absl::string_view key, absl::string_view value,
                        absl::string_view prefix,
                        Purpose purpose = Purpose::kCheckSuggestion) {
    SurfacePrefixConstraint constraint;
    constraint.prefix = prefix;
    constraint.purpose = purpose;
    constraint.reviewed_value = value;
    Segments segments = SegmentsForKey(key);
    SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
    EXPECT_TRUE(converter->ConvertWithSurfacePrefix(
        request.options(), constraint, &segments, &outcome));
    return outcome == SurfacePrefixOutcome::kKeptWord;
  };
  EXPECT_TRUE(kept("かがく", "歌学", "科"));
  EXPECT_FALSE(kept("かがく", "歌学", "科", Purpose::kConvert));
  EXPECT_FALSE(kept("かがく", "科学", "歌"));
  EXPECT_FALSE(kept("かがく", "歌学", "歌"));
  EXPECT_FALSE(kept("きょう", "今日", "京"));
  EXPECT_TRUE(kept("うらみごと", "恨み言", "恨みご"));
  EXPECT_FALSE(kept("うらみごと", "恨み言", "恨み事"));
  EXPECT_FALSE(kept("うらみごと", "恨み言", "裏"));
}

TEST(ImmutableConverterTest, SurfacePrefixNumberAfterCompetingPaths) {
  MockDataAndImmutableConverter fixture;
  const auto& pos = fixture.GetPosMatcher();
  enum Case { kMixedLength, kTied, kCheaperLater, kForced, kMixedNumber };
  const auto check_path = [&](Case test, bool with_history) {
    SCOPED_TRACE(with_history);
    SCOPED_TRACE(test);
    Lattice lattice;
    const std::string history = with_history ? "まえ" : "";
    lattice.SetKey(history + "えーびーさんじゅういっこを");
    const auto add = [&](Node* prev, std::string key, std::string value,
                         uint16_t id) {
      Node* node = lattice.NewNode();
      node->key = std::move(key);
      node->value = std::move(value);
      node->lid = node->rid = id;
      lattice.Insert(prev->end_pos, node);
      node->prev = prev;
      return node;
    };
    Node* start = lattice.bos_node();
    if (with_history) {
      start = add(start, history, "前", pos.GetGeneralNounId());
      start->cost = 1;
      add(lattice.bos_node(), history, "まえ", pos.GetGeneralNounId());
    }
    Node* wrong = add(start, "えーびー", "Ｘ", pos.GetGeneralNounId());
    if (test == kMixedLength) {
      // Only the later predecessors are ready to match the number.
      add(start, "えーびー", "Ａ", pos.GetGeneralNounId());
    }
    Node* first = add(start, "えーびー", "ＡＢ", pos.GetGeneralNounId());
    Node* second = add(start, "えーびー", "AB", pos.GetGeneralNounId());
    if (test == kCheaperLater) {
      // The second spelling can use the cheaper history node.
      if (with_history) {
        first->constrained_prev = start;
      } else {
        first->wcost = 1;
      }
    }
    Node* tens = add(first, "さんじゅう", "三十", pos.GetKanjiNumberId());
    Node* units = add(tens, "いっこ", "一個", pos.GetKanjiNumberId());
    Node* tail = add(units, "を", "を", pos.GetGeneralNounId());
    lattice.eos_node()->prev = tail;

    SurfacePrefixConstraint constraint;
    constraint.prefix = "AB３１個";
    const auto fix = [&] {
      return fixture.GetConverterTestPeer().FixPathForSurfacePrefix(
          constraint, history.size(), &lattice);
    };
    // Viterbi reached this predecessor, but the prefix search did not.
    tens->constrained_prev = wrong;
    EXPECT_EQ(fix(), SurfacePrefixOutcome::kNoPath);
    tens->constrained_prev = test == kForced ? second : nullptr;
    if (test != kForced) {
      // The two number nodes share a left ID. Only pending 三十 can
      // match 31個, even when 四十 has the lower incoming path cost.
      const bool mixed = test == kMixedNumber;
      add(first, "さんじゅう", mixed ? "四十" : "三十", pos.GetKanjiNumberId());
      if (mixed) tens->wcost = 1;
    }
    ASSERT_EQ(fix(), SurfacePrefixOutcome::kApplied);
    EXPECT_EQ(tens->constrained_prev,
              test == kCheaperLater || test == kForced ? second : first);
    EXPECT_EQ(units->constrained_prev, tens);
    EXPECT_EQ(tail->constrained_prev, nullptr);
  };
  for (const Case test :
       {kMixedLength, kTied, kCheaperLater, kForced, kMixedNumber}) {
    check_path(test, false);
    check_path(test, true);
  }
}

TEST(ImmutableConverterTest, PreferIntervalNumbersOnlyForBareDecades) {
  MockDataAndImmutableConverter fixture;
  const auto& pos = fixture.GetPosMatcher();
  enum Case {
    kSplit,
    kWhole,
    kNoun,
    kNounOnly,
    kDigits,
    kVerb,
    kTimeOfAction,
    kOtherParticle,
    kUser,
    kAlias,
    kDifferentDigit,
    kHistory,
    kName,
    kExpanded
  };
  for (const Case test : {kSplit, kWhole, kNoun, kNounOnly, kDigits, kVerb,
                          kTimeOfAction, kOtherParticle, kUser, kAlias,
                          kDifferentDigit, kHistory, kName, kExpanded}) {
    SCOPED_TRACE(test);
    const std::string head = test == kDigits ? "2" : "に";
    const std::string particle = test == kOtherParticle ? "は" : "も";
    const std::string phase = test == kVerb ? "かさねる" : "こうはん";
    Lattice lattice;
    lattice.SetKey(head + "じゅう" + particle + phase +
                   (test == kTimeOfAction ? "にでる" : ""));
    Node* last = lattice.bos_node();
    const auto append = [&](std::string key, std::string value, uint16_t id) {
      Node* n = lattice.NewNode();
      n->key = key;
      n->value = value;
      n->lid = n->rid = id;
      lattice.Insert(last->end_pos, n);
      last->next = n;
      n->prev = last;
      last = n;
    };
    if (test == kNoun || test == kNounOnly) {
      append(head + "じゅう", "二重", pos.GetGeneralNounId());
      if (test == kNoun) {
        Node* alternative = lattice.NewNode();
        alternative->key = last->key;
        alternative->value = last->value;
        alternative->lid = pos.GetKanjiNumberId();
        alternative->rid = pos.GetCounterSuffixWordId();
        lattice.Insert(0, alternative);
      }
    } else if (test == kWhole) {
      append(head + "じゅう", "二重", pos.GetCounterSuffixWordId());
      last->lid = pos.GetKanjiNumberId();
    } else {
      append(head, "2", pos.GetNumberId());
      append("じゅう", "重", pos.GetCounterSuffixWordId());
    }
    if (test == kExpanded) last->attributes |= Node::KEY_EXPANDED;
    append(particle, particle, pos.GetAcceptableParticleAtBeginOfSegmentId());
    append(phase, test == kVerb ? "重ねる" : "後半",
           test == kName ? pos.GetFirstNameId() : pos.GetGeneralNounId());
    if (test == kUser) last->attributes |= Node::USER_DICTIONARY;
    if (test == kTimeOfAction) {
      append("に", "に", pos.GetAcceptableParticleAtBeginOfSegmentId());
      append("でる", "出る", pos.GetContentWordWithConjugationId());
    }
    last->next = lattice.eos_node();
    Node* number = lattice.NewNode();
    number->key = head + "じゅう";
    number->value = test == kDifferentDigit ? "四十" : "二十";
    number->lid = number->rid = pos.GetKanjiNumberId();
    number->wcost = 3000;
    lattice.Insert(0, number);
    number->prev = lattice.bos_node();
    if (test == kAlias) {
      Node* alias = lattice.NewNode();
      alias->key = number->key;
      alias->value = "登録語";
      alias->attributes = Node::USER_DICTIONARY;
      lattice.Insert(0, alias);
    }
    const bool expected = test == kSplit || test == kWhole || test == kNoun;
    EXPECT_EQ(fixture.GetConverterTestPeer().PreferIntervalNumbers(
                  test == kHistory ? head.size() : 0, &lattice),
              expected);
    EXPECT_EQ(number->wcost < 3000, expected);
  }
}

TEST(ImmutableConverterTest, OnlyAutomaticReviewKeepsAnIntervalNumber) {
  MockDataAndImmutableConverter fixture;
  const auto& pos = fixture.GetPosMatcher();
  using Purpose = SurfacePrefixConstraint::Purpose;
  for (const auto purpose : {Purpose::kCheckSuggestion, Purpose::kConvert}) {
    Lattice lattice;
    lattice.SetKey("ごじゅうもぜんはん");
    auto insert = [&](size_t start, std::string key, std::string value,
                      uint16_t id) {
      Node* n = lattice.NewNode();
      n->key = key;
      n->value = value;
      n->lid = n->rid = id;
      lattice.Insert(start, n);
      return n;
    };
    Node* number = insert(0, "ごじゅう", "五十", pos.GetKanjiNumberId());
    Node* counter = insert(0, "ごじゅう", "五重", pos.GetKanjiNumberId());
    counter->rid = pos.GetCounterSuffixWordId();
    counter->wcost = 8000;
    counter->prev = lattice.bos_node();
    Node* particle = insert(number->end_pos, "も", "も",
                            pos.GetAcceptableParticleAtBeginOfSegmentId());
    Node* phase =
        insert(particle->end_pos, "ぜんはん", "前半", pos.GetGeneralNounId());
    Node* last = lattice.bos_node();
    for (Node* n : {number, particle, phase, lattice.eos_node()}) {
      last->next = n;
      n->prev = last;
      last = n;
    }
    SurfacePrefixConstraint constraint;
    constraint.purpose = purpose;
    constraint.prefix = "五重";
    constraint.reviewed_value = "五十も前半";
    EXPECT_EQ(fixture.GetConverterTestPeer().FixPathForSurfacePrefix(
                  constraint, 0, &lattice),
              purpose == Purpose::kCheckSuggestion
                  ? SurfacePrefixOutcome::kKeptWord
                  : SurfacePrefixOutcome::kApplied);
  }
}

TEST(ImmutableConverterTest, ReviewOfCountedNumberRequiresWholeWordEvidence) {
  MockDataAndImmutableConverter fixture;
  const auto& pos = fixture.GetPosMatcher();
  enum Case {
    kWhole,
    kSplit,
    kManual,
    kUnattested,
    kCompetingWord,
    kArabicWord,
    kOtherTail,
    kUser,
    kSpelling,
    kJoinedParticle,
    kContentWord,
    kLongCompound,
    kUserParticle
  };
  for (const auto test :
       {kWhole, kSplit, kManual, kUnattested, kCompetingWord, kArabicWord,
        kOtherTail, kUser, kSpelling, kJoinedParticle, kContentWord,
        kLongCompound, kUserParticle}) {
    SCOPED_TRACE(test);
    Lattice lattice;
    const bool joined = test == kJoinedParticle || test == kContentWord ||
                        test == kLongCompound || test == kUserParticle;
    lattice.SetKey(joined ? "にじゅうこの" : "にじゅうこ");
    const auto insert = [&](Node* prev, std::string key, std::string value,
                            uint16_t id) {
      Node* n = lattice.NewNode();
      n->key = key;
      n->value = value;
      n->lid = n->rid = id;
      lattice.Insert(prev->end_pos, n);
      n->prev = prev;
      return n;
    };
    Node* bos = lattice.bos_node();
    const auto digit = pos.GetKanjiNumberId();
    const auto counter = pos.GetCounterSuffixWordId();
    Node* number = insert(bos, "にじゅう", "二十", digit);
    Node* unit = insert(number, "こ", "個", counter);
    bos->next = number;
    number->next = unit;
    Node* last = unit;
    if (joined) {
      last = insert(unit, "の", "の",
                    test == kContentWord
                        ? pos.GetGeneralNounId()
                        : pos.GetAcceptableParticleAtBeginOfSegmentId());
      if (test == kUserParticle) last->attributes |= Node::USER_DICTIONARY;
      unit->next = last;
    }
    last->next = lattice.eos_node();
    lattice.eos_node()->prev = last;
    if (test != kUnattested) {
      auto* quantity = insert(bos, "にじゅうこ", "二十個", digit);
      quantity->rid = counter;
      if (test == kUser) quantity->attributes |= Node::USER_DICTIONARY;
    }
    Node* alt;
    if (test == kArabicWord) {
      alt = insert(insert(bos, "に", "2", pos.GetNumberId()), "じゅう", "重",
                   counter);
    } else if (test == kSplit) {
      alt = insert(insert(bos, "に", "二", digit), "じゅう", "重", counter);
    } else {
      alt = insert(bos, "にじゅう", "二重", digit);
      alt->rid = counter;
    }
    alt->wcost = 8000;
    insert(alt, joined ? "この" : "こ", joined ? "この" : "子",
           pos.GetGeneralNounId())
        ->wcost = -5000;
    if (test == kLongCompound)
      insert(bos, "にじゅうこの", "二重湖の", pos.GetGeneralNounId())->wcost =
          20000;
    if (test == kCompetingWord)
      insert(bos, "にじゅうこ", "二重子", pos.GetGeneralNounId())->wcost =
          20000;
    if (test == kArabicWord || test == kOtherTail)
      insert(bos, "にじゅうこ", test == kArabicWord ? "2重子" : "二重湖",
             pos.GetGeneralNounId())
          ->wcost = 20000;
    SurfacePrefixConstraint constraint;
    using Purpose = SurfacePrefixConstraint::Purpose;
    constraint.purpose =
        test == kManual ? Purpose::kConvert : Purpose::kCheckSuggestion;
    constraint.prefix = test == kSpelling     ? "20"
                        : test == kArabicWord ? "2重"
                                              : "二重";
    constraint.reviewed_value = joined ? "二十個の" : "二十個";
    EXPECT_EQ(fixture.GetConverterTestPeer().FixPathForSurfacePrefix(
                  constraint, 0, &lattice),
              test == kWhole || test == kSplit || test == kJoinedParticle
                  ? SurfacePrefixOutcome::kKeptWord
                  : SurfacePrefixOutcome::kApplied);
  }
}

TEST(ImmutableConverterTest, ParallelCompoundRequiresIndependentEvidence) {
  MockDataAndImmutableConverter fixture;
  const auto& pos = fixture.GetPosMatcher();
  enum Case {
    kMatch,
    kWrongReading,
    kNoHint,
    kRegistered,
    kName,
    kUser,
    kHistory,
    kThirdQuote,
    kAmbiguous,
    kWrongClass,
    kNewSentence,
    kOpen
  };
  for (const Case test :
       {kMatch, kWrongReading, kNoHint, kRegistered, kName, kUser, kHistory,
        kThirdQuote, kAmbiguous, kWrongClass, kNewSentence, kOpen}) {
    SCOPED_TRACE(test);
    Lattice lattice;
    const std::string target =
        test == kWrongReading ? "ふゆびらき" : "ふゆばれ";
    const std::string tail = test == kOpen         ? ""
                             : test == kThirdQuote ? "』『そら』"
                                                   : "』";
    const std::string separator = test == kNewSentence ? "。" : "、";
    lattice.SetKey("『あきばれ』" + separator + "まふゆ『" + target + tail);
    Node* last = lattice.bos_node();
    const auto insert = [&](size_t start, std::string key, std::string value) {
      auto* node = lattice.NewNode();
      node->key = key;
      node->value = value;
      node->lid = node->rid = pos.GetGeneralNounId();
      node->wcost = 3000;
      lattice.Insert(start, node);
      return node;
    };
    const auto append = [&](std::string key, std::string value) {
      last->next = insert(last->end_pos, key, value);
      last = last->next;
    };
    append("『", "『");
    insert(last->end_pos, "あき", "秋");
    append("あきばれ", "秋晴れ");
    append("』", "』");
    const size_t history = test == kHistory ? last->end_pos : 0;
    append(separator, separator);
    append("まふゆ", test == kNoHint      ? "真夏"
                     : test == kAmbiguous ? "冬雪"
                                          : "真冬");
    if (test == kUser) last->attributes |= Node::USER_DICTIONARY;
    if (test == kName) last->lid = last->rid = pos.GetFirstNameId();
    append("『", "『");
    const auto start = last->end_pos;
    auto* head = insert(start, "ふゆ", "冬");
    if (test == kWrongClass) head->lid = head->rid = pos.GetNumberId();
    if (test == kRegistered) insert(start, target, "冬ばれ");
    if (test == kAmbiguous) insert(start, "ふゆ", "雪");
    append("ふゆ", "ふゆ");
    append(target.substr(std::string("ふゆ").size()), "ばれ");
    if (test != kOpen) append("』", "』");
    if (test == kThirdQuote) {
      append("『", "『");
      append("そら", "空");
      append("』", "』");
    }
    last->next = lattice.eos_node();
    const size_t before = lattice.begin_nodes(start).size();
    EXPECT_EQ(
        fixture.GetConverterTestPeer().AddParallelCompound(history, &lattice),
        test == kMatch);
    EXPECT_EQ(lattice.begin_nodes(start).size(), before + (test == kMatch));
    for (const auto* node : lattice.begin_nodes(start)) {
      if (node->key == target && test == kMatch)
        EXPECT_EQ(node->value, "冬晴れ");
    }
  }
}

TEST(ImmutableConverterTest, ConvertsWithSurfacePrefix) {
  MockDataAndImmutableConverter data_and_converter;
  ImmutableConverter* converter = data_and_converter.GetConverter();
  const ConversionRequest request =
      ConversionRequestBuilder()
          .SetOptions({.request_type = ConversionRequest::CONVERSION,
                       .max_conversion_candidates_size = 20})
          .Build();
  constexpr absl::string_view kKey = "きょう";
  Segments plain = SegmentsForKey(kKey);
  ASSERT_TRUE(converter->Convert(request.options(), &plain));
  const std::string top = ConversionValue(plain);
  ASSERT_FALSE(top.empty());

  // A candidate starting otherwise than the first.
  std::string other;
  const Segment& first = plain.conversion_segment(0);
  for (size_t i = 1; i < first.candidates_size() && other.empty(); ++i) {
    const std::string head(Util::Utf8SubString(first.candidate(i).value, 0, 1));
    if (head != Util::Utf8SubString(top, 0, 1)) {
      other = head;
    }
  }
  ASSERT_FALSE(other.empty());

  SurfacePrefixConstraint constraint;
  constraint.prefix = other;
  SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
  Segments fixed = SegmentsForKey(kKey);
  ASSERT_TRUE(converter->ConvertWithSurfacePrefix(request.options(), constraint,
                                                  &fixed, &outcome));
  EXPECT_EQ(outcome, SurfacePrefixOutcome::kApplied);
  EXPECT_TRUE(ConversionValue(fixed).starts_with(other)) << ConversionValue(fixed);

  // The prefix of Mozc's own path: the same conversion.
  constraint.prefix = std::string(Util::Utf8SubString(top, 0, 1));
  Segments same = SegmentsForKey(kKey);
  ASSERT_TRUE(converter->ConvertWithSurfacePrefix(request.options(), constraint,
                                                  &same, &outcome));
  EXPECT_EQ(outcome, SurfacePrefixOutcome::kApplied);
  EXPECT_EQ(ConversionValue(same), top);
}

TEST(ImmutableConverterTest, ConvertsAsWithoutPrefixWhenNoPathHasIt) {
  MockDataAndImmutableConverter data_and_converter;
  ImmutableConverter* converter = data_and_converter.GetConverter();
  const ConversionRequest request =
      ConversionRequestBuilder()
          .SetOptions({.request_type = ConversionRequest::CONVERSION})
          .Build();
  Segments plain = SegmentsForKey("きょう");
  ASSERT_TRUE(converter->Convert(request.options(), &plain));

  SurfacePrefixConstraint constraint;
  constraint.prefix = "＠";
  SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
  Segments segments = SegmentsForKey("きょう");
  ASSERT_TRUE(converter->ConvertWithSurfacePrefix(request.options(), constraint,
                                                  &segments, &outcome));
  EXPECT_EQ(outcome, SurfacePrefixOutcome::kNoPath);
  EXPECT_EQ(ConversionValue(segments), ConversionValue(plain));
}

TEST(ImmutableConverterTest, LeavesSegmentsTheUserFixedUnconstrained) {
  MockDataAndImmutableConverter data_and_converter;
  ImmutableConverter* converter = data_and_converter.GetConverter();
  const ConversionRequest request =
      ConversionRequestBuilder()
          .SetOptions({.request_type = ConversionRequest::CONVERSION})
          .Build();
  auto make = [] {
    Segments segments;
    Segment* a = segments.add_segment();
    a->set_key("きょう");
    a->set_segment_type(Segment::FIXED_BOUNDARY);
    Segment* b = segments.add_segment();
    b->set_key("は");
    b->set_segment_type(Segment::FIXED_BOUNDARY);
    return segments;
  };
  Segments plain = make();
  ASSERT_TRUE(converter->Convert(request.options(), &plain));

  SurfacePrefixConstraint constraint;
  constraint.prefix = "＠";
  SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
  Segments segments = make();
  ASSERT_TRUE(converter->ConvertWithSurfacePrefix(request.options(), constraint,
                                                  &segments, &outcome));
  EXPECT_EQ(outcome, SurfacePrefixOutcome::kUnsupported);
  EXPECT_EQ(ConversionValue(segments), ConversionValue(plain));
}

}  // namespace mozc
