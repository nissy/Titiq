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

#include "rewriter/user_segment_history_rewriter.h"

#include <sys/stat.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "absl/log/check.h"
#include "absl/random/random.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "base/clock.h"
#include "base/clock_mock.h"
#include "base/container/tuple.h"
#include "base/file_util.h"
#include "base/number_util.h"
#include "base/system_util.h"
#include "config/character_form_manager.h"
#include "config/config_handler.h"
#include "converter/attribute.h"
#include "converter/candidate.h"
#include "converter/inner_segment.h"
#include "converter/segments.h"
#include "data_manager/testing/mock_data_manager.h"
#include "dictionary/pos_group.h"
#include "dictionary/pos_matcher.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "request/conversion_request.h"
#include "request/request_test_util.h"
#include "rewriter/number_rewriter.h"
#include "storage/lru_storage_file.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"
#include "testing/test_peer.h"
#include "transliteration/transliteration.h"

namespace mozc {
namespace storage {

class LruStorageFileTestPeer : public testing::TestPeer<LruStorageFile> {
 public:
  explicit LruStorageFileTestPeer(LruStorageFile& file)
      : testing::TestPeer<LruStorageFile>(file) {}
  void Wait() { value_.checker_.Wait(); }
};

}  // namespace storage

class UserSegmentHistoryRewriterTestPeer
    : public testing::TestPeer<UserSegmentHistoryRewriter> {
 public:
  explicit UserSegmentHistoryRewriterTestPeer(
      UserSegmentHistoryRewriter& rewriter)
      : testing::TestPeer<UserSegmentHistoryRewriter>(rewriter) {}

  PEER_STATIC_METHOD(MakeLearningSegmentsFromInnerSegments);
  PEER_VARIABLE(storage_);
  void WaitForCheck() { storage::LruStorageFileTestPeer(value_.file_).Wait(); }
};

namespace {

using config::CharacterFormManager;
using config::Config;
using config::ConfigHandler;
using dictionary::PosGroup;
using dictionary::PosMatcher;
using ::testing::WithParamInterface;

constexpr size_t kCandidatesSize = 20;

void InitSegments(Segments* segments, size_t size, size_t candidate_size) {
  segments->Clear();
  for (size_t i = 0; i < size; ++i) {
    Segment* segment = segments->add_segment();
    CHECK(segment);
    segment->set_key(std::string("segment") +
                     std::to_string(static_cast<uint32_t>(i)));
    for (size_t j = 0; j < candidate_size; ++j) {
      converter::Candidate* c = segment->add_candidate();
      c->content_key = segment->key();
      c->content_value =
          std::string("candidate") + std::to_string(static_cast<uint32_t>(j));
      c->value = c->content_value;
      if (j == 0) {
        c->attributes |= converter::Attribute::BEST_CANDIDATE;
      }
    }
    CHECK_EQ(segment->candidates_size(), candidate_size);
  }
  CHECK_EQ(segments->segments_size(), size);
}

void InitSegments(Segments* segments, size_t size) {
  InitSegments(segments, size, kCandidatesSize);
}

void AppendCandidateSuffix(Segment* segment, size_t index,
                           const absl::string_view suffix, uint16_t lid,
                           uint16_t rid) {
  segment->set_key(absl::StrCat(segment->key(), suffix));
  absl::StrAppend(&segment->mutable_candidate(index)->value, suffix);
  segment->mutable_candidate(index)->lid = lid;
  segment->mutable_candidate(index)->rid = rid;
}

void AppendCandidateSuffixWithLid(Segment* segment, size_t index,
                                  const absl::string_view suffix,
                                  uint16_t lid) {
  // if lid == 0 and rid == 0, we assume that candidate is t13n.
  // we set 1 as rid to avoid this.
  AppendCandidateSuffix(segment, index, suffix, lid, 1);
}

class UserSegmentHistoryRewriterTest : public testing::TestWithTempUserProfile {
 protected:
  UserSegmentHistoryRewriterTest()
      : pos_matcher_(mock_data_manager_.GetPosMatcherData()),
        pos_group_(mock_data_manager_.GetPosGroupData()) {}

  void SetUp() override {
    request_ = std::make_unique<commands::Request>();
    config_ = std::make_unique<config::Config>();
    ConfigHandler::GetDefaultConfig(config_.get());
    for (int i = 0; i < config_->character_form_rules_size(); ++i) {
      Config::CharacterFormRule* rule =
          config_->mutable_character_form_rules(i);
      if (rule->group() == "0" || rule->group() == "A" ||
          rule->group() == "(){}[]") {
        rule->set_preedit_character_form(Config::HALF_WIDTH);
        rule->set_conversion_character_form(Config::HALF_WIDTH);
      }
    }
    CharacterFormManager::GetCharacterFormManager()->ReloadConfig(*config_);
    CharacterFormManager::GetCharacterFormManager()->ClearHistory();

    Clock::SetClockForUnitTest(nullptr);
  }

  void TearDown() override {
    CharacterFormManager::GetCharacterFormManager()->SetDefaultRule();
    CharacterFormManager::GetCharacterFormManager()->ClearHistory();
    std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
        CreateUserSegmentHistoryRewriter());
    rewriter->Clear();
  }

  const PosMatcher& pos_matcher() const { return pos_matcher_; }
  const PosGroup& pos_group() const { return pos_group_; }

  std::unique_ptr<NumberRewriter> CreateNumberRewriter() const {
    return make_unique_from_tuples<NumberRewriter>(
        mock_data_manager_.GetCounterSuffixSortedArray(), pos_matcher_);
  }

  std::unique_ptr<UserSegmentHistoryRewriter> CreateUserSegmentHistoryRewriter()
      const {
    return std::make_unique<UserSegmentHistoryRewriter>(pos_matcher_,
                                                        pos_group_);
  }

  void SetNumberForm(Config::CharacterForm form) {
    for (size_t i = 0; i < config_->character_form_rules_size(); ++i) {
      Config::CharacterFormRule* rule =
          config_->mutable_character_form_rules(i);
      if (rule->group() == "0") {
        rule->set_conversion_character_form(form);
      }
    }
    CharacterFormManager::GetCharacterFormManager()->ReloadConfig(*config_);
    EXPECT_EQ(CharacterFormManager::GetCharacterFormManager()
                  ->GetConversionCharacterForm("0"),
              form);
  }

  ConversionRequest CreateConversionRequest() const {
    return ConversionRequestBuilder()
        .SetConfig(*config_)
        .SetRequest(*request_)
        .Build();
  }

  std::unique_ptr<config::Config> config_;
  std::unique_ptr<commands::Request> request_;

 private:
  const testing::MockDataManager mock_data_manager_;
  const PosMatcher pos_matcher_;
  const PosGroup pos_group_;
};

TEST_F(UserSegmentHistoryRewriterTest, CreateFile) {
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());
  const std::string history_file =
      FileUtil::JoinPath(SystemUtil::GetUserProfileDirectory(), "/segment.db");
  EXPECT_OK(FileUtil::FileExists(history_file));
}

// The file cannot be read at the start, and can be read later (#492).
class UnreadableSegmentHistoryTest : public UserSegmentHistoryRewriterTest {
 protected:
  void SetUp() override {
    UserSegmentHistoryRewriterTest::SetUp();
    auto rewriter = CreateUserSegmentHistoryRewriter();
    rewriter->Clear();
    Learn(*rewriter, 2, 1);
    ASSERT_EQ(Top(*rewriter), "candidate2");
  }
  void TearDown() override {
    Allow();
    UserSegmentHistoryRewriterTest::TearDown();
  }

  void Block() { ASSERT_EQ(::chmod(path_.c_str(), 0), 0); }
  void Allow() { ::chmod(path_.c_str(), 0600); }

  static Segments Committed(int candidate, uint64_t revert_id) {
    Segments segments;
    InitSegments(&segments, 1);
    Segment* segment = segments.mutable_segment(0);
    segment->move_candidate(candidate, 0);
    segment->mutable_candidate(0)->attributes |= converter::Attribute::RERANKED;
    segment->mutable_candidate(0)->key = segment->key();
    segment->set_segment_type(Segment::FIXED_VALUE);
    segments.set_revert_id(revert_id);
    return segments;
  }
  void Learn(UserSegmentHistoryRewriter& rewriter, int candidate,
             uint64_t revert_id) {
    rewriter.Finish(CreateConversionRequest(), Committed(candidate, revert_id));
  }
  std::string Top(const UserSegmentHistoryRewriter& rewriter) {
    Segments segments;
    InitSegments(&segments, 1);
    rewriter.Rewrite(CreateConversionRequest(), &segments);
    return segments.segment(0).candidate(0).value;
  }
  // The first learning asks for the check, and is lost.
  void Recover(UserSegmentHistoryRewriter& rewriter) {
    Allow();
    Learn(rewriter, 7, 100);
    UserSegmentHistoryRewriterTestPeer(rewriter).WaitForCheck();
  }

  const std::string path_ =
      FileUtil::JoinPath(SystemUtil::GetUserProfileDirectory(), "segment.db");
  ClockMock later_{Clock::GetAbslTime() + absl::Minutes(10)};
};

TEST_F(UnreadableSegmentHistoryTest, LearningGoesOn) {
  Block();
  auto rewriter = CreateUserSegmentHistoryRewriter();
  EXPECT_EQ(Top(*rewriter), "candidate0");
  EXPECT_FALSE(rewriter->HasLearningRevert(100));
  Recover(*rewriter);
  EXPECT_FALSE(rewriter->HasLearningRevert(100));

  // Undo of the learning that opened the file leaves what was in it.
  Learn(*rewriter, 2, 3);
  EXPECT_EQ(Top(*rewriter), "candidate2");
  rewriter->Revert(Committed(2, 3), /*revert_all=*/true);
  EXPECT_EQ(Top(*rewriter), "candidate2");
  Learn(*rewriter, 4, 4);
  rewriter->Revert(Committed(4, 4), /*revert_all=*/true);
  EXPECT_EQ(Top(*rewriter), "candidate2");
  rewriter.reset();
  EXPECT_EQ(Top(*CreateUserSegmentHistoryRewriter()), "candidate2");
}

TEST_F(UnreadableSegmentHistoryTest, DeletedRecordDoesNotComeBack) {
  enum When { kNextLearning, kEnd, kReplaced };
  for (const When when : {kNextLearning, kEnd, kReplaced}) {
    SCOPED_TRACE(when);
    Allow();
    {
      auto rewriter = CreateUserSegmentHistoryRewriter();
      rewriter->Clear();
      Learn(*rewriter, 2, 1);
    }
    Block();
    auto rewriter = CreateUserSegmentHistoryRewriter();
    EXPECT_FALSE(rewriter->ClearHistoryEntry(Committed(2, 0), 0, 0));
    switch (when) {
      case kNextLearning:
        UserSegmentHistoryRewriterTestPeer(*rewriter).WaitForCheck();
        Clock::SetClockForUnitTest(&later_);
        Recover(*rewriter);
        Learn(*rewriter, 0, 5);
        EXPECT_EQ(Top(*rewriter), "candidate0");
        // It can be learned again.
        later_.Advance(absl::Seconds(1));
        Learn(*rewriter, 2, 6);
        EXPECT_EQ(Top(*rewriter), "candidate2");
        rewriter->ClearHistoryEntry(Committed(2, 0), 0, 0);
        Clock::SetClockForUnitTest(nullptr);
        break;
      case kEnd:
        Allow();
        break;
      case kReplaced: {
        Allow();
        auto next = CreateUserSegmentHistoryRewriter();
        next->TakeOver(*rewriter);
        EXPECT_EQ(Top(*next), "candidate0");
        break;
      }
    }
    rewriter.reset();
    EXPECT_EQ(Top(*CreateUserSegmentHistoryRewriter()), "candidate0");
  }
}

TEST_F(UnreadableSegmentHistoryTest, ClearedRecordsDoNotComeBack) {
  Block();
  auto rewriter = CreateUserSegmentHistoryRewriter();
  EXPECT_TRUE(rewriter->Clear());
  Learn(*rewriter, 3, 2);
  EXPECT_EQ(Top(*rewriter), "candidate3");
  rewriter.reset();
  EXPECT_EQ(Top(*CreateUserSegmentHistoryRewriter()), "candidate3");
}

TEST_F(UserSegmentHistoryRewriterTest, InvalidInputsTest) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());
  segments.Clear();

  const ConversionRequest convreq = CreateConversionRequest();
  EXPECT_FALSE(rewriter->Rewrite(convreq, &segments));
  rewriter->Finish(convreq, segments);
}

