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

#include "rewriter/collocation_rewriter.h"

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "base/container/tuple.h"
#include "converter/attribute.h"
#include "converter/candidate.h"
#include "converter/segments.h"
#include "data_manager/testing/mock_data_manager.h"
#include "dictionary/dictionary_interface.h"
#include "dictionary/dictionary_token.h"
#include "dictionary/pos_group.h"
#include "dictionary/pos_matcher.h"
#include "request/conversion_request.h"
#include "rewriter/user_segment_history_rewriter.h"
#include "storage/existence_filter.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc {
namespace {

using ::mozc::dictionary::PosMatcher;

// TODO(team): Introduce dependency injection for checking collocation entries
// instead of using actual bloom filter, which have false positives.
class CollocationRewriterTest : public testing::TestWithTempUserProfile {
 protected:
  // Helper data structures to define test cases.
  // Used to generate converter::Candidate.
  struct CandidateData {
    const absl::string_view key;
    const absl::string_view content_key;
    const absl::string_view value;
    const absl::string_view content_value;
    const int32_t cost;
    const uint16_t lid;
    const uint16_t rid;
  };

  // Used to generate Segment.
  struct SegmentData {
    const absl::string_view key;
    const absl::Span<const CandidateData> candidates;
  };

  // Used to generate Segments.
  using SegmentsData = absl::Span<const SegmentData>;

  CollocationRewriterTest()
      : pos_matcher_(data_manager_.GetPosMatcherData()),
        collocation_rewriter_(apply_from_tuples(
            CollocationRewriter::Create, dictionary_, pos_matcher_,
            data_manager_.GetCollocationData())) {}

  // Makes a segment from SegmentData.
  static void MakeSegment(const SegmentData& data, Segment* segment) {
    segment->set_key(data.key);
    for (size_t i = 0; i < data.candidates.size(); ++i) {
      converter::Candidate* cand = segment->add_candidate();
      const CandidateData& cand_data = data.candidates[i];
      cand->key = cand_data.key;
      cand->content_key = cand_data.content_key;
      cand->value = cand_data.value;
      cand->content_value = cand_data.content_value;
      cand->cost = cand_data.cost;
      cand->lid = cand_data.lid;
      cand->rid = cand_data.rid;
    }
  }

  // Makes a segments from SegmentsData.
  static void MakeSegments(const SegmentsData& data, Segments* segments) {
    segments->Clear();
    for (const SegmentData& seg_data : data) {
      MakeSegment(seg_data, segments->add_segment());
    }
  }

  bool Rewrite(Segments* segments,
               const ConversionRequest& request = ConversionRequest()) const {
    return collocation_rewriter_->Rewrite(request, segments);
  }

  Segments CatPhrase(bool split) const {
    const uint16_t id = pos_matcher_.GetUnknownId();
    Segments segments;
    if (split) {
      // Only the original first candidate treats を as a separate suffix.
      const CandidateData left[] = {
          {"ねこを", "ねこ", "ネコを", "ネコ", 0, id, id},
          {"ねこを", "ねこを", "猫を", "猫を", 100, id, id},
      };
      const CandidateData right[] = {
          {"かいたい", "かいたい", "飼いたい", "飼いたい", 0, id, id},
          {"かいたい", "かいたい", "買いたい", "買いたい", 100, id, id},
      };
      MakeSegment({"ねこを", left}, segments.add_segment());
      MakeSegment({"かいたい", right}, segments.add_segment());
    } else {
      constexpr absl::string_view key = "ねこをかいたい";
      const CandidateData whole[] = {
          {key, key, "ネコを買いたい", "ネコを買いたい", 0, id, id},
          {key, key, "猫を飼いたい", "猫を飼いたい", 100, id, id},
      };
      MakeSegment({key, whole}, segments.add_segment());
    }
    return segments;
  }

  // Returns the concatenated string of top candidates.
  static std::string GetTopValue(const Segments& segments) {
    std::string result;
    for (const Segment& segment : segments.conversion_segments()) {
      const converter::Candidate& candidate = segment.candidate(0);
      result.append(candidate.value);
    }
    return result;
  }

  const mozc::testing::MockDataManager data_manager_;
  class CompoundDictionary : public dictionary::DictionaryInterface {
   public:
    void LookupExact(absl::string_view key, Callback* callback) const override {
      for (const auto& token : entries) {
        if (token.key == key &&
            callback->OnToken(key, key, token) == Callback::TRAVERSE_DONE)
          break;
      }
    }
    bool HasValue(absl::string_view value) const override {
      for (const auto& token : entries)
        if (token.value == value) return true;
      return false;
    }
    std::vector<dictionary::Token> entries;
  } dictionary_;
  PosMatcher pos_matcher_;

