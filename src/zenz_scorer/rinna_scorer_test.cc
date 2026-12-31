// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "zenz_scorer/rinna_scorer.h"

#include <chrono>
#include <cmath>
#include <cstdlib>
#include <future>
#include <memory>
#include <string>
#include <vector>

#include "llama.h"
#include "testing/gunit.h"

namespace mozc::zenz_scorer {
namespace {

TEST(RinnaScorerTest, UnavailableModelDoesNotReturnScores) {
  RinnaScorer scorer;
  EXPECT_TRUE(scorer.Score("", {"朝", "麻"}).empty());
  EXPECT_FALSE(scorer.Load(""));
  EXPECT_FALSE(scorer.Load(std::string("a\0b", 3)));
  EXPECT_TRUE(scorer.Score("早い", {"朝", "麻"}).empty());
}

TEST(RinnaScorerTest, UnavailableOrPendingLoadIsNotAdvertised) {
  EXPECT_FALSE(IsRinnaReady({}));
  std::promise<std::unique_ptr<RinnaScorer>> pending;
  const auto load = pending.get_future().share();
  EXPECT_FALSE(IsRinnaReady(load));
  pending.set_value(nullptr);
  EXPECT_FALSE(IsRinnaReady(load));
  const auto failed = StartRinnaLoad("");
  ASSERT_TRUE(failed.valid());
  ASSERT_EQ(failed.wait_for(std::chrono::seconds(5)),
            std::future_status::ready);
  EXPECT_FALSE(IsRinnaReady(failed));
}

class LoadedRinnaTest : public testing::Test {
 protected:
  static void SetUpTestSuite() { llama_backend_init(); }
  static void TearDownTestSuite() { llama_backend_free(); }

  void SetUp() override {
    const char* path = std::getenv("TITIQ_RINNA_TEST_MODEL");
    if (!path || !*path) GTEST_SKIP() << "TITIQ_RINNA_TEST_MODEL is not set";
    ASSERT_TRUE(scorer_.Load(path));
  }

  RinnaScorer scorer_;
};

TEST_F(LoadedRinnaTest, StartsBeforeAnyRequestAndStaysReady) {
  const auto load = StartRinnaLoad(std::getenv("TITIQ_RINNA_TEST_MODEL"));
  ASSERT_TRUE(load.valid());
  ASSERT_EQ(load.wait_for(std::chrono::seconds(30)), std::future_status::ready);
  ASSERT_TRUE(IsRinnaReady(load));
  EXPECT_EQ(load.get()->Score("甘い", {"雨", "飴"}).size(), 2);
  EXPECT_TRUE(IsRinnaReady(load));
}

TEST_F(LoadedRinnaTest, SharedPrefixAndIndependentCalls) {
  // Adding an unrelated alternative shortens the prefix we can skip. The
  // difference between the original two candidates should be unchanged.
  const std::string a = "朝の電車が遅れた";
  const std::string b = "朝の電車が送れた";
  const auto pair = scorer_.Score("今日は", {a, b});
  ASSERT_EQ(pair.size(), 2);
  EXPECT_TRUE(std::isfinite(pair[0]));
  EXPECT_TRUE(std::isfinite(pair[1]));
  EXPECT_NE(pair[0], pair[1]);
  const auto other = scorer_.Score("", {a, "朝", a});
  ASSERT_EQ(other.size(), 3);
  EXPECT_DOUBLE_EQ(other[0], other[2]);
  const auto batch = scorer_.Score("今日は", {b, "夕方の空", a});
  ASSERT_EQ(batch.size(), 3);
  EXPECT_NEAR(pair[0] - pair[1], batch[2] - batch[0], 0.05);
}

TEST_F(LoadedRinnaTest, NormalizationOnlyAffectsModelInput) {
  const std::vector<std::string> forms = {"第３回", "第3回", "第4回"};
  const auto scores = scorer_.Score("", forms);
  ASSERT_EQ(scores.size(), forms.size());
  EXPECT_DOUBLE_EQ(scores[0], scores[1]);
  EXPECT_NE(scores[0], scores[2]);
  EXPECT_EQ(forms[0], "第３回");
}

TEST_F(LoadedRinnaTest, RejectWholeBatchAndRecover) {
  EXPECT_TRUE(scorer_.Score("", {}).empty());
  EXPECT_TRUE(scorer_.Score("", {"", "空"}).empty());
  EXPECT_TRUE(scorer_.Score(" ", {"空", "空白"}).empty());
  EXPECT_TRUE(scorer_.Score("\xff", {"空", "空白"}).empty());
  EXPECT_TRUE(scorer_.Score("", {"朝", std::string(4097, 'x')}).empty());
  EXPECT_TRUE(scorer_.Score("", std::vector<std::string>(17, "雨")).empty());
  const auto scores = scorer_.Score("", std::vector<std::string>(16, "雨"));
  ASSERT_EQ(scores.size(), 16);
  for (double score : scores) EXPECT_DOUBLE_EQ(score, scores.front());
  EXPECT_FALSE(scorer_.Load(""));
  EXPECT_TRUE(scorer_.Score("", {"雨", "飴"}).empty());
}

}  // namespace
}  // namespace mozc::zenz_scorer