// A directory in the place of the file: it can be neither opened nor made.
TEST_F(UserSegmentHistoryRewriterTest, WorksWithoutItsFile) {
  const std::string path =
      FileUtil::JoinPath(SystemUtil::GetUserProfileDirectory(), "segment.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(path));
  ASSERT_OK(FileUtil::CreateDirectory(path));
  for (int start = 0; start < 2; ++start) {
    SCOPED_TRACE(start);
    std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
        CreateUserSegmentHistoryRewriter());
    const ConversionRequest convreq = CreateConversionRequest();
    Segments segments;
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    EXPECT_FALSE(rewriter->ClearHistoryEntry(segments, 0, 0));
    rewriter->Revert(segments);
    InitSegments(&segments, 1);
    EXPECT_FALSE(rewriter->Rewrite(convreq, &segments));
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
    rewriter->Clear();
  }
  ASSERT_OK(FileUtil::RemoveDirectory(path));

  // The next start can make the file, and the one after reads it.
  for (const bool learn : {true, false}) {
    SCOPED_TRACE(learn);
    std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
        CreateUserSegmentHistoryRewriter());
    const ConversionRequest convreq = CreateConversionRequest();
    Segments segments;
    InitSegments(&segments, 1);
    if (learn) {
      segments.mutable_segment(0)->move_candidate(2, 0);
      segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
          converter::Attribute::RERANKED;
      segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
      rewriter->Finish(convreq, segments);
    } else {
      EXPECT_TRUE(rewriter->Rewrite(convreq, &segments));
      EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    }
  }
}

TEST_F(UserSegmentHistoryRewriterTest, IncognitoModeTest) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  {
    config_->set_incognito_mode(false);
    const ConversionRequest convreq1 = CreateConversionRequest();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq1, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq1, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");

    config_->set_incognito_mode(true);
    InitSegments(&segments, 1);
    const ConversionRequest convreq2 = CreateConversionRequest();
    rewriter->Rewrite(convreq2, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
  }

  {
    rewriter->Clear();  // clear history
    config_->set_incognito_mode(true);
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, ConfigTest) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  {
    config_->set_history_learning_level(Config::DEFAULT_HISTORY);
    const ConversionRequest convreq1 = CreateConversionRequest();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq1, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq1, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");

    config_->set_history_learning_level(Config::NO_HISTORY);
    const ConversionRequest convreq2 = CreateConversionRequest();
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq2, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");

    config_->set_history_learning_level(Config::READ_ONLY);
    const ConversionRequest convreq3 = CreateConversionRequest();
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq3, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
  }

  {
    config_->set_history_learning_level(Config::NO_HISTORY);
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, DisableTest) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());
  const ConversionRequest convreq_hist_true =
      ConversionRequestBuilder()
          .SetConfig(*config_)
          .SetRequest(*request_)
          .SetOptions({.enable_user_history_for_conversion = true})
          .Build();
  const ConversionRequest convreq_hist_false =
      ConversionRequestBuilder()
          .SetConfig(*config_)
          .SetRequest(*request_)
          .SetOptions({.enable_user_history_for_conversion = false})
          .Build();

  {
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq_hist_true, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq_hist_true, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");

    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq_hist_false, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");

    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq_hist_true, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
  }

  {
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq_hist_false, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq_hist_false, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
  }
}

TEST_F(UserSegmentHistoryRewriterTest,
       ClearHistoryEntryUsesSelectedCandidateIndex) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());
  rewriter->Clear();
  const ConversionRequest convreq = CreateConversionRequest();

  auto set_candidate_keys = [](Segments* segments) {
    for (Segment& segment : segments->conversion_segments()) {
      for (size_t i = 0; i < segment.candidates_size(); ++i) {
        segment.mutable_candidate(i)->key = segment.key();
      }
    }
  };

  InitSegments(&segments, 1);
  set_candidate_keys(&segments);
  segments.mutable_segment(0)->move_candidate(2, 0);
  segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
      converter::Attribute::RERANKED;
  segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  rewriter->Finish(convreq, segments);

  InitSegments(&segments, 1);
  set_candidate_keys(&segments);
  ASSERT_TRUE(rewriter->Rewrite(convreq, &segments));
  ASSERT_EQ(segments.segment(0).candidate(0).value, "candidate2");
  ASSERT_EQ(segments.segment(0).candidate(1).value, "candidate0");

  // candidate1 has no learned entry. The old implementation incorrectly used
  // candidate(0) here and would delete candidate2's history.
  EXPECT_FALSE(rewriter->ClearHistoryEntry(segments, 0, 1));

  InitSegments(&segments, 1);
  set_candidate_keys(&segments);
  rewriter->Rewrite(convreq, &segments);
  EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");

  EXPECT_TRUE(rewriter->ClearHistoryEntry(segments, 0, 0));
  InitSegments(&segments, 1);
  set_candidate_keys(&segments);
  rewriter->Rewrite(convreq, &segments);
  EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
}

// The separately validated suggestion view must teach legacy segment history
// the complete native conversion key, not the user's incomplete typed prefix.
// This test uses the real UserSegmentHistoryRewriter storage and Rewrite path.
TEST_F(UserSegmentHistoryRewriterTest,
       VerifiedSuggestionLearningViewUsesCompleteReading) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const ConversionRequest request = CreateConversionRequest();

  Segments committed;
  InitSegments(&committed, 1);
  committed.mutable_segment(0)->set_key("segment");  // Typed prefix.
  committed.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  committed.set_revert_id(701);

  Segments learning;
  InitSegments(&learning, 1);  // Full key is "segment0".
  learning.mutable_segment(0)->move_candidate(2, 0);
  learning.mutable_segment(0)->mutable_candidate(0)->attributes |=
      converter::Attribute::RERANKED;
  learning.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  learning.set_revert_id(committed.revert_id());

  rewriter->FinishWithSuggestionLearningSegments(request, committed, &learning);

  Segments full_key_probe;
  InitSegments(&full_key_probe, 1);
  EXPECT_TRUE(rewriter->Rewrite(request, &full_key_probe));
  EXPECT_EQ(full_key_probe.segment(0).candidate(0).value, "candidate2");

  Segments typed_prefix_probe;
  InitSegments(&typed_prefix_probe, 1);
  typed_prefix_probe.mutable_segment(0)->set_key("segment");
  for (converter::Candidate* candidate :
       typed_prefix_probe.mutable_segment(0)->candidates()) {
    candidate->content_key = "segment";
  }
  EXPECT_FALSE(rewriter->Rewrite(request, &typed_prefix_probe));
  EXPECT_EQ(typed_prefix_probe.segment(0).candidate(0).value, "candidate0");
}

// Ordinary Mozc undo retains its existing deferred-revert semantics. The
// verified suggestion view must share the original commit's revert ID so that
// its new full-reading feature keys are removed by that existing pathway.
TEST_F(UserSegmentHistoryRewriterTest,
       VerifiedSuggestionLearningViewUsesOriginalUndoIdentity) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const ConversionRequest request = CreateConversionRequest();

  Segments committed;
  InitSegments(&committed, 1);
  committed.mutable_segment(0)->set_key("segment");
  committed.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  committed.set_revert_id(702);

  Segments learning;
  InitSegments(&learning, 1);
  learning.mutable_segment(0)->move_candidate(2, 0);
  learning.mutable_segment(0)->mutable_candidate(0)->attributes |=
      converter::Attribute::RERANKED;
  learning.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  learning.set_revert_id(committed.revert_id());
  rewriter->FinishWithSuggestionLearningSegments(request, committed, &learning);

  Segments before_undo;
  InitSegments(&before_undo, 1);
  EXPECT_TRUE(rewriter->Rewrite(request, &before_undo));
  EXPECT_EQ(before_undo.segment(0).candidate(0).value, "candidate2");

  // This schedules the normal deferred revert, and the following Rewrite
  // applies it with empty preceding_text (the committed text was removed).
  rewriter->Revert(committed);
  Segments after_undo;
  InitSegments(&after_undo, 1);
  rewriter->Rewrite(request, &after_undo);
  EXPECT_EQ(after_undo.segment(0).candidate(0).value, "candidate0");
}

// A conversion made only to look at its result (Zenz's check) leaves an
// undo's deferred delete for the next ordinary conversion.
TEST_F(UserSegmentHistoryRewriterTest, CheckConversionKeepsPendingRevert) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const ConversionRequest request = CreateConversionRequest();
  ConversionRequest::Options check_options = request.options();
  check_options.without_side_effects = true;
  const ConversionRequest check_request = ConversionRequestBuilder()
                                              .SetConversionRequestView(request)
                                              .SetOptions(check_options)
                                              .Build();

  Segments committed;
  InitSegments(&committed, 1);
  committed.mutable_segment(0)->move_candidate(2, 0);
  committed.mutable_segment(0)->mutable_candidate(0)->attributes |=
      converter::Attribute::RERANKED;
  committed.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  committed.set_revert_id(704);
  rewriter->Finish(request, committed);
  rewriter->Revert(committed);

  Segments check;
  InitSegments(&check, 1);
  rewriter->Rewrite(check_request, &check);
  // The deferred delete has not run.
  EXPECT_EQ(check.segment(0).candidate(0).value, "candidate2");

  commands::Context private_context;
  private_context.set_is_private_input(true);
  const ConversionRequest private_request =
      ConversionRequestBuilder()
          .SetConversionRequestView(request)
          .SetContextView(private_context)
          .Build();
  for (int lookup = 0; lookup < 2; ++lookup) {
    Segments private_conversion;
    InitSegments(&private_conversion, 1);
    rewriter->Rewrite(private_request, &private_conversion);
    EXPECT_EQ(private_conversion.segment(0).candidate(0).value, "candidate2");
  }

  Segments ordinary;
  InitSegments(&ordinary, 1);
  rewriter->Rewrite(request, &ordinary);
  EXPECT_EQ(ordinary.segment(0).candidate(0).value, "candidate0");
}

// A suggestion with reverse-resolved native boundaries must learn the local
// selections as one transaction. An undo of that one commit removes both
// locally learned preferences using the original revert ID.
TEST_F(UserSegmentHistoryRewriterTest,
       VerifiedSuggestionMultiSegmentLearningAndUndoAreOneTransaction) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const ConversionRequest request = CreateConversionRequest();

  Segments committed;
  InitSegments(&committed, 1);
  committed.mutable_segment(0)->set_key("segment");  // Typed prefix.
  committed.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  committed.set_revert_id(703);

  Segments learning;
  InitSegments(&learning, 2);  // Full native keys: segment0, segment1.
  learning.set_revert_id(committed.revert_id());
  for (size_t i = 0; i < 2; ++i) {
    Segment* segment = learning.mutable_segment(i);
    segment->move_candidate(static_cast<int>(i + 2), 0);
    segment->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segment->set_segment_type(Segment::FIXED_VALUE);
  }

  rewriter->FinishWithSuggestionLearningSegments(request, committed, &learning);
  Segments probe;
  InitSegments(&probe, 2);
  rewriter->Rewrite(request, &probe);
  EXPECT_EQ(probe.segment(0).candidate(0).value, "candidate2");
  EXPECT_EQ(probe.segment(1).candidate(0).value, "candidate3");

  rewriter->Revert(committed);
  InitSegments(&probe, 2);
  rewriter->Rewrite(request, &probe);
  EXPECT_EQ(probe.segment(0).candidate(0).value, "candidate0");
  EXPECT_EQ(probe.segment(1).candidate(0).value, "candidate0");
}

// No Rewrite between undo and recommit: the old deferred delete must run
// BEFORE recording the new preference, rather than removing it afterward.
TEST_F(UserSegmentHistoryRewriterTest,
       VerifiedSuggestionUndoThenImmediateRecommitKeepsNewPreference) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const ConversionRequest request = CreateConversionRequest();

  auto make_commit = [](int candidate_index, uint64_t revert_id) {
    Segments result;
    InitSegments(&result, 1);
    result.mutable_segment(0)->move_candidate(candidate_index, 0);
    result.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    result.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    result.set_revert_id(revert_id);
    return result;
  };

  Segments old_commit = make_commit(2, 91001);
  rewriter->Finish(request, old_commit);
  rewriter->Revert(old_commit);  // Deferred; no intervening Rewrite.

  Segments new_commit = make_commit(3, 91002);
  rewriter->Finish(request, new_commit);

  Segments result;
  InitSegments(&result, 1);
  rewriter->Rewrite(request, &result);
  EXPECT_EQ(result.segment(0).candidate(0).value, "candidate3");

  rewriter->Revert(new_commit);
  InitSegments(&result, 1);
  rewriter->Rewrite(request, &result);
  EXPECT_EQ(result.segment(0).candidate(0).value, "candidate0");
}

