// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "session/zenz_continuation_predictor.h"

#include <chrono>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "base/file/temp_dir.h"
#include "base/system_util.h"
#include "session/zenz_feedback_store.h"
#include "session/zenz_live_corrector.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc {
namespace session {
namespace {

// Answers every prompt with |answer| and keeps the prompts.
class FakeClient : public ZenzClient {
 public:
  struct Log {
    std::mutex mu;
    std::vector<std::string> prompts;
  };
  FakeClient(std::string answer, std::shared_ptr<Log> log)
      : answer_(std::move(answer)), log_(std::move(log)) {}

  bool IsAvailable() const override { return true; }
  ZenzLiveResponse Convert(const ZenzLiveRequest& request) override {
    {
      std::lock_guard<std::mutex> lock(log_->mu);
      log_->prompts.push_back(request.prompt);
    }
    ZenzLiveResponse response;
    response.generation = request.generation;
    response.ok = !answer_.empty();
    response.value = answer_;
    return response;
  }

 private:
  const std::string answer_;
  const std::shared_ptr<Log> log_;
};

// Takes the continuation once the worker had time to answer.
std::string TakeLater(ZenzContinuationPredictor* predictor, const std::string& text) {
  std::this_thread::sleep_for(std::chrono::milliseconds(100));
  return predictor->Take(text);
}

TEST(TrimZenzContinuationTest, KeepsTheFirstSentence) {
  EXPECT_EQ(TrimZenzContinuation("なっております。"), "なっております。");
  EXPECT_EQ(TrimZenzContinuation("おります。こちらの"), "おります。");
  EXPECT_EQ(TrimZenzContinuation("です！よろしく"), "です！");
  EXPECT_EQ(TrimZenzContinuation("よろしくお願いいたします。"), "よろしくお願いいたします。");
}

TEST(TrimZenzContinuationTest, DropsWhatIsNotWorthAKey) {
  EXPECT_EQ(TrimZenzContinuation(""), "");
  EXPECT_EQ(TrimZenzContinuation("、"), "");
  EXPECT_EQ(TrimZenzContinuation("。"), "");
  EXPECT_EQ(TrimZenzContinuation("は"), "");
  // A fragment that does not finish the sentence.
  EXPECT_EQ(TrimZenzContinuation("していくと、"), "");
  EXPECT_EQ(TrimZenzContinuation("良くて"), "");
  EXPECT_EQ(TrimZenzContinuation("から徒歩1分の"), "");
  EXPECT_EQ(TrimZenzContinuation("、そして"), "");
  // Emoji, variation selectors and Zenz's own markers.
  EXPECT_EQ(TrimZenzContinuation("\xEF\xB8\x8F。\xEF\xB8\x8F。"), "");
  EXPECT_EQ(TrimZenzContinuation("です\xF0\x9F\x98\x80"), "");
  EXPECT_EQ(TrimZenzContinuation("です\xEE\xB8\x80カナ"), "");
}

TEST(ZenzContinuationPredictorTest, AnswersForTheTextItWasAskedAbout) {
  auto log = std::make_shared<FakeClient::Log>();
  ZenzContinuationPredictor predictor(std::make_unique<FakeClient>("なっております。こちら", log));

  predictor.Request("田中様", "いつもお世話に", "", 100);
  EXPECT_EQ(TakeLater(&predictor, "いつもお世話に"), "なっております。");
  {
    std::lock_guard<std::mutex> lock(log->mu);
    ASSERT_EQ(log->prompts.size(), 1);
    EXPECT_EQ(log->prompts[0], "\xEE\xB8\x82田中様いつもお世話に");
  }
  // Taken once.
  EXPECT_EQ(TakeLater(&predictor, "いつもお世話に"), "");

  // Committed as something else: the answer does not fit.
  predictor.Request("", "いつもお世話に", "", 100);
  EXPECT_EQ(TakeLater(&predictor, "いつもお世話2"), "");
  EXPECT_EQ(TakeLater(&predictor, "いつもお世話に"), "");
}

TEST(ZenzContinuationPredictorTest, DoesNotWaitForTheAnswer) {
  auto log = std::make_shared<FakeClient::Log>();
  ZenzContinuationPredictor predictor(std::make_unique<FakeClient>("なっております。", log));
  predictor.Request("", "いつもお世話に", "", 100);
  predictor.Cancel();
  EXPECT_EQ(TakeLater(&predictor, "いつもお世話に"), "");
}

TEST(ZenzContinuationPredictorTest, DoesNotAskAfterAFinishedSentence) {
  auto log = std::make_shared<FakeClient::Log>();
  ZenzContinuationPredictor predictor(std::make_unique<FakeClient>("それでは、", log));
  predictor.Request("", "確認しました。", "", 100);
  EXPECT_EQ(TakeLater(&predictor, "確認しました。"), "");
  std::lock_guard<std::mutex> lock(log->mu);
  EXPECT_TRUE(log->prompts.empty());
}

TEST(ZenzContinuationPredictorTest, ReadsOnlyTheEndOfALongText) {
  auto log = std::make_shared<FakeClient::Log>();
  ZenzContinuationPredictor predictor(std::make_unique<FakeClient>("です。", log));
  std::string context;
  for (int i = 0; i < 60; ++i) context += "あ";
  predictor.Request(context, "い", "", 100);
  EXPECT_EQ(TakeLater(&predictor, "い"), "です。");
  std::string expected = "\xEE\xB8\x82";
  for (int i = 0; i < 47; ++i) expected += "あ";
  expected += "い";
  std::lock_guard<std::mutex> lock(log->mu);
  ASSERT_EQ(log->prompts.size(), 1);
  EXPECT_EQ(log->prompts[0], expected);
}

// Keeps what the tests remember in a profile of their own.
class ZenzContinuationFeedbackTest : public ::testing::Test {
 protected:
  ZenzContinuationFeedbackTest()
      : old_profile_(SystemUtil::GetUserProfileDirectory()),
        profile_(mozc::testing::MakeTempDirectoryOrDie()) {
    SystemUtil::SetUserProfileDirectory(profile_.path());
  }
  ~ZenzContinuationFeedbackTest() override { SystemUtil::SetUserProfileDirectory(old_profile_); }