 private:
  std::unique_ptr<CollocationRewriter> collocation_rewriter_;
};

TEST_F(CollocationRewriterTest, ExactCompoundNeedsUniqueUnprotectedMatch) {
  const uint16_t id = pos_matcher_.GetGeneralNounId();
  const CandidateData left[] = {
      {"かがく", "かがく", "科学", "科学", 0, id, id},
      {"かがく", "かがく", "化学", "化学", 100, id, id},
  };
  const CandidateData right[] = {
      {"はんのう", "はんのう", "反応", "反応", 0, id, id},
  };
  const auto make = [&]() {
    Segments segments;
    MakeSegment({"かがく", left}, segments.add_segment());
    MakeSegment({"はんのう", right}, segments.add_segment());
    return segments;
  };
  Segments segments = make();
  EXPECT_FALSE(Rewrite(&segments));
  using dictionary::Token;
  dictionary_.entries.emplace_back("かがくはんのう", "化学反応", 0, id, id,
                                   Token::NONE);
  EXPECT_TRUE(Rewrite(&segments));
  EXPECT_EQ(GetTopValue(segments), "化学反応");
  EXPECT_EQ(segments.segment(0).candidate(0).collocation_id, 0);
  EXPECT_EQ(segments.segment(0).candidate(1).value, "科学");
  EXPECT_EQ(segments.conversion_segments_size(), 2);

  segments = make();
  segments.mutable_segment(0)->mutable_candidate(1)->cost = 5000;
  EXPECT_FALSE(Rewrite(&segments));
  segments = make();
  segments.mutable_segment(1)->mutable_candidate(0)->attributes |=
      converter::Attribute::USER_SEGMENT_HISTORY_REWRITER;
  EXPECT_FALSE(Rewrite(&segments));
  segments = make();
  segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  EXPECT_FALSE(Rewrite(&segments));
  segments = make();
  dictionary_.entries.emplace_back("かがくはんのう", "科学反応", 0, id, id,
                                   Token::NONE);
  EXPECT_FALSE(Rewrite(&segments));
  dictionary_.entries.pop_back();
  dictionary_.entries.front().attributes = Token::USER_DICTIONARY;
  EXPECT_FALSE(Rewrite(&segments));
  EXPECT_EQ(GetTopValue(segments), "科学反応");
}

TEST_F(CollocationRewriterTest, MatchWholePhraseAcrossSuffixBoundaries) {
  for (bool split : {false, true}) {
    SCOPED_TRACE(split);
    Segments segments = CatPhrase(split);
    const std::string original = segments.segment(0).candidate(0).value;
    EXPECT_TRUE(Rewrite(&segments));
    EXPECT_EQ(GetTopValue(segments), "猫を飼いたい");
    EXPECT_EQ(segments.segment(0).candidate(1).value, original);
    if (split) {
      EXPECT_EQ(segments.segment(1).candidate(0).value, "飼いたい");
      EXPECT_EQ(segments.segment(1).candidate(1).value, "買いたい");
    }
  }
}

TEST_F(CollocationRewriterTest, MatchRightSuffixOnlyWithCurrentLeftWinner) {
  const uint16_t id = pos_matcher_.GetUnknownId();
  const CandidateData left[] = {
      {"ねこを", "ねこ", "ネコを", "ネコ", 0, id, id},
      {"ねこを", "ねこを", "猫を", "猫を", 0, id, id},
  };
  const CandidateData right[] = {
      {"かいたい", "かいたい", "解体", "解体", 0, id, id},
      {"かいたい", "かい", "飼いたい", "飼い", 100, id, id},
  };
  Segments both;
  MakeSegment({"ねこを", left}, both.add_segment());
  MakeSegment({"かいたい", right}, both.add_segment());

  Segments last = both;
  last.mutable_segment(0)->move_candidate(1, 0);
  ASSERT_EQ(GetTopValue(last), "猫を解体");
  EXPECT_TRUE(Rewrite(&last));
  EXPECT_EQ(GetTopValue(last), "猫を飼いたい");
  EXPECT_EQ(last.segment(0).candidate(1).value, "ネコを");
  EXPECT_EQ(last.segment(1).candidate(1).value, "解体");

  // A whole-phrase match alone cannot promote two alternatives together.
  EXPECT_FALSE(Rewrite(&both));
  EXPECT_EQ(GetTopValue(both), "ネコを解体");
  EXPECT_EQ(both.segment(0).candidate(1).value, "猫を");
  EXPECT_EQ(both.segment(1).candidate(1).value, "飼いたい");
}

TEST_F(CollocationRewriterTest, WholePhraseDoesNotPromoteTheReadingItself) {
  auto filter = storage::ExistenceFilterBuilder::CreateOptimal(64, 1);
  filter.Insert("きりがない");
  const std::string data = filter.SerializeAsString();
  const auto rewriter = CollocationRewriter::Create(
      dictionary_, pos_matcher_, data, data_manager_.GetCollocationData()[1]);
  ASSERT_NE(rewriter, nullptr);
  const uint16_t id = pos_matcher_.GetUnknownId();
  constexpr absl::string_view context = "今朝の山頂はよく晴れていて";
  const CandidateData history[] = {
      {context, context, context, context, 0, id, id},
  };
  for (bool split : {false, true}) {
    SCOPED_TRACE(split);
    Segments segments;
    MakeSegment({context, history}, segments.add_segment());
    segments.mutable_segment(0)->set_segment_type(Segment::HISTORY);
    const absl::string_view key = split ? "きりが" : "きりがない";
    const absl::string_view top = split ? "霧が" : "霧がない";
    const CandidateData words[] = {
        {key, "きり", top, "霧", 0, id, id},
        {key, key, key, key, 100, id, id},
    };
    MakeSegment({key, words}, segments.add_segment());
    if (split) {
      const CandidateData ending[] = {
          {"ない", "ない", "ない", "ない", 0, id, id},
      };
      MakeSegment({"ない", ending}, segments.add_segment());
    }
    EXPECT_FALSE(rewriter->Rewrite(ConversionRequest(), &segments));
    EXPECT_EQ(GetTopValue(segments), "霧がない");
    EXPECT_EQ(segments.conversion_segment(0).candidate(1).value, key);
  }
}

TEST_F(CollocationRewriterTest, MatchesSahenStemWithTheSameInflection) {
  auto filter = storage::ExistenceFilterBuilder::CreateOptimal(64, 2);
  filter.Insert("原因を追究");
  filter.Insert("原因を究明し");
  const std::string data = filter.SerializeAsString();
  const auto rewriter = CollocationRewriter::Create(
      dictionary_, pos_matcher_, data, data_manager_.GetCollocationData()[1]);
  ASSERT_NE(rewriter, nullptr);
  const uint16_t id = pos_matcher_.GetUnknownId();
  struct Case {
    const char* reading;
    const char* stem_reading;
    const char* top;
    const char* next;
    const char* top_content;
    const char* next_content;
    bool promote;
  };
  const Case cases[] = {
      {"ついきゅうし", "ついきゅうし", "追求し", "追究し", "追求し", "追究し",
       true},
      {"ついきゅうする", "ついきゅうする", "追求する", "追究する", "追求する",
       "追究する", true},
      {"ついきゅうした", "ついきゅうし", "追求した", "追究した", "追求し",
       "追究し", true},
      {"ついきゅうし", "ついきゅうし", "追求士", "追究し", "追求士", "追究し",
       false},
      // The inflected entry still works without a separate stem entry.
      {"きゅうめいし", "きゅうめいし", "救命し", "究明し", "救命し", "究明し",
       true},
  };
  for (const Case& test : cases) {
    SCOPED_TRACE(test.top);
    const CandidateData cause[] = {
        {"げんいんを", "げんいん", "原因を", "原因", 0, id, id}};
    const CandidateData verbs[] = {{test.reading, test.stem_reading, test.top,
                                    test.top_content, 0, id, id},
                                   {test.reading, test.stem_reading, test.next,
                                    test.next_content, 100, id, id}};
    Segments segments;
    MakeSegment({"げんいんを", cause}, segments.add_segment());
    MakeSegment({test.reading, verbs}, segments.add_segment());
    EXPECT_EQ(rewriter->Rewrite(ConversionRequest(), &segments), test.promote);
    EXPECT_EQ(segments.segment(1).candidate(0).value,
              test.promote ? test.next : test.top);
  }
}

TEST_F(CollocationRewriterTest, UniqueCompoundKeepsDictionaryOrder) {
  using converter::Attribute;
  using dictionary::Token;
  const auto rewriter = PostHistoryCollocationRewriter::Create(
      dictionary_, pos_matcher_, data_manager_.GetCollocationData()[1]);
  ASSERT_NE(rewriter, nullptr);
  const uint16_t id = pos_matcher_.GetGeneralNounId();
  const CandidateData words[] = {
      {"しょうか", "しょうか", "消化", "消化", 0, id, id},
      {"しょうか", "しょうか", "唱歌", "唱歌", 100, id, id}};
  dictionary_.entries.emplace_back("がっこうしょうか", "学校唱歌", 0, id, id,
                                   Token::NONE);
  enum Mode { kMatch, kHidden, kPrivate, kMinimum, kLearned, kTyping, kBoth };
  for (Mode mode :
       {kMatch, kHidden, kPrivate, kMinimum, kLearned, kTyping, kBoth}) {
    SCOPED_TRACE(mode);
    Segments segments;
    auto* part = segments.add_segment();
    MakeSegment({"しょうか", words}, part);
    part->mutable_candidate(0)->attributes |= Attribute::BEST_CANDIDATE;
    if (mode == kLearned)
      part->mutable_candidate(0)->segment_history_match = true;
    if (mode == kTyping)
      part->mutable_candidate(1)->corrected_reading = "しょうが";
    if (mode == kBoth)
      dictionary_.entries.emplace_back("がっこうしょうか", "学校消化", 0, id,
                                       id, Token::NONE);
    commands::Context context;
    context.set_preceding_text("学校");
    context.set_zenz_preceding_text(mode == kHidden ? "" : "学校");
    context.set_is_private_input(mode == kPrivate);
    config::Config config;
    config.set_use_zenz_live_correction(true);
    config.set_zenz_live_correction_left_context_length(8);
    config.set_zenz_live_correction_min_key_length(mode == kMinimum ? 5 : 2);
    const auto request = ConversionRequestBuilder()
                             .SetContext(context)
                             .SetConfig(config)
                             .SetKey("しょうか")
                             .Build();
    EXPECT_EQ(rewriter->Rewrite(request, &segments), mode == kMatch);
    EXPECT_EQ(part->candidate(0).value, "消化");
    EXPECT_TRUE(part->candidate(0).attributes & Attribute::BEST_CANDIDATE);
    EXPECT_EQ(part->candidate(1).value, "唱歌");
    EXPECT_FALSE(part->candidate(1).attributes & Attribute::CONTEXT_SENSITIVE);
    EXPECT_EQ(part->candidate(1).preceding_compound_id != 0, mode == kMatch);
  }
}

TEST_F(CollocationRewriterTest, BothNeighborsSupportOnlyTheMiddleSpelling) {
  using converter::Attribute;
  using converter::Candidate;
  const auto triples = PostHistoryCollocationRewriter::Create(
      dictionary_, pos_matcher_, data_manager_.GetCollocationData()[1]);
  ASSERT_NE(triples, nullptr);
  const ConversionRequest request;
  const uint16_t id = pos_matcher_.GetGeneralNounId();
  constexpr int limit = 3453;
  const CandidateData left[] = {
      {"のじょせい", "のじょせい", "の女性", "の女性", 0, id, id}};
  const CandidateData middle[] = {
      {"かたの", "かた", "型の", "型", 0, id, id},
      {"かたの", "かた", "方の", "方", 2 * limit, id, id}};
  const CandidateData right[] = {
      {"げんかんから", "げんかん", "玄関から", "玄関", 0, id, id}};
  Segments original;
  MakeSegment({"のじょせい", left}, original.add_segment());
  MakeSegment({"かたの", middle}, original.add_segment());
  MakeSegment({"げんかんから", right}, original.add_segment());
  original.mutable_segment(1)->mutable_candidate(1)->wcost = limit;

  Segments normal = original;
  normal.mutable_segment(1)->mutable_candidate(0)->attributes |=
      Attribute::BEST_CANDIDATE;
  ASSERT_TRUE(triples->Rewrite(request, &normal));
  EXPECT_EQ(GetTopValue(normal), "の女性方の玄関から");
  const auto& a = normal.segment(0).candidate(0);
  const auto& b = normal.segment(1).candidate(0);
  const auto& c = normal.segment(2).candidate(0);
  EXPECT_TRUE(b.attributes & Attribute::BEST_CANDIDATE);
  EXPECT_FALSE(normal.segment(1).candidate(1).attributes &
               Attribute::BEST_CANDIDATE);
  EXPECT_EQ(a.collocation_id, 0);
  EXPECT_NE(b.collocation_id, 0);
  EXPECT_EQ(b.collocation_id, Candidate::CollocationId(a, b, c));
  EXPECT_EQ(c.collocation_id, 0);

  const auto keep = [&](auto change) {
    Segments probe = original;
    change(probe);
    const std::string before = GetTopValue(probe);
    EXPECT_FALSE(triples->Rewrite(request, &probe)) << before;
    EXPECT_EQ(GetTopValue(probe), before);
    EXPECT_EQ(probe.segment(1).candidate(0).collocation_id, 0);
  };
  keep([](Segments& s) {
    auto* seg = s.mutable_segment(0);
    seg->set_key("さんかく");
    auto* row = seg->mutable_candidate(0);
    row->key = row->content_key = "さんかく";
    row->value = row->content_value = "三角";
  });
  keep([](Segments& s) {
    auto* seg = s.mutable_segment(2);
    seg->set_key("だつもうしょう");
    auto* row = seg->mutable_candidate(0);
    row->key = row->content_key = "だつもうしょう";
    row->value = row->content_value = "脱毛症";
  });
  keep([](Segments& s) { s.set_resized(true); });
  keep([](Segments& s) {
    s.mutable_segment(0)->set_segment_type(Segment::HISTORY);
  });
  keep([](Segments& s) {
    s.mutable_segment(2)->mutable_candidate(0)->attributes |=
        Attribute::CONTEXT_SENSITIVE;
  });
  keep([](Segments& s) {
    Segment* seg = s.mutable_segment(1);
    const Candidate duplicate = seg->candidate(1);
    seg->mutable_candidate(1)->attributes |= Attribute::NO_MODIFICATION;
    *seg->add_candidate() = duplicate;
  });
  keep([](Segments& s) {
    Segment* seg = s.mutable_segment(1);
    auto* other = seg->insert_candidate(1);
    *other = seg->candidate(0);
    other->value = "形の";
    other->content_value = "形";
    other->segment_history_match = true;
  });
  keep([](Segments& s) { ++s.mutable_segment(1)->mutable_candidate(1)->cost; });
  keep(
      [](Segments& s) { ++s.mutable_segment(1)->mutable_candidate(1)->wcost; });
  keep([](Segments& s) {
    s.mutable_segment(1)->mutable_candidate(1)->ranking_constraints |=
        converter::RankingConstraint::NO_TOP;
  });
  keep([](Segments& s) {
    s.mutable_segment(1)->mutable_candidate(0)->attributes |=
        converter::Attribute::USER_SEGMENT_HISTORY_REWRITER;
  });
  keep([](Segments& s) {
    s.mutable_segment(0)->mutable_candidate(0)->segment_history_match = true;
  });
  keep([](Segments& s) {
    auto* row = s.mutable_segment(2)->mutable_candidate(0);
    row->reading_correction = Candidate::ReadingCorrection::kRetried;
    row->corrected_reading = "げんかから";
  });
  keep([](Segments& s) {
    s.mutable_segment(1)->mutable_candidate(1)->user_dictionary_spans.push_back(
        {0, 0, "かた", "方"});
  });
  keep([](Segments& s) {
    s.mutable_segment(0)->mutable_candidate(0)->proper_noun_spans.push_back(
        {3, 3, "じょせい", "女性", {"じょせい"}});
  });
  keep([&](Segments& s) {
    s.mutable_segment(1)->mutable_candidate(1)->lid =
        pos_matcher_.GetLastNameId();
  });
  const auto prediction = ConversionRequestBuilder()
                              .SetRequestType(ConversionRequest::PREDICTION)
                              .Build();
  EXPECT_FALSE(triples->Rewrite(prediction, &original));
  EXPECT_EQ(GetTopValue(original), "の女性型の玄関から");
}

TEST_F(CollocationRewriterTest, ThreeSegmentsRespectLearnedUnigram) {
  using converter::Attribute;
  const dictionary::PosGroup group(data_manager_.GetPosGroupData());
  UserSegmentHistoryRewriter history(pos_matcher_, group);
  history.Clear();
  const auto triples = PostHistoryCollocationRewriter::Create(
      dictionary_, pos_matcher_, data_manager_.GetCollocationData()[1]);
  ASSERT_NE(triples, nullptr);
  const ConversionRequest request;
  const uint16_t id = pos_matcher_.GetGeneralNounId();
  const CandidateData person[] = {{"いし", "いし", "医師", "医師", 0, id, id}};
  const CandidateData spelling[] = {
      {"かたの", "かた", "型の", "型", 0, id, id},
      {"かたの", "かた", "方の", "方", 100, id, id}};
  const CandidateData door[] = {{"とびら", "とびら", "扉", "扉", 0, id, id}};

  for (bool learned : {false, true}) {
    SCOPED_TRACE(learned);
    if (learned) {
      // Learn just the word, without either neighbor. An early contextual
      // promotion would disable this unigram lookup in GetScore().
      Segments committed;
      Segment* segment = committed.add_segment();
      MakeSegment({"かたの", spelling}, segment);
      segment->mutable_candidate(1)->attributes |= Attribute::BEST_CANDIDATE;
      segment->mutable_candidate(0)->attributes |= Attribute::RERANKED;
      segment->set_segment_type(Segment::FIXED_VALUE);
      history.Finish(request, committed);
    }
    Segments probe;
    MakeSegment({"いし", person}, probe.add_segment());
    MakeSegment({"かたの", spelling}, probe.add_segment());
    MakeSegment({"とびら", door}, probe.add_segment());
    ASSERT_FALSE(Rewrite(&probe, request));
    history.Rewrite(request, &probe);
    EXPECT_EQ(probe.segment(1).candidate(0).segment_history_match, learned);
    EXPECT_EQ(triples->Rewrite(request, &probe), !learned);
    const auto& top = probe.segment(1).candidate(0);
    EXPECT_EQ(top.value, learned ? "型の" : "方の");
    EXPECT_TRUE(top.attributes & Attribute::BEST_CANDIDATE);
    EXPECT_FALSE(probe.segment(1).candidate(1).attributes &
                 Attribute::BEST_CANDIDATE);
    EXPECT_EQ(top.collocation_id == 0, learned);
  }
}

TEST_F(CollocationRewriterTest, ProtectRankingsOnBothSidesAndAfterHistory) {
  using converter::Attribute;
  auto filter = storage::ExistenceFilterBuilder::CreateOptimal(64, 2);
  filter.Insert("法定の義務");
  filter.Insert("責任を負わ");
  const std::string data = filter.SerializeAsString();
  const auto rewriter = CollocationRewriter::Create(
      dictionary_, pos_matcher_, data, data_manager_.GetCollocationData()[1]);
  ASSERT_NE(rewriter, nullptr);
  const uint16_t id = pos_matcher_.GetUnknownId();
  const CandidateData court[] = {
      {"ほうていの", "ほうてい", "法廷の", "法廷", 0, id, id},
      {"ほうていの", "ほうてい", "法定の", "法定", 100, id, id},
  };
  const CandidateData duty[] = {
      {"ぎむを", "ぎむ", "義務を", "義務", 0, id, id},
  };
  const CandidateData liability[] = {
      {"せきにんを", "せきにん", "責任を", "責任", 0, id, id},
  };
  const CandidateData verb[] = {
      {"おわない", "おわ", "追わない", "追わ", 0, id, id},
      {"おわない", "おわ", "負わない", "負わ", 100, id, id},
  };
  const uint16_t adverb_id = pos_matcher_.GetAdverbId();
  const CandidateData adverb[] = {
      {"まったく", "まったく", "全く", "全く", 0, adverb_id, adverb_id},
  };
  // The right segment has a suffix, so whole-phrase fallback cannot
  // conceal a missing guard in the regular collocation lookup.
  enum Target { kLeft, kRight, kAfterHistory, kAcrossAdverb };
  for (const auto target : {kLeft, kRight, kAfterHistory, kAcrossAdverb}) {
    SCOPED_TRACE(target);
    Segments source;
    if (target == kLeft) {
      MakeSegment({"ほうていの", court}, source.add_segment());
      MakeSegment({"ぎむを", duty}, source.add_segment());
    } else {
      MakeSegment({"せきにんを", liability}, source.add_segment());
      if (target == kAcrossAdverb)
        MakeSegment({"まったく", adverb}, source.add_segment());
      MakeSegment({"おわない", verb}, source.add_segment());
      if (target == kAfterHistory)
        source.mutable_segment(0)->set_segment_type(Segment::HISTORY);
    }
    const size_t index = target == kLeft ? 0 : source.segments_size() - 1;
    Segments normal = source;
    EXPECT_TRUE(rewriter->Rewrite(ConversionRequest(), &normal));
    EXPECT_EQ(normal.segment(index).candidate(0).value,
              source.segment(index).candidate(1).value);

    const auto& winner = normal.segment(index).candidate(0);
    if (target == kLeft || target == kRight) {
      const auto& left = normal.segment(0).candidate(0);
      const auto& right = normal.segment(1).candidate(0);
      EXPECT_NE(winner.collocation_id, 0);
      EXPECT_EQ(winner.collocation_id,
                converter::Candidate::CollocationId(left, right));
      EXPECT_EQ(normal.segment(1 - index).candidate(0).collocation_id, 0);
      auto copy = left;
      copy.value += "別";
      EXPECT_NE(winner.collocation_id,
                converter::Candidate::CollocationId(copy, right));
      copy = winner;
      copy.Clear();
      EXPECT_EQ(copy.collocation_id, 0);
      // A second rewrite already starts with the collocation on top.
      Segments repeated = normal;
      EXPECT_TRUE(rewriter->Rewrite(ConversionRequest(), &repeated));
      EXPECT_EQ(repeated.segment(index).candidate(0).collocation_id, 0);
    } else {
      EXPECT_EQ(winner.collocation_id, 0);
    }

    // Promoting the third candidate preserves the relative order of
    // the previous winner and the protected runner-up, not their indices.
    Segments middle = source;
    auto* protected_row = middle.mutable_segment(index)->insert_candidate(1);
    protected_row->key = protected_row->value = source.segment(index).key();
    protected_row->content_key = protected_row->content_value =
        source.segment(index).candidate(0).content_key;
    protected_row->cost = 50;
    protected_row->lid = protected_row->rid = id;
    protected_row->attributes = Attribute::NO_MODIFICATION;
    EXPECT_TRUE(rewriter->Rewrite(ConversionRequest(), &middle));
    const auto& ranked = middle.segment(index);
    ASSERT_EQ(ranked.candidates_size(), 3);
    EXPECT_EQ(ranked.candidate(0).value,
              source.segment(index).candidate(1).value);
    EXPECT_EQ(ranked.candidate(1).value,
              source.segment(index).candidate(0).value);
    EXPECT_EQ(ranked.candidate(2).value, source.segment(index).key());
    EXPECT_EQ(ranked.candidate(2).attributes, Attribute::NO_MODIFICATION);

    // The unmodified neighbor is still usable as read-only context.
    Segments neighbor = source;
    const size_t other = target == kLeft ? 1 : 0;
    neighbor.mutable_segment(other)->mutable_candidate(0)->attributes |=
        Attribute::NO_MODIFICATION;
    EXPECT_TRUE(rewriter->Rewrite(ConversionRequest(), &neighbor));
    EXPECT_EQ(GetTopValue(neighbor), GetTopValue(normal));
    EXPECT_EQ(neighbor.segment(other).candidate(0).attributes,
              Attribute::NO_MODIFICATION);

    const auto check = [&](Segments probe) {
      EXPECT_FALSE(rewriter->Rewrite(ConversionRequest(), &probe));
      EXPECT_EQ(GetTopValue(probe), GetTopValue(source));
      EXPECT_EQ(probe.segment(index).candidate(1).value,
                source.segment(index).candidate(1).value);
    };
    for (const auto flag :
         {Attribute::USER_DICTIONARY, Attribute::NO_MODIFICATION,
          Attribute::RERANKED, Attribute::USER_SEGMENT_HISTORY_REWRITER}) {
      SCOPED_TRACE(flag);
      for (int rank : {0, 1}) {
        SCOPED_TRACE(rank);
        Segments protected_order = source;
        protected_order.mutable_segment(index)
            ->mutable_candidate(rank)
            ->attributes |= flag;
        check(protected_order);
      }
    }
    for (int rank : {0, 1}) {
      SCOPED_TRACE(rank);
      Segments span = source;
      auto* row = span.mutable_segment(index)->mutable_candidate(rank);
      row->user_dictionary_spans.push_back(
          {0, 0, row->content_key, row->content_value, id, id});
      check(span);

      Segments barred = source;
      barred.mutable_segment(index)
          ->mutable_candidate(rank)
          ->ranking_constraints |= converter::RankingConstraint::NO_TOP;
      check(barred);
    }
  }
}

TEST_F(CollocationRewriterTest, KeepProtectedOrUnrelatedPhraseOrder) {
  const auto prediction = ConversionRequestBuilder()
                              .SetRequestType(ConversionRequest::PREDICTION)
                              .Build();
  for (bool split : {false, true}) {
    SCOPED_TRACE(split);
    const Segments original = CatPhrase(split);
    const auto check = [&](Segments probe) {
      Rewrite(&probe);
      EXPECT_EQ(GetTopValue(probe), GetTopValue(original));
    };

    Segments blocked = original;
    blocked.mutable_segment(0)->mutable_candidate(1)->ranking_constraints |=
        converter::RankingConstraint::NO_TOP;
    check(blocked);

    Segments custom = original;
    custom.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::USER_DICTIONARY;
    check(custom);

    for (int rank : {0, 1}) {
      Segments span = original;
      auto* row = span.mutable_segment(0)->mutable_candidate(rank);
      row->user_dictionary_spans.push_back(
          {0, 0, row->content_key, row->content_value, row->lid, row->rid});
      check(span);
    }

    Segments costly = original;
    costly.mutable_segment(0)->mutable_candidate(1)->cost = 10000;
    check(costly);

    Segments fixed = original;
    fixed.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    check(fixed);
    Segments predicted = original;
    Rewrite(&predicted, prediction);
    EXPECT_EQ(GetTopValue(predicted), GetTopValue(original));
  }
}

TEST_F(CollocationRewriterTest, NekowoKaitai) {
  // Make the following Segments:
  // "ねこを" | "かいたい"
  // --------------------
  // "ネコを" | "買いたい"
  // "猫を"   | "解体"
  //         | "飼いたい"
  constexpr absl::string_view kNekowo = "ねこを";
  constexpr absl::string_view kNeko = "ねこ";
  const uint16_t id = pos_matcher_.GetUnknownId();
  const std::vector<CandidateData> kNekowoCands = {
      {kNekowo, kNeko, "ネコを", "ネコを", 0, id, id},
      {kNekowo, kNeko, "猫を", "猫を", 0, id, id},
  };
  constexpr absl::string_view kKaitaiHiragana = "かいたい";
  constexpr absl::string_view kBuy = "買いたい";
  constexpr absl::string_view kCut = "解体";
  constexpr absl::string_view kFeed = "飼いたい";
  const std::vector<CandidateData> kKaitaiCands = {
      {kKaitaiHiragana, kKaitaiHiragana, kBuy, kBuy, 0, id, id},
      {kKaitaiHiragana, kKaitaiHiragana, kCut, kCut, 0, id, id},
      {kKaitaiHiragana, kKaitaiHiragana, kFeed, kFeed, 0, id, id},
  };
  const std::vector<SegmentData> kSegmentData = {
      {kNekowo, kNekowoCands},
      {kKaitaiHiragana, kKaitaiCands},
  };
  const SegmentsData kSegments = {kSegmentData};

  Segments segments;
  MakeSegments(kSegments, &segments);

  // "猫を飼いたい" should be promoted.
  EXPECT_TRUE(Rewrite(&segments));
  EXPECT_EQ(GetTopValue(segments), "猫を飼いたい") << segments.DebugString();
}

TEST_F(CollocationRewriterTest, MagurowoKaitai) {
  // Make the following Segments:
  // "まぐろを" | "かいたい"
  // --------------------
  // "マグロを" | "買いたい"
  // "鮪を"    | "解体"
  //          | "飼いたい"
  constexpr absl::string_view kMagurowo = "まぐろを";
  constexpr absl::string_view kMaguro = "まぐろ";
  const uint16_t id = pos_matcher_.GetUnknownId();
  const std::vector<CandidateData> kMagurowoCands = {
      {kMagurowo, kMaguro, "マグロを", "マグロ", 0, id, id},
      {kMagurowo, kMaguro, "鮪を", "鮪", 0, id, id},
  };
  constexpr absl::string_view kKaitaiHiragana = "かいたい";
  constexpr absl::string_view kBuy = "買いたい";
  constexpr absl::string_view kCut = "解体";
  constexpr absl::string_view kFeed = "飼いたい";
  const std::vector<CandidateData> kKaitaiCands = {
      {kKaitaiHiragana, kKaitaiHiragana, kBuy, kBuy, 0, id, id},
      {kKaitaiHiragana, kKaitaiHiragana, kCut, kCut, 0, id, id},
      {kKaitaiHiragana, kKaitaiHiragana, kFeed, kFeed, 0, id, id},
  };
  const std::vector<SegmentData> kSegmentData = {
      {kMagurowo, kMagurowoCands},
      {kKaitaiHiragana, kKaitaiCands},
  };
  const SegmentsData kSegments = {kSegmentData};

  Segments segments;
  MakeSegments(kSegments, &segments);

  // "マグロを解体" should be promoted.
  EXPECT_TRUE(Rewrite(&segments));
  EXPECT_EQ(GetTopValue(segments), "マグロを解体") << segments.DebugString();
}

TEST_F(CollocationRewriterTest, CrossOverAdverbSegment) {
  // "ねこを"    | "ネコを" "猫を"
  // "すごく"    | "すごく"
  // "かいたい"  | "買いたい" "解体" "飼いたい"
  constexpr absl::string_view kNekowo = "ねこを";
  constexpr absl::string_view kNeko = "ねこ";
  const uint16_t id = pos_matcher_.GetUnknownId();
  const std::vector<CandidateData> kNekowoCands = {
      {kNekowo, kNeko, "ネコを", "ネコを", 0, id, id},
      {kNekowo, kNeko, "猫を", "猫を", 0, id, id},
  };

  constexpr absl::string_view kSugoku = "すごく";
  const uint16_t adverb_id = pos_matcher_.GetAdverbId();
  const std::vector<CandidateData> kSugokuCands = {
      {kSugoku, kSugoku, kSugoku, kSugoku, 0, adverb_id, adverb_id},
  };

  constexpr absl::string_view kKaitaiHiragana = "かいたい";
  constexpr absl::string_view kBuy = "買いたい";
  constexpr absl::string_view kCut = "解体";
  constexpr absl::string_view kFeed = "飼いたい";
  const std::vector<CandidateData> kKaitaiCands = {
      {kKaitaiHiragana, kKaitaiHiragana, kBuy, kBuy, 0, id, id},
      {kKaitaiHiragana, kKaitaiHiragana, kCut, kCut, 0, id, id},
      {kKaitaiHiragana, kKaitaiHiragana, kFeed, kFeed, 0, id, id},
  };
  const std::vector<SegmentData> kSegmentData = {
      {kNekowo, kNekowoCands},
      {kSugoku, kSugokuCands},
      {kKaitaiHiragana, kKaitaiCands},
  };
  const SegmentsData kSegments = {kSegmentData};

  Segments segments;
  MakeSegments(kSegments, &segments);

  // "猫を飼いたい" should be promoted.
  EXPECT_TRUE(Rewrite(&segments));
  EXPECT_EQ(GetTopValue(segments), "猫をすごく飼いたい")
      << segments.DebugString();
}

TEST_F(CollocationRewriterTest, DoNotCrossOverNonAdverbSegment) {
  // "ねこを"    | "ネコを" "猫を"
  // "すごく"    | "すごく"
  // "かいたい"  | "買いたい" "解体" "飼いたい"
  constexpr absl::string_view kNekowo = "ねこを";
  constexpr absl::string_view kNeko = "ねこ";
  const uint16_t id = pos_matcher_.GetUnknownId();
  const std::vector<CandidateData> kNekowoCands = {
      {kNekowo, kNeko, "ネコを", "ネコを", 0, id, id},
      {kNekowo, kNeko, "猫を", "猫を", 0, id, id},
  };

  constexpr absl::string_view kSugoku = "すごく";
  const std::vector<CandidateData> kSugokuCands = {
      {kSugoku, kSugoku, kSugoku, kSugoku, 0, id, id},
  };

  constexpr absl::string_view kKaitaiHiragana = "かいたい";
  constexpr absl::string_view kBuy = "買いたい";
  constexpr absl::string_view kCut = "解体";
  constexpr absl::string_view kFeed = "飼いたい";
  const std::vector<CandidateData> kKaitaiCands = {
      {kKaitaiHiragana, kKaitaiHiragana, kBuy, kBuy, 0, id, id},
      {kKaitaiHiragana, kKaitaiHiragana, kCut, kCut, 0, id, id},
      {kKaitaiHiragana, kKaitaiHiragana, kFeed, kFeed, 0, id, id},
  };
  const std::vector<SegmentData> kSegmentData = {
      {kNekowo, kNekowoCands},
      {kSugoku, kSugokuCands},
      {kKaitaiHiragana, kKaitaiCands},
  };
  const SegmentsData kSegments = {kSegmentData};

  Segments segments;
  MakeSegments(kSegments, &segments);

  EXPECT_FALSE(Rewrite(&segments));
  EXPECT_NE(GetTopValue(segments), "猫をすごく飼いたい")
      << segments.DebugString();
}

TEST_F(CollocationRewriterTest, DoNotPromoteHighCostCandidate) {
  // Actually, we want to test for the collocation entries that are NOT in the
  // data sources, but will be judged as existing entry due to false positive.
  // However, we can not expect which entry will be false positive, so here
  // we use the existing entry for this test.

  // Make the following Segments:
  // "ねこを" | "かいたい"
  // --------------------
  // "ネコを" | "買いたい"
  // "猫を"   | "解体"
  //         | "飼いたい" (high cost)
  constexpr absl::string_view kNekowo = "ねこを";
  constexpr absl::string_view kNeko = "ねこ";
  const uint16_t id = pos_matcher_.GetUnknownId();
  const std::vector<CandidateData> kNekowoCands = {
      {kNekowo, kNeko, "ネコを", "ネコを", 0, id, id},
      {kNekowo, kNeko, "猫を", "猫を", 0, id, id},
  };
  constexpr absl::string_view kKaitaiHiragana = "かいたい";
  constexpr absl::string_view kBuy = "買いたい";
  constexpr absl::string_view kCut = "解体";
  constexpr absl::string_view kFeed = "飼いたい";
  const std::vector<CandidateData> kKaitaiCands = {
      {kKaitaiHiragana, kKaitaiHiragana, kBuy, kBuy, 0, id, id},
      {kKaitaiHiragana, kKaitaiHiragana, kCut, kCut, 0, id, id},
      {kKaitaiHiragana, kKaitaiHiragana, kFeed, kFeed, 10000, id, id},
  };
  const std::vector<SegmentData> kSegmentData = {
      {kNekowo, kNekowoCands},
      {kKaitaiHiragana, kKaitaiCands},
  };
  const SegmentsData kSegments = {kSegmentData};

  Segments segments;
  MakeSegments(kSegments, &segments);

  // "猫を飼いたい" should NOT be promoted.
  EXPECT_FALSE(Rewrite(&segments));
  EXPECT_NE(GetTopValue(segments), "猫を飼いたい") << segments.DebugString();
}

TEST_F(CollocationRewriterTest, ImmuneToInvalidSegments) {
  const uint16_t kUnkId = pos_matcher_.GetUnknownId();
  const std::vector<CandidateData> kNekowoCands = {
      {"ねこを", "ねこ", "猫", "猫を", 0, kUnkId, kUnkId},
  };
  const std::vector<CandidateData> kKaitaiCands = {
      {"かいたい", "かいたい", "飼いたい", "飼いたい", 0, kUnkId, kUnkId},
  };
  const std::vector<SegmentData> kSegmentData = {
      {"ねこを", kNekowoCands},
      {"かいたい", kKaitaiCands},
  };
  const SegmentsData kSegments = {kSegmentData};

  {
    Segments segments;
    MakeSegments(kSegments, &segments);
    // If there's a fixed segment, rewrite fails.
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    EXPECT_FALSE(Rewrite(&segments));
  }
  {
    Segments segments;
    MakeSegments(kSegments, &segments);
    // If there's a segment with no candidates, rewrite fails.
    segments.mutable_segment(0)->clear_candidates();
    EXPECT_FALSE(Rewrite(&segments));
  }
}

TEST_F(CollocationRewriterTest, RemoveNumber) {
  // Rule: "周回っ", "周回って"

  {
    // "いっしゅう" | "まわって"
    // --------------------
    // "一週" | "回って"
    // "一周" |
    const uint16_t id = pos_matcher_.GetUnknownId();
    const std::vector<CandidateData> kLeftCands = {
        {"いっしゅう", "いっしゅう", "一週", "一週", 0, id, id},
        {"いっしゅう", "いっしゅう", "一周", "一周", 0, id, id},
    };
    const std::vector<CandidateData> kRightCands = {
        {"まわって", "まわっ", "回って", "回っ", 0, id, id},
    };
    const std::vector<SegmentData> kSegmentData = {
        {"いっしゅう", kLeftCands},
        {"まわって", kRightCands},
    };
    const SegmentsData kSegments = {kSegmentData};

    Segments segments;
    MakeSegments(kSegments, &segments);

    // "一周回って" should be promoted.
    EXPECT_TRUE(Rewrite(&segments));
    EXPECT_EQ(GetTopValue(segments), "一周回って") << segments.DebugString();
  }

  {
    // "しゅう" | "いっかいって"
    // --------------------
    // "週" | "一回って"
    // "周" |
    const uint16_t id = pos_matcher_.GetUnknownId();
    const std::vector<CandidateData> kLeftCands = {
        {"しゅう", "しゅう", "週", "週", 0, id, id},
        {"しゅう", "しゅう", "周", "周", 0, id, id},
    };
    const std::vector<CandidateData> kRightCands = {
        {"いっかいって", "いっかい", "一回って", "一回", 0, id, id},
    };
    const std::vector<SegmentData> kSegmentData = {
        {"しゅう", kLeftCands},
        {"いっかいって", kRightCands},
    };
    const SegmentsData kSegments = {kSegmentData};

    Segments segments;
    MakeSegments(kSegments, &segments);

    // "周一回って" should NOT be promoted.
    EXPECT_FALSE(Rewrite(&segments));
    EXPECT_EQ(GetTopValue(segments), "週一回って") << segments.DebugString();
  }
}

}  // namespace
}  // namespace mozc