// At capacity the oldest field can still report surviving text. Beyond
// capacity it loses that opportunity, just as if the field had closed.
TEST_F(UserSegmentHistoryRewriterTest,
       EvictionFinishesOnlyTheOldestPendingUndo) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  const auto make_segments = [](int index) {
    Segments segments;
    InitSegments(&segments, 1);
    Segment* segment = segments.mutable_segment(0);
    segment->set_key(absl::StrCat("segment", index));
    for (size_t j = 0; j < segment->candidates_size(); ++j) {
      auto* candidate = segment->mutable_candidate(j);
      candidate->key = candidate->content_key = segment->key();
    }
    return segments;
  };
  // A separate field may observe the ranking without resolving any undo.
  const auto top = [&](int index) {
    Segments probe = make_segments(index);
    rewriter->Rewrite(CreateConversionRequest(), &probe);
    return probe.segment(0).candidate(0).value;
  };
  enum class Later {
    kNone,
    kRecommit,
    kRecommitSecond,
    kDelete,
    kDeleteSecond,
    kDeleteBeforeUndo
  };
  for (const int count : {16, 17}) {
    for (const Later later :
         {Later::kNone, Later::kRecommit, Later::kRecommitSecond,
          Later::kDelete, Later::kDeleteSecond, Later::kDeleteBeforeUndo}) {
      SCOPED_TRACE(
          absl::StrCat("count=", count, " later=", static_cast<int>(later)));
      const bool recommit_second = later == Later::kRecommitSecond;
      const bool delete_second =
          later == Later::kDeleteSecond || later == Later::kDeleteBeforeUndo;
      const bool second = recommit_second || delete_second;
      rewriter->Clear();
      for (int i = 0; i < count; ++i) {
        const auto request = ConversionRequestBuilder(
                                 i + 1, commands::Context::default_instance())
                                 .SetConfig(*config_)
                                 .SetRequest(*request_)
                                 .Build();
        Segments chosen = make_segments(i);
        Segment* segment = chosen.mutable_segment(0);
        segment->move_candidate(2, 0);
        segment->set_segment_type(Segment::FIXED_VALUE);
        segment->mutable_candidate(0)->attributes |=
            converter::Attribute::RERANKED;
        chosen.set_revert_id(101 + i);
        rewriter->Finish(request, chosen);
        ASSERT_TRUE(rewriter->HasLearningRevert(chosen.revert_id()));
        if (i == 1 && later == Later::kDeleteBeforeUndo) {
          ASSERT_TRUE(rewriter->ClearHistoryEntry(chosen, 0, 0));
          rewriter->Revert(chosen);
          continue;
        }
        rewriter->Revert(chosen);
        if (i != (second ? 1 : 0)) continue;
        ASSERT_EQ(top(i), "candidate2");
        if (later == Later::kRecommit || recommit_second) {
          chosen.set_revert_id(200);
          rewriter->Finish(CreateConversionRequest(), chosen);
        } else if (later == Later::kDelete || delete_second) {
          ASSERT_TRUE(rewriter->ClearHistoryEntry(chosen, 0, 0));
          ASSERT_EQ(top(i), "candidate0");
        }
      }
      const bool retained = later == Later::kRecommit;
      // Replacing or deleting every key of the second field frees its slot, so
      // even the seventeenth field must leave the first undo pending.
      EXPECT_EQ(top(0),
                retained || second || (count == 16 && later == Later::kNone)
                    ? "candidate2"
                    : "candidate0");
      rewriter->EndLearningContext(1, LearningEnd::kNow);
      EXPECT_EQ(top(0), retained ? "candidate2" : "candidate0");
      EXPECT_EQ(top(1), delete_second ? "candidate0" : "candidate2");
      rewriter->EndLearningContext(2, LearningEnd::kNow);
      EXPECT_EQ(top(1), recommit_second ? "candidate2" : "candidate0");
    }
  }
}

// A field that ended under protection (#483): the undo is finished by the next
// request that may write, whoever it belongs to, and never before.
TEST_F(UserSegmentHistoryRewriterTest, EndUnderProtectionWaitsForAnyWrite) {
  enum class Then {
    kLookup,
    kProtectedLookup,
    kLearnedAgain,
    kDeleted,
    kNewEngine
  };
  for (const Then then :
       {Then::kLookup, Then::kProtectedLookup, Then::kLearnedAgain,
        Then::kDeleted, Then::kNewEngine}) {
    SCOPED_TRACE(static_cast<int>(then));
    auto rewriter = CreateUserSegmentHistoryRewriter();
    rewriter->Clear();
    commands::Context left;
    // Still there, but no text can speak for a field that ended.
    left.set_preceding_text("candidate2");
    commands::Context hidden;
    hidden.set_is_private_input(true);
    const auto request = [&](uint64_t owner, const commands::Context& context) {
      return ConversionRequestBuilder(owner, context)
          .SetConfig(*config_)
          .SetRequest(*request_)
          .Build();
    };
    const auto top = [&](const commands::Context& context) {
      Segments probe;
      InitSegments(&probe, 1);
      rewriter->Rewrite(request(1000, context), &probe);
      return probe.segment(0).candidate(0).value;
    };
    const auto commit = [&](uint64_t owner) {
      Segments chosen;
      InitSegments(&chosen, 1);
      Segment* segment = chosen.mutable_segment(0);
      for (size_t i = 0; i < segment->candidates_size(); ++i) {
        segment->mutable_candidate(i)->key = segment->key();
      }
      segment->move_candidate(2, 0);
      segment->set_segment_type(Segment::FIXED_VALUE);
      segment->mutable_candidate(0)->attributes |=
          converter::Attribute::RERANKED;
      chosen.set_revert_id(owner);
      rewriter->Finish(request(owner, left), chosen);
      return chosen;
    };
    const Segments chosen = commit(1);
    rewriter->Revert(chosen);
    rewriter->EndLearningContext(1, LearningEnd::kWhenAllowed);
    ASSERT_EQ(top(hidden), "candidate2");
    switch (then) {
      case Then::kLookup:
        EXPECT_EQ(top(left), "candidate0");
        break;
      case Then::kProtectedLookup:
        EXPECT_EQ(top(hidden), "candidate2");
        EXPECT_EQ(top(left), "candidate0");
        break;
      case Then::kLearnedAgain:
        commit(2);
        EXPECT_EQ(top(left), "candidate2");
        break;
      case Then::kDeleted:
        ASSERT_TRUE(rewriter->ClearHistoryEntry(chosen, 0, 0));
        commit(2);
        EXPECT_EQ(top(left), "candidate2");
        break;
      case Then::kNewEngine: {
        auto next = CreateUserSegmentHistoryRewriter();
        next->TakeOver(*rewriter);
        rewriter = std::move(next);
        EXPECT_EQ(top(hidden), "candidate2");
        EXPECT_EQ(top(left), "candidate0");
        break;
      }
    }
  }
}

TEST_F(UserSegmentHistoryRewriterTest, LaterAutomaticCommitKeepsPreference) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  const auto owner = CreateConversionRequest();
  const auto other =
      ConversionRequestBuilder(42, commands::Context::default_instance())
          .SetConfig(*config_)
          .SetRequest(*request_)
          .Build();
  for (const bool reaffirm : {false, true}) {
    SCOPED_TRACE(reaffirm);
    rewriter->Clear();
    Segments chosen;
    InitSegments(&chosen, 1);
    auto* segment = chosen.mutable_segment(0);
    segment->move_candidate(2, 0);
    segment->set_segment_type(Segment::FIXED_VALUE);
    auto* top = segment->mutable_candidate(0);
    top->attributes |= converter::Attribute::RERANKED;
    chosen.set_revert_id(101);
    rewriter->Finish(owner, chosen);
    ASSERT_TRUE(rewriter->HasLearningRevert(101));
    rewriter->Revert(chosen);
    if (reaffirm) {
      top->attributes &= ~converter::Attribute::RERANKED;
      chosen.set_revert_id(102);
      rewriter->Finish(other, chosen);
    }
    Segments probe;
    InitSegments(&probe, 1);
    rewriter->Rewrite(owner, &probe);
    EXPECT_EQ(probe.segment(0).candidate(0).value,
              reaffirm ? "candidate2" : "candidate0");
  }
}

TEST_F(UserSegmentHistoryRewriterTest,
       CancelOnlyNewPreferencesWithoutUsingText) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const ConversionRequest request = CreateConversionRequest();
  const auto make_commit = [](int index, uint64_t id) {
    Segments segments;
    InitSegments(&segments, 1);
    Segment* segment = segments.mutable_segment(0);
    segment->move_candidate(index, 0);
    segment->mutable_candidate(0)->attributes |= converter::Attribute::RERANKED;
    segment->set_segment_type(Segment::FIXED_VALUE);
    segments.set_revert_id(id);
    return segments;
  };

  const auto earlier = make_commit(2, 101);
  rewriter->Finish(request, earlier);
  EXPECT_TRUE(rewriter->HasLearningRevert(earlier.revert_id()));
  const auto same_preference = make_commit(2, 102);
  rewriter->Finish(request, same_preference);
  EXPECT_FALSE(rewriter->HasLearningRevert(same_preference.revert_id()));
  EXPECT_FALSE(rewriter->HasLearningRevert(earlier.revert_id()));
  rewriter->Revert(earlier, /*revert_all=*/true);
  rewriter->Revert(same_preference, /*revert_all=*/true);
  const auto changed = make_commit(3, 103);
  rewriter->Finish(request, changed);
  EXPECT_TRUE(rewriter->HasLearningRevert(changed.revert_id()));
  rewriter->Revert(changed, /*revert_all=*/true);
  EXPECT_FALSE(rewriter->HasLearningRevert(changed.revert_id()));

  commands::Context unchanged_text;
  unchanged_text.set_preceding_text("candidate3");
  const auto next = ConversionRequestBuilder()
                        .SetConversionRequestView(request)
                        .SetContextView(unchanged_text)
                        .Build();
  Segments probe;
  InitSegments(&probe, 1);
  rewriter->Rewrite(next, &probe);
  EXPECT_EQ(probe.segment(0).candidate(0).value, "candidate2");
  rewriter->Clear();
  EXPECT_FALSE(rewriter->HasLearningRevert(earlier.revert_id()));
}

// The verification probe must see history AFTER a pending undo. Otherwise an
// undone preference can incorrectly appear to be the already displayed top.
TEST_F(UserSegmentHistoryRewriterTest,
       VerifiedSuggestionProbeFlushesPendingUndoBeforeRanking) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const ConversionRequest request = CreateConversionRequest();

  Segments old_commit;
  InitSegments(&old_commit, 1);
  old_commit.mutable_segment(0)->move_candidate(2, 0);
  old_commit.mutable_segment(0)->mutable_candidate(0)->attributes |=
      converter::Attribute::RERANKED;
  old_commit.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  old_commit.set_revert_id(91003);
  rewriter->Finish(request, old_commit);
  rewriter->Revert(old_commit);
  rewriter->PrepareForSuggestionLearning(request);

  // This Rewrite should no longer see the old preference even though no
  // ordinary Rewrite happened between Undo and the preparation call.
  Segments after_undo;
  InitSegments(&after_undo, 1);
  rewriter->Rewrite(request, &after_undo);
  EXPECT_EQ(after_undo.segment(0).candidate(0).value, "candidate0");
}

TEST_F(UserSegmentHistoryRewriterTest, HistoryMatchIsIndependentOfPromotion) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const ConversionRequest request = CreateConversionRequest();
  Segments segments;
  InitSegments(&segments, 1);
  Segment* learned = segments.mutable_segment(0);
  learned->move_candidate(2, 0);
  learned->mutable_candidate(0)->attributes |= converter::Attribute::RERANKED;
  learned->set_segment_type(Segment::FIXED_VALUE);
  rewriter->Finish(request, segments);

  for (bool already_first : {true, false}) {
    SCOPED_TRACE(already_first);
    InitSegments(&segments, 1);
    Segment* segment = segments.mutable_segment(0);
    if (already_first) {
      segment->mutable_candidate(0)->attributes &=
          ~converter::Attribute::BEST_CANDIDATE;
      segment->move_candidate(2, 0);
    }
    ASSERT_TRUE(rewriter->Rewrite(request, &segments));
    const auto& top = segment->candidate(0);
    EXPECT_EQ(top.value, "candidate2");
    EXPECT_TRUE(top.segment_history_match);
    EXPECT_TRUE(top.attributes & converter::Attribute::BEST_CANDIDATE);
    constexpr auto kPromoted =
        converter::Attribute::USER_SEGMENT_HISTORY_REWRITER;
    EXPECT_EQ((top.attributes & kPromoted) != 0, !already_first);
    EXPECT_EQ(segment->candidate(1).value, "candidate0");
    EXPECT_FALSE(segment->candidate(1).segment_history_match);
    EXPECT_FALSE(segment->candidate(1).attributes & kPromoted);
  }

  // Reusing candidates with history disabled must discard the previous hit.
  segments.mutable_segment(0)->add_meta_candidate()->segment_history_match =
      true;
  config_->set_incognito_mode(true);
  EXPECT_FALSE(rewriter->Rewrite(CreateConversionRequest(), &segments));
  EXPECT_FALSE(segments.segment(0).candidate(0).segment_history_match);
  EXPECT_FALSE(segments.segment(0).candidate(-1).segment_history_match);
}