  ZenzFeedbackStore store_;

 private:
  const std::string old_profile_;
  TempDirectory profile_;
};

TEST_F(ZenzContinuationFeedbackTest, OffersThePredictionUntilToldOtherwise) {
  EXPECT_EQ(ChooseZenzContinuation(store_, "ありがとう", "ございます。", true), "ございます。");
  EXPECT_EQ(ChooseZenzContinuation(store_, "ありがとう", "", true), "");
}

TEST_F(ZenzContinuationFeedbackTest, AContinuationDeclinedTwiceIsNotOfferedAgain) {
  RecordZenzContinuationFeedback(&store_, "誕生日おめでとう", "ございます。", false);
  // Once may be a slip of the finger.
  EXPECT_EQ(ChooseZenzContinuation(store_, "誕生日おめでとう", "ございます。", true),
            "ございます。");
  RecordZenzContinuationFeedback(&store_, "誕生日おめでとう", "ございます。", false);
  EXPECT_EQ(ChooseZenzContinuation(store_, "誕生日おめでとう", "ございます。", true), "");
  // Another continuation of the same text, and the same one after another
  // text, are still offered.
  EXPECT_EQ(ChooseZenzContinuation(store_, "誕生日おめでとう", "！", true), "！");
  EXPECT_EQ(ChooseZenzContinuation(store_, "ありがとう", "ございます。", true), "ございます。");
}

TEST_F(ZenzContinuationFeedbackTest, ATakenContinuationIsOfferedWithoutThePrediction) {
  RecordZenzContinuationFeedback(&store_, "よろしく", "お願いします。", true);
  // Zenz has not answered yet.
  EXPECT_EQ(ChooseZenzContinuation(store_, "よろしく", "", true), "お願いします。");
  // What the user took comes before what Zenz says this time.
  EXPECT_EQ(ChooseZenzContinuation(store_, "よろしく", "ね！", true), "お願いします。");
  EXPECT_EQ(ChooseZenzContinuation(store_, "よろしくね", "", true), "");
}

TEST_F(ZenzContinuationFeedbackTest, DecliningATakenContinuationTwiceEndsIt) {
  RecordZenzContinuationFeedback(&store_, "よろしく", "お願いします。", true);
  RecordZenzContinuationFeedback(&store_, "よろしく", "お願いします。", false);
  EXPECT_EQ(ChooseZenzContinuation(store_, "よろしく", "", true), "お願いします。");
  RecordZenzContinuationFeedback(&store_, "よろしく", "お願いします。", false);
  EXPECT_EQ(ChooseZenzContinuation(store_, "よろしく", "", true), "");
  EXPECT_EQ(ChooseZenzContinuation(store_, "よろしく", "お願いします。", true), "");
  EXPECT_EQ(ChooseZenzContinuation(store_, "よろしく", "ね！", true), "ね！");
}

TEST_F(ZenzContinuationFeedbackTest, NothingRememberedIsReadInIncognito) {
  RecordZenzContinuationFeedback(&store_, "よろしく", "お願いします。", true);
  RecordZenzContinuationFeedback(&store_, "ありがとう", "ございます。", false);
  RecordZenzContinuationFeedback(&store_, "ありがとう", "ございます。", false);
  EXPECT_EQ(ChooseZenzContinuation(store_, "よろしく", "", false), "");
  EXPECT_EQ(ChooseZenzContinuation(store_, "ありがとう", "ございます。", false), "ございます。");
}

TEST_F(ZenzContinuationFeedbackTest, AnEditedFileCannotOfferWhatWouldNotBeOffered) {
  // As if edited by hand: a fragment that does not finish the sentence.
  store_.RecordAccepted("今日は天気が", "continuation", "良くて");
  EXPECT_EQ(ChooseZenzContinuation(store_, "今日は天気が", "", true), "");
}

}  // namespace
}  // namespace session
}  // namespace mozc