using Choice = ConversionOptions::Choice;

ConversionRequest ChoiceRequest(const ConversionRequest& request,
                                Choice choice) {
  return ConversionRequestBuilder()
      .SetConversionRequestView(request)
      .SetOptions({.conversion_choice = choice})
      .Build();
}

// The previous committed text is a HISTORY segment. The selectable word
// belongs to the new conversion, including when its spelling is already first.
Segments ChoiceSegments(absl::string_view previous = "新しい",
                        absl::string_view reading = "きかい",
                        absl::string_view spelling = "機会") {
  Segments segments;
  const auto add = [&](absl::string_view key, absl::string_view value) {
    Segment* segment = segments.add_segment();
    segment->set_key(key);
    auto* candidate = segment->add_candidate();
    candidate->key = candidate->content_key = std::string(key);
    candidate->value = candidate->content_value = std::string(value);
    return segment;
  };
  if (!previous.empty()) {
    add(previous, previous)->set_segment_type(Segment::HISTORY);
  }
  add(reading, spelling);
  return segments;
}

void FixChoice(Segments* segments) {
  auto* segment = segments->mutable_conversion_segment(0);
  segment->set_segment_type(Segment::FIXED_VALUE);
  segment->mutable_candidate(0)->attributes |= converter::Attribute::RERANKED;
  segments->set_revert_id(427);
}

TEST_F(UserSegmentHistoryRewriterTest, ConfirmedSurfaceOnlyAppliesInContext) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const auto request = CreateConversionRequest();
  const auto selected = ChoiceRequest(request, Choice::kReplaced);
  auto hair = ChoiceSegments("頭の", "かみ", "髪");
  FixChoice(&hair);
  rewriter->Finish(selected, hair);
  auto paper = ChoiceSegments("印刷する", "かみ", "紙");
  paper.set_revert_id(428);
  auto* part = paper.mutable_conversion_segment(0);
  part->set_segment_type(Segment::FIXED_VALUE);
  auto* row = part->mutable_candidate(0);
  row->attributes = converter::Attribute::NO_LEARNING;
  const auto probe = [&](absl::string_view left) {
    auto text = ChoiceSegments(left, "かみ", "上");
    for (const char* spelling : {"紙", "髪"}) {
      auto* candidate = text.mutable_conversion_segment(0)->add_candidate();
      candidate->key = candidate->content_key = "かみ";
      candidate->value = candidate->content_value = spelling;
    }
    rewriter->Rewrite(request, &text);
    return text;
  };
  auto first = [&](absl::string_view left) {
    return probe(left).conversion_segment(0).candidate(0).value;
  };
  rewriter->Finish(selected, paper);
  EXPECT_EQ(first("印刷する"), "髪");
  row->automatic_surface = true;
  commands::Context context;
  context.set_is_private_input(true);
  rewriter->Finish(ConversionRequestBuilder()
                       .SetConversionRequestView(selected)
                       .SetContext(context)
                       .Build(),
                   paper);
  EXPECT_EQ(first("印刷する"), "髪");
  context.clear_is_private_input();
  context.set_preceding_text("異なる前文");
  rewriter->Finish(ConversionRequestBuilder()
                       .SetConversionRequestView(selected)
                       .SetContext(context)
                       .Build(),
                   paper);
  EXPECT_EQ(first("印刷する"), "髪");
  rewriter->Finish(ChoiceRequest(request, Choice::kAccepted), paper);
  EXPECT_EQ(first("印刷する"), "髪");
  rewriter->Finish(selected, paper);
  auto chosen = probe("印刷する");
  EXPECT_EQ(chosen.conversion_segment(0).candidate(0).value, "紙");
  EXPECT_TRUE(chosen.MatchesContextualChoice());
  EXPECT_EQ(first("頭の"), "髪");
  EXPECT_EQ(first("別の"), "髪");
  EXPECT_EQ(first(""), "髪");
  rewriter->Revert(paper, /*revert_all=*/true);
  EXPECT_EQ(first("印刷する"), "髪");
  paper.set_revert_id(429);
  rewriter->Finish(selected, paper);
  ASSERT_TRUE(rewriter->ClearHistoryEntry(chosen, 1, 0));
  EXPECT_EQ(first("印刷する"), "髪");
  EXPECT_TRUE(probe("頭の").MatchesContextualChoice());
}

TEST_F(UserSegmentHistoryRewriterTest,
       ConfirmedSurfaceDoesNotEnableOtherHistory) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const auto request = CreateConversionRequest();
  auto ordinary = ChoiceSegments("前", "かみ", "髪");
  ordinary.set_revert_id(1);
  ordinary.mutable_conversion_segment(0)->set_segment_type(
      Segment::FIXED_VALUE);
  rewriter->Finish(ChoiceRequest(request, Choice::kAccepted), ordinary);
  auto paper = ChoiceSegments("Ａ", "かみ", "紙");
  paper.set_revert_id(2);
  auto* part = paper.mutable_conversion_segment(0);
  part->set_segment_type(Segment::FIXED_VALUE);
  auto* row = part->mutable_candidate(0);
  row->attributes = converter::Attribute::NO_LEARNING;
  row->automatic_surface = true;
  auto probe = [&](absl::string_view left) {
    auto text = ChoiceSegments(left, "かみ", "上");
    for (const char* spelling : {"紙", "髪"}) {
      auto* candidate = text.mutable_conversion_segment(0)->add_candidate();
      candidate->key = candidate->content_key = "かみ";
      candidate->value = candidate->content_value = spelling;
    }
    rewriter->Rewrite(request, &text);
    return text.conversion_segment(0).candidate(0).value;
  };
  ASSERT_EQ(probe("A"), "上");
  rewriter->Finish(ChoiceRequest(request, Choice::kReplaced), paper);
  EXPECT_EQ(probe("Ａ"), "紙");
  EXPECT_EQ(probe("A"), "上");
  EXPECT_EQ(probe(""), "上");
  rewriter->Revert(paper, /*revert_all=*/true);
  EXPECT_EQ(probe("Ａ"), "上");
  EXPECT_EQ(probe(""), "上");
}

TEST_F(UserSegmentHistoryRewriterTest, ContextualChoiceRequiresExactMatch) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const auto request = CreateConversionRequest();
  const auto selected = ChoiceRequest(request, Choice::kReplaced);
  Segments committed = ChoiceSegments();
  FixChoice(&committed);
  rewriter->Finish(selected, committed);
  rewriter.reset();
  rewriter = CreateUserSegmentHistoryRewriter();

  Segments same = ChoiceSegments();
  rewriter->Rewrite(request, &same);
  const auto& top = same.conversion_segment(0).candidate(0);
  ASSERT_TRUE(same.MatchesContextualChoice());
  EXPECT_FALSE(top.attributes &
               converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);
  // A later rewriter can replace the winner without redoing the lookup.
  auto* winner = same.mutable_conversion_segment(0)->mutable_candidate(0);
  winner->value = "機械";
  EXPECT_FALSE(same.MatchesContextualChoice());
  winner->value = "機会";
  winner->key = "きかあ";
  EXPECT_FALSE(same.MatchesContextualChoice());
  winner->key = "きかい";

  const auto miss = [&](Segments probe) {
    rewriter->Rewrite(request, &probe);
    EXPECT_FALSE(probe.MatchesContextualChoice());
  };
  miss(ChoiceSegments(""));
  miss(ChoiceSegments("この新しい"));
  Segments changed_text = ChoiceSegments();
  changed_text.mutable_segment(0)->mutable_candidate(0)->value = "新たな";
  miss(changed_text);
  miss(ChoiceSegments("新しい", "きかいに"));
  miss(ChoiceSegments("新しい", "きかい", "機械"));
  Segments corrected = ChoiceSegments();
  corrected.mutable_conversion_segment(0)->mutable_candidate(0)->key = "きかあ";
  miss(corrected);
  Segments longer = ChoiceSegments();
  longer.add_segment()->set_key("を");
  longer.mutable_conversion_segment(1)->add_candidate()->value = "を";
  miss(longer);

  auto options = request.options();
  options.enable_user_history_for_conversion = false;
  const auto disabled = ConversionRequestBuilder()
                            .SetConversionRequestView(request)
                            .SetOptions(options)
                            .Build();
  rewriter->Rewrite(request, &same);
  ASSERT_TRUE(same.MatchesContextualChoice());
  rewriter->Rewrite(disabled, &same);
  EXPECT_FALSE(same.MatchesContextualChoice());

  Segments other = ChoiceSegments("別の");
  rewriter->ClearHistoryEntry(other, 1, 0);
  same = ChoiceSegments();
  rewriter->Rewrite(request, &same);
  ASSERT_TRUE(same.MatchesContextualChoice());
  EXPECT_TRUE(rewriter->ClearHistoryEntry(same, 1, 0));
  miss(ChoiceSegments());
  rewriter->Finish(selected, committed);
  rewriter->Rewrite(request, &same);
  ASSERT_TRUE(same.MatchesContextualChoice());
  // The following segment excludes protection, but not deletion of
  // the first segment's history.
  rewriter->Rewrite(request, &longer);
  EXPECT_TRUE(rewriter->ClearHistoryEntry(longer, 1, 0));
  miss(ChoiceSegments());
}

TEST_F(UserSegmentHistoryRewriterTest, RankChoicesByCommittedContext) {
  ScopedClockMock clock(Clock::GetAbslTime());
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const auto request = CreateConversionRequest();
  const auto selected = ChoiceRequest(request, Choice::kReplaced);
  const auto choose = [&](absl::string_view previous, absl::string_view value,
                          uint64_t id) {
    Segments committed = ChoiceSegments(previous, "きかい", value);
    FixChoice(&committed);
    committed.set_revert_id(id);
    rewriter->Finish(selected, committed);
    clock->Advance(absl::Seconds(1));
  };
  const auto convert = [&](absl::string_view previous) {
    Segments probe = ChoiceSegments(previous, "きかい", "奇怪");
    for (const char* value : {"機械", "機会"}) {
      auto* other = probe.mutable_conversion_segment(0)->add_candidate();
      other->key = other->content_key = "きかい";
      other->value = other->content_value = value;
    }
    rewriter->Rewrite(request, &probe);
    return probe;
  };

  choose("貴重な", "機会", 1);
  choose("精密な", "機械", 2);
  // The newer choice wins without context, but not in the first context.
  Segments first = convert("貴重な");
  ASSERT_EQ(first.conversion_segment(0).candidate(0).value, "機会");
  EXPECT_TRUE(first.MatchesContextualChoice());
  Segments second = convert("精密な");
  EXPECT_EQ(second.conversion_segment(0).candidate(0).value, "機械");
  EXPECT_TRUE(second.MatchesContextualChoice());
  Segments alone = convert("");
  EXPECT_EQ(alone.conversion_segment(0).candidate(0).value, "機械");
  EXPECT_FALSE(alone.MatchesContextualChoice());

  ASSERT_TRUE(rewriter->ClearHistoryEntry(first, 1, 0));
  Segments cleared = convert("貴重な");
  EXPECT_EQ(cleared.conversion_segment(0).candidate(0).value, "機械");
  EXPECT_FALSE(cleared.MatchesContextualChoice());
  EXPECT_TRUE(convert("精密な").MatchesContextualChoice());
}

TEST_F(UserSegmentHistoryRewriterTest, AcceptedDefaultRejectsRepeatedReading) {
  ScopedClockMock clock(Clock::GetAbslTime());
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const auto request = CreateConversionRequest();
  Segments accepted = ChoiceSegments("橋", "はし", "箸");
  accepted.mutable_segment(0)->set_key("きょう");
  accepted.mutable_conversion_segment(0)->set_segment_type(
      Segment::FIXED_VALUE);
  accepted.set_revert_id(1);
  rewriter->Finish(ChoiceRequest(request, Choice::kAccepted), accepted);
  clock->Advance(absl::Seconds(1));
  Segments chosen = ChoiceSegments("川の", "はし", "橋");
  FixChoice(&chosen);
  rewriter->Finish(ChoiceRequest(request, Choice::kReplaced), chosen);

  const auto probe = [&](const char* reading) {
    Segments text = ChoiceSegments("橋", "はし", "箸");
    text.mutable_segment(0)->set_key(reading);
    auto* other = text.mutable_conversion_segment(0)->add_candidate();
    other->key = other->content_key = "はし";
    other->value = other->content_value = "橋";
    rewriter->Rewrite(request, &text);
    return text.conversion_segment(0).candidate(0).value;
  };
  EXPECT_EQ(probe("きょう"), "箸");
  EXPECT_EQ(probe("はし"), "橋");
  EXPECT_EQ(probe("橋"), "橋");
}

TEST_F(UserSegmentHistoryRewriterTest, AcceptedDefaultOnlyKeepsItsOwnLead) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const auto request = CreateConversionRequest();
  const auto accepted = ChoiceRequest(request, Choice::kAccepted);
  const auto selected = ChoiceRequest(request, Choice::kReplaced);
  const auto convert = [&](absl::string_view previous,
                           absl::string_view top = "機会") {
    Segments probe = ChoiceSegments(previous, "きかい", top);
    for (const char* value : {"機械", "機会"}) {
      if (top == value) continue;
      auto* other = probe.mutable_conversion_segment(0)->add_candidate();
      other->key = other->content_key = "きかい";
      other->value = other->content_value = value;
    }
    rewriter->Rewrite(request, &probe);
    return probe;
  };
  Segments original = ChoiceSegments("貴重な");
  original.mutable_conversion_segment(0)->set_segment_type(
      Segment::FIXED_VALUE);
  original.set_revert_id(1);
  rewriter->Finish(accepted, original);

  Segments replacement = ChoiceSegments("精密な", "きかい", "機械");
  FixChoice(&replacement);
  rewriter->Finish(selected, replacement);

  Segments kept = convert("貴重な");
  EXPECT_EQ(kept.conversion_segment(0).candidate(0).value, "機会");
  EXPECT_FALSE(kept.MatchesContextualChoice());
  Segments other = convert("精密な");
  EXPECT_EQ(other.conversion_segment(0).candidate(0).value, "機械");
  EXPECT_TRUE(other.MatchesContextualChoice());
  EXPECT_EQ(convert("").conversion_segment(0).candidate(0).value, "機械");
  Segments different = convert("貴重な", "奇怪");
  EXPECT_EQ(different.conversion_segment(0).candidate(0).value, "機械");

  ASSERT_TRUE(rewriter->ClearHistoryEntry(kept, 1, 0));
  EXPECT_EQ(convert("貴重な").segment(1).candidate(0).value, "機械");
  EXPECT_TRUE(convert("精密な").MatchesContextualChoice());

  original.set_revert_id(2);
  rewriter->Finish(accepted, original);
  EXPECT_EQ(convert("貴重な").segment(1).candidate(0).value, "機会");
  rewriter->Revert(original, /*revert_all=*/true);
  EXPECT_EQ(convert("貴重な").segment(1).candidate(0).value, "機械");

  original.set_revert_id(3);
  rewriter->Finish(accepted, original);
  replacement = ChoiceSegments("貴重な", "きかい", "機械");
  FixChoice(&replacement);
  replacement.set_revert_id(4);
  rewriter->Finish(selected, replacement);
  Segments changed = convert("貴重な");
  EXPECT_EQ(changed.conversion_segment(0).candidate(0).value, "機械");
  EXPECT_TRUE(changed.MatchesContextualChoice());
}

TEST_F(UserSegmentHistoryRewriterTest, ContextualChoiceFollowsLatestSelection) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const auto request = CreateConversionRequest();
  const auto selected = ChoiceRequest(request, Choice::kReplaced);
  // Neither commit nor lookup can enumerate the competing spelling.
  const auto commit = [&](absl::string_view value, uint64_t id) {
    Segments segments = ChoiceSegments("新しい", "きかい", value);
    FixChoice(&segments);
    segments.set_revert_id(id);
    rewriter->Finish(selected, segments);
    return segments;
  };
  const auto matches = [&](absl::string_view value) {
    Segments probe = ChoiceSegments("新しい", "きかい", value);
    rewriter->Rewrite(request, &probe);
    return probe.MatchesContextualChoice();
  };

  commit("機会", 1);
  ASSERT_TRUE(matches("機会"));
  const Segments second = commit("機械", 2);
  EXPECT_FALSE(matches("機会"));
  ASSERT_TRUE(matches("機械"));
  rewriter->Revert(second);
  EXPECT_TRUE(matches("機会"));
  EXPECT_FALSE(matches("機械"));

  const Segments third = commit("機械", 3);
  EXPECT_FALSE(matches("機会"));
  rewriter->ClearHistoryEntry(ChoiceSegments(), 1, 0);
  EXPECT_TRUE(matches("機械"));

  rewriter->Revert(third);
  EXPECT_FALSE(matches("機会"));
  EXPECT_FALSE(matches("機械"));

  // Deleting the latest choice must also prevent a later Undo from
  // restoring its predecessor. Start with both commits still in history.
  rewriter->Clear();
  commit("機会", 4);
  const Segments latest = commit("機械", 5);
  ASSERT_TRUE(matches("機械"));
  ASSERT_TRUE(rewriter->ClearHistoryEntry(
      ChoiceSegments("新しい", "きかい", "機械"), 1, 0));
  EXPECT_FALSE(matches("機械"));
  EXPECT_FALSE(matches("機会"));
  rewriter->Revert(latest);
  EXPECT_FALSE(matches("機械"));
  EXPECT_FALSE(matches("機会"));
}

TEST_F(UserSegmentHistoryRewriterTest, ContextualChoiceRejectsTruncatedText) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  rewriter->Clear();
  const auto base = CreateConversionRequest();
  commands::Context context;
  context.set_preceding_text("新しい");
  const auto request = ConversionRequestBuilder()
                           .SetConversionRequestView(base)
                           .SetContext(context)
                           .Build();
  context.set_preceding_text("しい");
  const auto truncated = ConversionRequestBuilder()
                             .SetConversionRequestView(request)
                             .SetContext(context)
                             .Build();
  // The HISTORY segment still says 新しい after the application shortened
  // the text. Check the two directions separately to expose a stale write.
  for (bool truncate_at_commit : {false, true}) {
    SCOPED_TRACE(truncate_at_commit);
    rewriter->Clear();
    const auto selected = ChoiceRequest(
        truncate_at_commit ? truncated : request, Choice::kReplaced);
    Segments committed = ChoiceSegments();
    FixChoice(&committed);
    rewriter->Finish(selected, committed);
    Segments probe = ChoiceSegments();
    rewriter->Rewrite(truncated, &probe);
    EXPECT_FALSE(probe.MatchesContextualChoice());
    if (!truncate_at_commit) {
      const Segments displayed = probe;
      rewriter->ClearHistoryEntry(displayed, 1, 0);
    }
    probe = ChoiceSegments();
    rewriter->Rewrite(request, &probe);
    EXPECT_EQ(probe.MatchesContextualChoice(), !truncate_at_commit);
  }
}

TEST_F(UserSegmentHistoryRewriterTest, ContextualChoiceRequiresEligibleCommit) {
  auto rewriter = CreateUserSegmentHistoryRewriter();
  const auto request = CreateConversionRequest();
  const auto selected = ChoiceRequest(request, Choice::kReplaced);
  const auto check = [&](Segments committed, const ConversionRequest& commit,
                         Segments probe) {
    rewriter->Clear();
    FixChoice(&committed);
    rewriter->Finish(commit, committed);
    rewriter->Rewrite(request, &probe);
    EXPECT_FALSE(probe.MatchesContextualChoice());
  };
  // A legacy RERANKED row has no evidence of an explicit selection.
  check(ChoiceSegments(), request, ChoiceSegments());
  check(ChoiceSegments(""), selected, ChoiceSegments(""));
  Segments repeated = ChoiceSegments("機械");
  repeated.mutable_segment(0)->set_key("きかい");
  repeated.mutable_segment(0)->mutable_candidate(0)->key = "きかい";
  check(repeated, selected, repeated);
  check(repeated, selected, ChoiceSegments("機械"));
  Segments reconstructed = ChoiceSegments("機械");
  auto* homophone =
      reconstructed.mutable_conversion_segment(0)->add_candidate();
  homophone->key = homophone->content_key = "きかい";
  homophone->value = homophone->content_value = "機械";
  check(reconstructed, selected, ChoiceSegments("機械"));
  // A newly available homophone must also block a previously stored match.
  check(ChoiceSegments("機械"), selected, reconstructed);
  Segments unambiguous = ChoiceSegments("機械");
  rewriter->Rewrite(request, &unambiguous);
  EXPECT_TRUE(unambiguous.MatchesContextualChoice());
  Segments blocked = ChoiceSegments();
  blocked.mutable_conversion_segment(0)->mutable_candidate(0)->attributes |=
      converter::Attribute::NO_HISTORY_LEARNING;
  check(blocked, selected, ChoiceSegments());
  Segments corrected = ChoiceSegments();
  corrected.mutable_conversion_segment(0)->mutable_candidate(0)->key = "きかあ";
  check(corrected, selected, ChoiceSegments());

  rewriter->Clear();
  Segments committed = ChoiceSegments();
  FixChoice(&committed);
  rewriter->Finish(selected, committed);
  Segments before = ChoiceSegments();
  rewriter->Rewrite(request, &before);
  ASSERT_TRUE(before.MatchesContextualChoice());
  rewriter->Revert(committed);
  Segments after = ChoiceSegments();
  rewriter->Rewrite(request, &after);
  EXPECT_FALSE(after.MatchesContextualChoice());
}

TEST_F(UserSegmentHistoryRewriterTest, BasicTest) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();

  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 2);

    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 2);
    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    EXPECT_TRUE(segments.segment(0).candidate(0).attributes &
                converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);
    EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate0");
    EXPECT_FALSE(segments.segment(1).candidate(0).attributes &
                 converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);

    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    EXPECT_TRUE(segments.segment(0).candidate(0).attributes &
                converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);
    segments.mutable_segment(0)->move_candidate(1, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);

    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
    EXPECT_FALSE(segments.segment(0).candidate(0).attributes &
                 converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);

    InitSegments(&segments, 2);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    EXPECT_TRUE(segments.segment(0).candidate(0).attributes &
                converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);
    EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate0");
    EXPECT_FALSE(segments.segment(1).candidate(0).attributes &
                 converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);
    segments.mutable_segment(1)->move_candidate(3, 0);
    segments.mutable_segment(1)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(1)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);

    InitSegments(&segments, 2);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    EXPECT_TRUE(segments.segment(0).candidate(0).attributes &
                converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);
    EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate3");
    EXPECT_TRUE(segments.segment(1).candidate(0).attributes &
                converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);
  }

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 2);

    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 2);
    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    EXPECT_TRUE(segments.segment(0).candidate(0).attributes &
                converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);
    EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate0");
    EXPECT_FALSE(segments.segment(1).candidate(0).attributes &
                 converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);

    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    EXPECT_TRUE(segments.segment(0).candidate(0).attributes &
                converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);

    // back to the original
    segments.mutable_segment(0)->move_candidate(1, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);

    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
    EXPECT_FALSE(segments.segment(0).candidate(0).attributes &
                 converter::Attribute::USER_SEGMENT_HISTORY_REWRITER);
  }
}

// Test for Issue 2155278
TEST_F(UserSegmentHistoryRewriterTest, SequenceTest) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();

  ClockMock clock(absl::UnixEpoch());
  Clock::SetClockForUnitTest(&clock);

  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);

    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    rewriter->Finish(convreq, segments);  // learn "candidate2"

    // Next timestamp of learning should be newer than previous learning.
    clock.Advance(absl::Seconds(1));

    InitSegments(&segments, 2);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->set_segment_type(Segment::HISTORY);
    segments.mutable_segment(1)->set_key(segments.segment(0).key());
    EXPECT_EQ(segments.history_segments_size(), 1);
    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate2");
    // 2 0 1 3 4 ..

    segments.mutable_segment(1)->move_candidate(3, 0);
    segments.mutable_segment(1)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(1)->set_segment_type(Segment::FIXED_VALUE);
    EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate3");
    rewriter->Finish(convreq, segments);  // learn "candidate3"

    clock.Advance(absl::Seconds(1));

    InitSegments(&segments, 3);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->set_segment_type(Segment::HISTORY);
    segments.mutable_segment(1)->move_candidate(3, 0);
    segments.mutable_segment(1)->set_segment_type(Segment::HISTORY);
    segments.mutable_segment(1)->set_key(segments.segment(0).key());
    segments.mutable_segment(2)->set_key(segments.segment(0).key());
    EXPECT_EQ(segments.history_segments_size(), 2);
    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate3");
    EXPECT_EQ(segments.segment(2).candidate(0).value, "candidate3");
    // 3 2 0 1 4 ..

    segments.mutable_segment(2)->move_candidate(1, 0);
    segments.mutable_segment(2)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(2)->set_segment_type(Segment::FIXED_VALUE);
    EXPECT_EQ(segments.segment(2).candidate(0).value, "candidate2");
    rewriter->Finish(convreq, segments);  // learn "candidate2"

    clock.Advance(absl::Seconds(1));

    InitSegments(&segments, 4);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->set_segment_type(Segment::HISTORY);
    segments.mutable_segment(1)->move_candidate(3, 0);
    segments.mutable_segment(1)->set_segment_type(Segment::HISTORY);
    segments.mutable_segment(1)->set_key(segments.segment(0).key());
    segments.mutable_segment(2)->move_candidate(2, 0);
    segments.mutable_segment(2)->set_segment_type(Segment::HISTORY);
    segments.mutable_segment(2)->set_key(segments.segment(0).key());
    segments.mutable_segment(3)->set_key(segments.segment(0).key());
    EXPECT_EQ(segments.history_segments_size(), 3);
    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate3");
    EXPECT_EQ(segments.segment(2).candidate(0).value, "candidate2");
    EXPECT_EQ(segments.segment(3).candidate(0).value, "candidate2");
    // 2 3 0 1 4 ..
  }

  Clock::SetClockForUnitTest(nullptr);
}

TEST_F(UserSegmentHistoryRewriterTest, DupTest) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();

  ClockMock clock(absl::UnixEpoch());
  Clock::SetClockForUnitTest(&clock);

  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->move_candidate(4, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);

    // restored
    // 4,0,1,2,3,5,...
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate4");
    segments.mutable_segment(0)->move_candidate(4, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    clock.Advance(absl::Seconds(1));
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);

    // 3,4,0,1,2,5
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate3");
    EXPECT_EQ(segments.segment(0).candidate(1).value, "candidate4");
    segments.mutable_segment(0)->move_candidate(4, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    clock.Advance(absl::Seconds(1));
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    EXPECT_EQ(segments.segment(0).candidate(1).value, "candidate3");
    EXPECT_EQ(segments.segment(0).candidate(2).value, "candidate4");
  }

  Clock::SetClockForUnitTest(nullptr);
}

TEST_F(UserSegmentHistoryRewriterTest, LearningType) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  {
    const ConversionRequest convreq = CreateConversionRequest();
    rewriter->Clear();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::NO_LEARNING;
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
  }

  {
    const ConversionRequest convreq = CreateConversionRequest();
    rewriter->Clear();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::NO_HISTORY_LEARNING;
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
  }

  {
    const ConversionRequest convreq = CreateConversionRequest();
    rewriter->Clear();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::NO_SUGGEST_LEARNING;
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, ContextSensitive) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 2);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::CONTEXT_SENSITIVE;
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 2);
    rewriter->Rewrite(convreq, &segments);

    // fire if two segments
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    // not fire if single segment
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
  }

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::CONTEXT_SENSITIVE;
    rewriter->Finish(convreq, segments);

    // fire if even in single segment
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");

    // not fire if two segments
    InitSegments(&segments, 2);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, ContentValueLearning) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 0);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);

    rewriter->Finish(convreq, segments);

    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 0);

    rewriter->Rewrite(convreq, &segments);

    // exact match
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2:all");

    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);

    // content value only:
    // in both learning/applying phase, lid and suffix are the same
    // as those of top candidates.
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");

    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":other", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":other", 0);

    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2:other");
  }

  // In learning phase, lid is different
  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
  }

  // In learning phase, suffix (functional value) is different
  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, "", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":other", 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
  }

  // In apply phase, lid is different
  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 0);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":other", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":other", 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0:other");
  }

  // In apply phase, suffix (functional value) is different
  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 0);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, "", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":other", 0);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, ReplaceableTest) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 2);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 0);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);

    rewriter->Finish(convreq, segments);

    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 0);

    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2:all");

    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
  }

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 0);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);

    rewriter->Finish(convreq, segments);

    InitSegments(&segments, 2);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 0);

    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2:all");

    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
  }

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 2);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 0);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0:all");
  }

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 2);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 0);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0:all");
  }

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 2);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 0);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0:all");
  }

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 0);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 2);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 0, ":all", 0);
    AppendCandidateSuffixWithLid(segments.mutable_segment(0), 2, ":all", 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0:all");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, NotReplaceableForDifferentId) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 2);
    AppendCandidateSuffix(segments.mutable_segment(0), 0, ":all", 1, 1);
    AppendCandidateSuffix(segments.mutable_segment(0), 2, ":all", 200, 300);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);

    rewriter->Finish(convreq, segments);

    InitSegments(&segments, 2);
    AppendCandidateSuffix(segments.mutable_segment(0), 0, ":all", 1, 1);
    AppendCandidateSuffix(segments.mutable_segment(0), 2, ":all", 200, 300);
    segments.mutable_segment(1)->mutable_candidate(0)->value =
        "not_same_as_before";

    rewriter->Rewrite(convreq, &segments);

    EXPECT_NE(segments.segment(0).candidate(0).value, "candidate2:all");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, ReplaceableForSameId) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 2);
    AppendCandidateSuffix(segments.mutable_segment(0), 0, ":all", 1, 1);
    AppendCandidateSuffix(segments.mutable_segment(0), 2, ":all", 1, 1);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);

    rewriter->Finish(convreq, segments);

    InitSegments(&segments, 2);
    AppendCandidateSuffix(segments.mutable_segment(0), 0, ":all", 1, 1);
    AppendCandidateSuffix(segments.mutable_segment(0), 2, ":all", 1, 1);
    segments.mutable_segment(1)->mutable_candidate(0)->value =
        "not_same_as_before";

    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2:all");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, ReplaceableT13NTest) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();
  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 2);
    AppendCandidateSuffix(segments.mutable_segment(0), 0, ":all", 1, 1);
    // Prepare candidate2 as T13N candidate.
    AppendCandidateSuffix(segments.mutable_segment(0), 2, ":all", 0, 0);
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);

    rewriter->Finish(convreq, segments);

    InitSegments(&segments, 2);
    AppendCandidateSuffix(segments.mutable_segment(0), 0, ":all", 1, 1);
    AppendCandidateSuffix(segments.mutable_segment(0), 2, ":all", 0, 0);
    segments.mutable_segment(1)->mutable_candidate(0)->value =
        "not_same_as_before";

    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2:all");
  }

  rewriter->Clear();
  {
    auto set_up_segments = [&]() {
      InitSegments(&segments, 2);
      AppendCandidateSuffix(segments.mutable_segment(0), 0, "", 1, 1);
      // Prepare candidate2 as T13N candidate (lid, rid != 0)
      {
        converter::Candidate* c =
            segments.mutable_segment(0)->mutable_candidate(2);
        c->value = "ひらがな";
        c->content_value = "ひらがな";
        c->lid = 10;
        c->rid = 10;
      }
    };
    const ConversionRequest convreq = CreateConversionRequest();

    set_up_segments();
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);

    rewriter->Finish(convreq, segments);

    set_up_segments();
    segments.mutable_segment(1)->mutable_candidate(0)->value =
        "not_same_as_before";

    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "ひらがな");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, LeftRightNumber) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();

  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 2);

    segments.mutable_segment(0)->mutable_candidate(0)->value = "1234";
    segments.mutable_segment(1)->move_candidate(2, 0);
    segments.mutable_segment(1)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(1)->mutable_candidate(0)->attributes |=
        converter::Attribute::CONTEXT_SENSITIVE;
    segments.mutable_segment(1)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "1234");
    EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate2");

    InitSegments(&segments, 2);
    // different num.
    segments.mutable_segment(0)->mutable_candidate(0)->value = "5678";
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "5678");
    EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate2");
  }

  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 2);

    segments.mutable_segment(1)->mutable_candidate(0)->value = "1234";
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::CONTEXT_SENSITIVE;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    EXPECT_EQ(segments.segment(1).candidate(0).value, "1234");

    InitSegments(&segments, 2);
    // different num.
    segments.mutable_segment(1)->mutable_candidate(0)->value = "5678";
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
    EXPECT_EQ(segments.segment(1).candidate(0).value, "5678");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, BacketMatching) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();

  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    converter::Candidate* candidate =
        segments.mutable_segment(0)->insert_candidate(2);
    candidate->value = "(";
    candidate->content_value = "(";
    candidate->content_key = "(";
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
  }

  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    converter::Candidate* candidate =
        segments.mutable_segment(0)->insert_candidate(2);
    candidate->value = ")";
    candidate->content_value = ")";
    candidate->content_key = ")";

    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, ")");
  }
}

// issue 2262691
TEST_F(UserSegmentHistoryRewriterTest, MultipleLearning) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();

  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->set_key("key1");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->insert_candidate(2);
    candidate->value = "value1";
    candidate->content_value = "value1";
    candidate->content_key = "key1";
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
  }

  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->set_key("key2");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->insert_candidate(2);
    candidate->value = "value2";
    candidate->content_value = "value2";
    candidate->content_key = "key2";
    segments.mutable_segment(0)->move_candidate(2, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
  }

  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->set_key("key1");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->insert_candidate(2);
    candidate->value = "value2";
    candidate->content_value = "value2";
    candidate->content_key = "key2";
    candidate = segments.mutable_segment(0)->insert_candidate(3);
    candidate->value = "value1";
    candidate->content_value = "value1";
    candidate->content_key = "key1";

    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "value1");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, NumberSpecial) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());
  std::unique_ptr<NumberRewriter> number_rewriter(CreateNumberRewriter());

  rewriter->Clear();

  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    segments.add_segment();
    segments.mutable_segment(0)->set_key("12");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->insert_candidate(0);
    candidate->value = "⑫";
    candidate->content_value = "⑫";
    candidate->content_key = "12";
    candidate->lid = pos_matcher().GetNumberId();
    candidate->rid = pos_matcher().GetNumberId();
    candidate->style = NumberUtil::NumberString::NUMBER_CIRCLED;
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    number_rewriter->Finish(convreq, segments);
    rewriter->Finish(convreq, segments);
  }

  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    segments.add_segment();
    segments.mutable_segment(0)->set_key("14");
    {
      converter::Candidate* candidate =
          segments.mutable_segment(0)->insert_candidate(0);
      candidate->value = "14";
      candidate->content_value = "14";
      candidate->content_key = "14";
      candidate->lid = pos_matcher().GetNumberId();
      candidate->rid = pos_matcher().GetNumberId();
    }
    EXPECT_TRUE(number_rewriter->Rewrite(convreq, &segments));
    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "⑭");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, NumberHalfWidth) {
  SetNumberForm(Config::HALF_WIDTH);
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());
  std::unique_ptr<NumberRewriter> number_rewriter(CreateNumberRewriter());

  rewriter->Clear();

  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    segments.add_segment();
    segments.mutable_segment(0)->set_key("1234");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->insert_candidate(0);
    candidate->value = "１，２３４";
    candidate->content_value = "１，２３４";
    candidate->content_key = "1234";
    candidate->lid = pos_matcher().GetNumberId();
    candidate->rid = pos_matcher().GetNumberId();
    candidate->style =
        NumberUtil::NumberString::NUMBER_SEPARATED_ARABIC_FULLWIDTH;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    number_rewriter->Finish(convreq, segments);
    rewriter->Finish(convreq, segments);  // full-width for separated number
  }

  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    segments.add_segment();
    segments.mutable_segment(0)->set_key("1234");
    {
      converter::Candidate* candidate =
          segments.mutable_segment(0)->insert_candidate(0);
      candidate->value = "1234";
      candidate->content_value = "1234";
      candidate->content_key = "1234";
      candidate->lid = pos_matcher().GetNumberId();
      candidate->rid = pos_matcher().GetNumberId();
    }

    EXPECT_TRUE(number_rewriter->Rewrite(convreq, &segments));
    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ("1,234", segments.segment(0).candidate(0).value);
  }
}

TEST_F(UserSegmentHistoryRewriterTest, NumberFullWidth) {
  SetNumberForm(Config::FULL_WIDTH);
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());
  std::unique_ptr<NumberRewriter> number_rewriter(CreateNumberRewriter());

  rewriter->Clear();

  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    segments.add_segment();
    segments.mutable_segment(0)->set_key("1234");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->insert_candidate(0);
    candidate->value = "1,234";
    candidate->content_value = "1,2344";
    candidate->content_key = "1234";
    candidate->lid = pos_matcher().GetNumberId();
    candidate->rid = pos_matcher().GetNumberId();
    candidate->style =
        NumberUtil::NumberString::NUMBER_SEPARATED_ARABIC_HALFWIDTH;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    number_rewriter->Finish(convreq, segments);
    rewriter->Finish(convreq, segments);  // half-width for separated number
  }

  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    segments.add_segment();
    {
      segments.mutable_segment(0)->set_key("1234");
      converter::Candidate* candidate =
          segments.mutable_segment(0)->insert_candidate(0);
      candidate->value = "1234";
      candidate->content_value = "1234";
      candidate->content_key = "1234";
      candidate->lid = pos_matcher().GetNumberId();
      candidate->rid = pos_matcher().GetNumberId();
    }
    EXPECT_TRUE(number_rewriter->Rewrite(convreq, &segments));
    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "１，２３４");
  }
}

class UserSegmentHistoryNumberTest
    : public UserSegmentHistoryRewriterTest,
      public WithParamInterface<commands::Request> {};

INSTANTIATE_TEST_SUITE_P(
    NumberStyleLearningTestForRequest, UserSegmentHistoryNumberTest,
    ::testing::Values(
        commands::Request(),
        []() {
          commands::Request request;
          request_test_util::FillMobileRequest(&request);
          return request;
        }(),
        []() {
          commands::Request request;
          request_test_util::FillMobileRequestWithHardwareKeyboard(&request);
          return request;
        }()));

TEST_P(UserSegmentHistoryNumberTest, UserSegmentHistoryRewriterTest) {
  const commands::Request request = GetParam();
  const ConversionRequest convreq = ConversionRequestBuilder()
                                        .SetConfig(*config_)
                                        .SetRequest(request)
                                        .Build();

  SetNumberForm(Config::FULL_WIDTH);
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());
  std::unique_ptr<NumberRewriter> number_rewriter(CreateNumberRewriter());

  rewriter->Clear();

  {
    segments.Clear();
    segments.add_segment();
    segments.mutable_segment(0)->set_key("1234");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->insert_candidate(0);
    candidate->value = "1,234";
    candidate->content_value = "1,2344";
    candidate->content_key = "1234";
    candidate->lid = pos_matcher().GetNumberId();
    candidate->rid = pos_matcher().GetNumberId();
    candidate->style =
        NumberUtil::NumberString::NUMBER_SEPARATED_ARABIC_HALFWIDTH;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);  // half-width for separated number
  }

  {
    // This rewriter does not handle number candidate
    segments.Clear();
    segments.add_segment();
    {
      segments.mutable_segment(0)->set_key("1234");
      converter::Candidate* candidate =
          segments.mutable_segment(0)->insert_candidate(0);
      candidate->value = "1234";
      candidate->content_value = "1234";
      candidate->content_key = "1234";
      candidate->lid = pos_matcher().GetNumberId();
      candidate->rid = pos_matcher().GetNumberId();
    }
    EXPECT_TRUE(number_rewriter->Rewrite(convreq, &segments));
    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(segments.segment(0).candidate(0).value, "1234");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, NumberNoSeparated) {
  SetNumberForm(Config::HALF_WIDTH);
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());
  std::unique_ptr<NumberRewriter> number_rewriter(CreateNumberRewriter());

  rewriter->Clear();

  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    segments.add_segment();
    segments.mutable_segment(0)->set_key("10");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->insert_candidate(0);
    candidate->value = "十";
    candidate->content_value = "十";
    candidate->content_key = "10";
    candidate->lid = pos_matcher().GetNumberId();
    candidate->rid = pos_matcher().GetNumberId();
    candidate->style = NumberUtil::NumberString::NUMBER_KANJI;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    number_rewriter->Finish(convreq, segments);
    rewriter->Finish(convreq, segments);  // learn kanji
  }
  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    segments.add_segment();
    segments.mutable_segment(0)->set_key("1234");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->insert_candidate(0);
    candidate->value = "1,234";
    candidate->content_value = "1,234";
    candidate->content_key = "1234";
    candidate->lid = pos_matcher().GetNumberId();
    candidate->rid = pos_matcher().GetNumberId();
    candidate->style =
        NumberUtil::NumberString::NUMBER_SEPARATED_ARABIC_HALFWIDTH;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    number_rewriter->Finish(convreq, segments);
    rewriter->Finish(convreq, segments);  // learn kanji
  }

  {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    segments.mutable_segment(0)->set_key("9");
    {
      converter::Candidate* candidate =
          segments.mutable_segment(0)->insert_candidate(0);
      candidate->value = "9";
      candidate->content_value = "9";
      candidate->content_key = "9";
      candidate->lid = pos_matcher().GetNumberId();
      candidate->rid = pos_matcher().GetNumberId();
    }
    EXPECT_TRUE(number_rewriter->Rewrite(convreq, &segments));
    rewriter->Rewrite(convreq, &segments);

    // 9, not "九"
    EXPECT_EQ(segments.segment(0).candidate(0).value, "9");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, Regression2459519) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();

  ClockMock clock(absl::UnixEpoch());
  Clock::SetClockForUnitTest(&clock);

  const ConversionRequest convreq = CreateConversionRequest();
  InitSegments(&segments, 1);
  segments.mutable_segment(0)->move_candidate(2, 0);
  segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
      converter::Attribute::RERANKED;
  segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  rewriter->Finish(convreq, segments);

  InitSegments(&segments, 1);
  rewriter->Rewrite(convreq, &segments);
  EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
  EXPECT_EQ(segments.segment(0).candidate(1).value, "candidate0");

  segments.mutable_segment(0)->move_candidate(1, 0);
  segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
      converter::Attribute::RERANKED;
  segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  clock.Advance(absl::Seconds(1));
  rewriter->Finish(convreq, segments);

  InitSegments(&segments, 1);
  rewriter->Rewrite(convreq, &segments);
  EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate0");
  EXPECT_EQ(segments.segment(0).candidate(1).value, "candidate2");

  segments.mutable_segment(0)->move_candidate(1, 0);
  segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
      converter::Attribute::RERANKED;
  segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  clock.Advance(absl::Seconds(1));
  rewriter->Finish(convreq, segments);

  InitSegments(&segments, 1);
  rewriter->Rewrite(convreq, &segments);
  EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
  EXPECT_EQ(segments.segment(0).candidate(1).value, "candidate0");

  Clock::SetClockForUnitTest(nullptr);
}

TEST_F(UserSegmentHistoryRewriterTest, Regression2459520) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  rewriter->Clear();

  const ConversionRequest convreq = CreateConversionRequest();
  InitSegments(&segments, 2);
  segments.mutable_segment(0)->move_candidate(2, 0);
  segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
      converter::Attribute::RERANKED;
  segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);

  segments.mutable_segment(1)->move_candidate(3, 0);
  segments.mutable_segment(1)->mutable_candidate(0)->attributes |=
      converter::Attribute::RERANKED;
  segments.mutable_segment(1)->set_segment_type(Segment::FIXED_VALUE);
  rewriter->Finish(convreq, segments);

  InitSegments(&segments, 2);
  rewriter->Rewrite(convreq, &segments);
  EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate2");
  EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate3");
}

TEST_F(UserSegmentHistoryRewriterTest, PuntuationsTest) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  const uint16_t id = pos_matcher().GetJapanesePunctuationsId();

  rewriter->Clear();

  const ConversionRequest convreq = CreateConversionRequest();
  InitSegments(&segments, 2);
  segments.mutable_segment(1)->set_key(".");
  for (int i = 1; i < kCandidatesSize; ++i) {
    segments.mutable_segment(1)->mutable_candidate(i)->lid = id;
    segments.mutable_segment(1)->mutable_candidate(i)->rid = id;
    segments.mutable_segment(1)->mutable_candidate(i)->value = ".";
  }
  segments.mutable_segment(1)->move_candidate(2, 0);
  segments.mutable_segment(1)->mutable_candidate(0)->attributes |=
      converter::Attribute::RERANKED;
  segments.mutable_segment(1)->set_segment_type(Segment::FIXED_VALUE);
  rewriter->Finish(convreq, segments);

  InitSegments(&segments, 2);
  segments.mutable_segment(1)->set_key(".");
  for (int i = 1; i < kCandidatesSize; ++i) {
    segments.mutable_segment(1)->mutable_candidate(i)->lid = id;
    segments.mutable_segment(1)->mutable_candidate(i)->rid = id;
    segments.mutable_segment(1)->mutable_candidate(i)->value = ".";
  }

  // Punctuation is not remembered
  rewriter->Rewrite(convreq, &segments);
  EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate0");
}

TEST_F(UserSegmentHistoryRewriterTest, Regression3264619) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  // Too big candidates
  const ConversionRequest convreq = CreateConversionRequest();
  InitSegments(&segments, 2, 1024);
  segments.mutable_segment(0)->move_candidate(512, 0);
  segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
      converter::Attribute::RERANKED;
  segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
  rewriter->Finish(convreq, segments);
  InitSegments(&segments, 2, 1024);
  rewriter->Rewrite(convreq, &segments);

  EXPECT_EQ(segments.segment(0).candidate(0).value, "candidate512");
  EXPECT_EQ(segments.segment(1).candidate(0).value, "candidate0");
}

TEST_F(UserSegmentHistoryRewriterTest, RandomTest) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  ClockMock clock(absl::UnixEpoch());
  Clock::SetClockForUnitTest(&clock);

  rewriter->Clear();
  absl::BitGen gen;
  for (int i = 0; i < 5; ++i) {
    const ConversionRequest convreq = CreateConversionRequest();
    InitSegments(&segments, 1);
    const int n = absl::Uniform(gen, 0, 10);
    const std::string expected = segments.segment(0).candidate(n).value;
    segments.mutable_segment(0)->move_candidate(n, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    EXPECT_EQ(segments.segment(0).candidate(0).value, expected);
    rewriter->Finish(convreq, segments);
    InitSegments(&segments, 1);
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).value, expected);
    clock.Advance(absl::Seconds(1));  // update LRU timer
  }

  Clock::SetClockForUnitTest(nullptr);
}

TEST_F(UserSegmentHistoryRewriterTest, PromotionWithWidthInvariantKey) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  // Step 1: Learn half-width "abc".
  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    InitSegments(&segments, 1, 2);
    segments.mutable_segment(0)->set_key("abc");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->mutable_candidate(1);
    candidate->value = "abc";
    candidate->content_value = "abc";
    candidate->content_key = "abc";
    candidate->description = "[半] アルファベット";
    segments.mutable_segment(0)->move_candidate(1, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
  }

  // Step 2: Rewrite with full-width "ａｂｃ".
  // USHR promotes the full-width candidate based on half-width learning,
  // without altering candidate form or description (deferred to
  // VariantsRewriter).
  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    InitSegments(&segments, 1, 2);
    segments.mutable_segment(0)->set_key("abc");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->mutable_candidate(1);
    candidate->value = "ａｂｃ";
    candidate->content_value = "ａｂｃ";
    candidate->content_key = "abc";
    candidate->description = "[全] アルファベット";
    rewriter->Rewrite(convreq, &segments);
    EXPECT_EQ(segments.segment(0).candidate(0).content_value, "ａｂｃ");
    EXPECT_EQ(segments.segment(0).candidate(0).description,
              "[全] アルファベット");
    rewriter->Finish(convreq, segments);
  }
}

TEST_F(UserSegmentHistoryRewriterTest,
       MetaCandidatesTransliterationDeduplication) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  // Step 1: Learn half-width "aiu" for "あいう".
  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    InitSegments(&segments, 1, 2);
    segments.mutable_segment(0)->set_key("あいう");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->mutable_candidate(1);
    candidate->value = "aiu";
    candidate->content_value = "aiu";
    candidate->content_key = "あいう";
    segments.mutable_segment(0)->move_candidate(1, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
  }

  // Step 2: Rewrite "あいう" with meta candidates containing both half-width
  // and full-width transliterations.
  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    InitSegments(&segments, 1, 2);
    Segment* seg = segments.mutable_segment(0);
    seg->set_key("あいう");
    seg->mutable_candidate(0)->value = "あいう";
    seg->mutable_candidate(0)->content_value = "あいう";
    seg->mutable_candidate(1)->value = "アイウ";
    seg->mutable_candidate(1)->content_value = "アイウ";

    for (size_t i = 0; i < transliteration::NUM_T13N_TYPES; ++i) {
      converter::Candidate* mc = seg->add_meta_candidate();
      mc->key = "あいう";
      mc->content_key = "あいう";
    }
    seg->mutable_meta_candidate(transliteration::HALF_ASCII)->value = "aiu";
    seg->mutable_meta_candidate(transliteration::HALF_ASCII)->content_value =
        "aiu";
    seg->mutable_meta_candidate(transliteration::FULL_ASCII)->value = "ａｉｕ";
    seg->mutable_meta_candidate(transliteration::FULL_ASCII)->content_value =
        "ａｉｕ";

    rewriter->Rewrite(convreq, &segments);

    // Only one ASCII transliteration candidate ("aiu") should be promoted to
    // index 0, and not duplicated with "ａｉｕ".
    EXPECT_EQ(seg->candidates_size(), 3);
    EXPECT_EQ(seg->candidate(0).value, "aiu");
    EXPECT_NE(seg->candidate(1).value, "ａｉｕ");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, PreserveNoVariantsExpansionOnPromotion) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  // Step 1: Learn "Google" with NO_VARIANTS_EXPANSION (e.g. from
  // EnglishVariantsRewriter).
  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    InitSegments(&segments, 1, 2);
    segments.mutable_segment(0)->set_key("ぐーぐる");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->mutable_candidate(1);
    candidate->value = "Google";
    candidate->content_value = "Google";
    candidate->content_key = "ぐーぐる";
    candidate->attributes |= converter::Attribute::NO_VARIANTS_EXPANSION;
    segments.mutable_segment(0)->move_candidate(1, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
  }

  // Step 2: Rewrite "ぐーぐる".
  {
    const ConversionRequest convreq = CreateConversionRequest();
    segments.Clear();
    InitSegments(&segments, 1, 2);
    Segment* seg = segments.mutable_segment(0);
    seg->set_key("ぐーぐる");
    seg->mutable_candidate(0)->value = "グーグル";
    seg->mutable_candidate(0)->content_value = "グーグル";
    seg->mutable_candidate(1)->value = "Google";
    seg->mutable_candidate(1)->content_value = "Google";
    seg->mutable_candidate(1)->attributes |=
        converter::Attribute::NO_VARIANTS_EXPANSION;

    rewriter->Rewrite(convreq, &segments);

    EXPECT_EQ(seg->candidate(0).value, "Google");
    EXPECT_TRUE(seg->candidate(0).attributes &
                converter::Attribute::NO_VARIANTS_EXPANSION);
  }
}

TEST_F(UserSegmentHistoryRewriterTest, SupportInnerSegmentsOnLearning) {
  request_test_util::FillMobileRequest(request_.get());
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  {
    segments.Clear();
    InitSegments(&segments, 1, 2);
    constexpr absl::string_view kKey = "わたしのなまえはなかのです";
    constexpr absl::string_view kValue = "私の名前は中野です";
    segments.mutable_segment(0)->set_key(kKey);
    converter::Candidate* candidate =
        segments.mutable_segment(0)->mutable_candidate(1);

    candidate->value = kValue;
    candidate->content_value = kValue;
    candidate->key = kKey;
    candidate->content_key = kKey;
    candidate->inner_segment_boundary = converter::BuildInnerSegmentBoundary(
        {{12, 6, 9, 3},    // "わたしの, 私の", "わたし, 私"
         {12, 9, 9, 6},    // "なまえは, 名前は", "なまえ, 名前"
         {15, 12, 9, 6}},  // "なかのです, 中野です", "なかの, 中野"
        candidate->key, candidate->value);
    candidate->lid = 10;
    candidate->rid = 20;

    segments.mutable_segment(0)->move_candidate(1, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);

    const ConversionRequest default_mobile_convreq = CreateConversionRequest();
    {
      const Segments learning_segments = UserSegmentHistoryRewriterTestPeer::
          MakeLearningSegmentsFromInnerSegments(default_mobile_convreq,
                                                segments);
      EXPECT_EQ(learning_segments.segments_size(), 3);
      EXPECT_EQ(learning_segments.segment(0).key(), "わたしの");
      EXPECT_EQ(learning_segments.segment(0).candidate(0).key, "わたしの");
      EXPECT_EQ(learning_segments.segment(0).candidate(0).value, "私の");
      EXPECT_EQ(learning_segments.segment(0).candidate(0).content_key,
                "わたし");
      EXPECT_EQ(learning_segments.segment(0).candidate(0).content_value, "私");
      EXPECT_EQ(learning_segments.segment(0).candidate(0).lid, 10);
      EXPECT_EQ(learning_segments.segment(0).candidate(0).rid, 10);
      EXPECT_EQ(learning_segments.segment(0).segment_type(),
                Segment::FIXED_VALUE);

      EXPECT_EQ(learning_segments.segment(1).key(), "なまえは");
      EXPECT_EQ(learning_segments.segment(1).candidate(0).key, "なまえは");
      EXPECT_EQ(learning_segments.segment(1).candidate(0).value, "名前は");
      EXPECT_EQ(learning_segments.segment(1).candidate(0).content_key,
                "なまえ");
      EXPECT_EQ(learning_segments.segment(1).candidate(0).content_value,
                "名前");
      EXPECT_EQ(learning_segments.segment(1).candidate(0).lid, 0);
      EXPECT_EQ(learning_segments.segment(1).candidate(0).rid, 0);
      EXPECT_EQ(learning_segments.segment(1).segment_type(),
                Segment::FIXED_VALUE);

      EXPECT_EQ(learning_segments.segment(2).key(), "なかのです");
      EXPECT_EQ(learning_segments.segment(2).candidate(0).key, "なかのです");
      EXPECT_EQ(learning_segments.segment(2).candidate(0).value, "中野です");
      EXPECT_EQ(learning_segments.segment(2).candidate(0).content_key,
                "なかの");
      EXPECT_EQ(learning_segments.segment(2).candidate(0).content_value,
                "中野");
      EXPECT_EQ(learning_segments.segment(2).candidate(0).lid, 20);
      EXPECT_EQ(learning_segments.segment(2).candidate(0).rid, 20);
      EXPECT_EQ(learning_segments.segment(2).segment_type(),
                Segment::FIXED_VALUE);
    }

    rewriter->Finish(default_mobile_convreq, segments);
  }

  {
    // Inner segment boundary with size 1 may have better information.
    segments.Clear();
    InitSegments(&segments, 1, 2);
    constexpr absl::string_view kKey = "わたしの";
    constexpr absl::string_view kValue = "私の";
    segments.mutable_segment(0)->set_key(kKey);
    converter::Candidate* candidate =
        segments.mutable_segment(0)->mutable_candidate(1);

    candidate->value = kValue;
    candidate->content_value = kValue;
    candidate->key = kKey;
    candidate->content_key = kKey;
    // "わたしの, 私の", "わたし, 私"
    candidate->inner_segment_boundary = converter::BuildInnerSegmentBoundary(
        {{12, 6, 9, 3}}, candidate->key, candidate->value);
    candidate->lid = 10;
    candidate->rid = 10;

    segments.mutable_segment(0)->move_candidate(1, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);

    const ConversionRequest default_mobile_convreq = CreateConversionRequest();
    {
      const Segments learning_segments = UserSegmentHistoryRewriterTestPeer::
          MakeLearningSegmentsFromInnerSegments(default_mobile_convreq,
                                                segments);
      EXPECT_EQ(learning_segments.segments_size(), 1);
      EXPECT_EQ(learning_segments.segment(0).key(), "わたしの");
      EXPECT_EQ(learning_segments.segment(0).candidate(0).key, "わたしの");
      EXPECT_EQ(learning_segments.segment(0).candidate(0).value, "私の");
      EXPECT_EQ(learning_segments.segment(0).candidate(0).content_key,
                "わたし");
      EXPECT_EQ(learning_segments.segment(0).candidate(0).content_value, "私");
      EXPECT_EQ(learning_segments.segment(0).candidate(0).lid, 10);
      EXPECT_EQ(learning_segments.segment(0).candidate(0).rid, 10);
      EXPECT_EQ(learning_segments.segment(0).segment_type(),
                Segment::FIXED_VALUE);
    }

    rewriter->Finish(default_mobile_convreq, segments);
  }

  {
    segments.Clear();
    InitSegments(&segments, 1, 2);
    segments.mutable_segment(0)->set_key("なかの");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->mutable_candidate(0);
    candidate->value = "中埜";
    candidate->content_value = "中埜";
    candidate->content_key = "なかの";
    candidate->content_key = "なかの";

    candidate = segments.mutable_segment(0)->mutable_candidate(1);
    candidate->value = "中野";
    candidate->content_value = "中野";
    candidate->content_key = "なかの";
    candidate->content_key = "なかの";

    const ConversionRequest default_mobile_convreq = CreateConversionRequest();
    EXPECT_TRUE(rewriter->Rewrite(default_mobile_convreq, &segments));
    EXPECT_EQ(segments.segment(0).candidate(0).value, "中野");
  }
}

TEST_F(UserSegmentHistoryRewriterTest, Revert) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());

  {
    InitSegments(&segments, 1, 2);
    segments.mutable_segment(0)->set_key("abc");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->mutable_candidate(1);
    candidate->value = "ａｂｃ";
    candidate->content_value = "ａｂｃ";
    candidate->content_key = "abc";
    segments.mutable_segment(0)->move_candidate(1, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    const ConversionRequest convreq = CreateConversionRequest();
    segments.set_revert_id(10);
    rewriter->Finish(convreq, segments);
  }

  rewriter->Revert(segments);

  {
    segments.Clear();
    InitSegments(&segments, 1, 2);
    segments.mutable_segment(0)->set_key("abc");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->mutable_candidate(1);
    candidate->value = "ａｂｃ";
    candidate->content_value = "ａｂｃ";
    candidate->content_key = "abc";
    candidate->content_key = "abc";
    const ConversionRequest convreq = CreateConversionRequest();
    EXPECT_FALSE(rewriter->Rewrite(convreq, &segments));
  }
}

}  // namespace
TEST_F(UserSegmentHistoryRewriterTest,
       WidthInvariantHistoryMatchingPreservesInnerSegmentBoundary) {
  Segments segments;
  std::unique_ptr<UserSegmentHistoryRewriter> rewriter(
      CreateUserSegmentHistoryRewriter());
  rewriter->Clear();

  const ConversionRequest convreq = CreateConversionRequest();

  // Learn "２日" (full-width) for "ふつか".
  {
    InitSegments(&segments, 1, 2);
    segments.mutable_segment(0)->set_key("ふつか");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->mutable_candidate(1);
    candidate->key = "ふつか";
    candidate->content_key = "ふつか";
    candidate->value = "２日";
    candidate->content_value = "２日";
    segments.mutable_segment(0)->move_candidate(1, 0);
    segments.mutable_segment(0)->mutable_candidate(0)->attributes |=
        converter::Attribute::RERANKED;
    segments.mutable_segment(0)->set_segment_type(Segment::FIXED_VALUE);
    rewriter->Finish(convreq, segments);
  }

  // Rewrite a segment where "2日" (half-width) has an inner_segment_boundary.
  // USHR matches width-invariantly and promotes "2日" to top, without modifying
  // its value or boundary (normalization is deferred to VariantsRewriter).
  {
    segments.Clear();
    InitSegments(&segments, 1, 2);
    segments.mutable_segment(0)->set_key("ふつか");
    converter::Candidate* candidate =
        segments.mutable_segment(0)->mutable_candidate(1);
    candidate->key = "ふつか";
    candidate->content_key = "ふつか";
    candidate->value = "2日";
    candidate->content_value = "2日";
    candidate->inner_segment_boundary = converter::BuildInnerSegmentBoundary(
        {{strlen("ふつか"), strlen("2日"), strlen("ふつか"), strlen("2日")}},
        candidate->key, candidate->value);

    EXPECT_TRUE(rewriter->Rewrite(convreq, &segments));
    const converter::Candidate& top = segments.segment(0).candidate(0);
    EXPECT_EQ(top.value, "2日");
    EXPECT_EQ(top.content_value, "2日");
    EXPECT_EQ(top.inner_segment_boundary,
              converter::BuildInnerSegmentBoundary(
                  {{strlen("ふつか"), strlen("2日"), strlen("ふつか"),
                    strlen("2日")}},
                  "ふつか", "2日"));
  }
}

}  // namespace mozc
