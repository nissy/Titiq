// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "zenz_scorer/rinna_scorer.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <future>
#include <memory>
#include <string>
#include <utility>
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

TEST_F(LoadedRinnaTest, ShortReviewDoesNotAffectFollowingRequests) {
  const std::vector<std::string> words{"朝の電車が遅れた", "朝の電車が送れた"};
  const auto initial = scorer_.Score("今日は", words);
  const auto gains = scorer_.ContextGains("今日は", words);
  ASSERT_EQ(initial.size(), 2);
  ASSERT_EQ(gains.size(), 2);
  const std::pair normal{4, 4};
  ASSERT_EQ(scorer_.ThreadCountsForTesting(), normal);
  for (auto budget : {40u, 41u, 50u, 1u, 0u}) {
    SCOPED_TRACE(budget);
    const auto expected = budget && budget <= 40 ? std::pair{1, 1} : normal;
    // The first stop check precedes decode. Observe the actual llama
    // settings from its abort callback without changing the model.
    std::pair<int, int> observed;
    int checks = 0;
    int first_graph_check = 2;
    const auto observe = [&] {
      if (++checks == first_graph_check)
        observed = scorer_.ThreadCountsForTesting();
      return false;
    };
    const auto pair = scorer_.Score("今日は", words, observe, budget);
    EXPECT_EQ(observed, expected);
    EXPECT_EQ(scorer_.ThreadCountsForTesting(), normal);
    ASSERT_EQ(pair.size(), 2);
    EXPECT_NEAR(pair[0] - pair[1], initial[0] - initial[1], 0.05);
    EXPECT_EQ(pair[0] > pair[1], initial[0] > initial[1]);
    checks = 0;
    observed = {};
    const auto cancel = [&] {
      observe();
      return checks >= first_graph_check;
    };
    EXPECT_TRUE(scorer_.Score("昨日は", words, cancel, budget).empty());
    EXPECT_EQ(observed, expected);
    EXPECT_EQ(scorer_.ThreadCountsForTesting(), normal);
    EXPECT_EQ(scorer_.Score("今日は", words), initial);
    // Paired scoring has two checks before the graph callback.
    checks = 0;
    first_graph_check = 3;
    observed = {};
    const auto next = scorer_.ContextGains("今日は", words, observe);
    EXPECT_EQ(observed, normal);
    ASSERT_EQ(next.size(), gains.size());
    for (size_t i = 0; i < next.size(); ++i) {
      EXPECT_DOUBLE_EQ(next[i].gain, gains[i].gain);
      EXPECT_DOUBLE_EQ(next[i].with_context, gains[i].with_context);
    }
  }
}

TEST_F(LoadedRinnaTest, HomophoneGainsMatchTwoIndependentPasses) {
  const std::string context = "小説家の";
  const auto compare = [&](const std::vector<std::string>& words) {
    const auto with = scorer_.Score(context, words);
    const auto without = scorer_.Score("", words);
    const auto gains = scorer_.ContextGains(context, words);
    ASSERT_EQ(with.size(), words.size());
    ASSERT_EQ(without.size(), words.size());
    ASSERT_EQ(gains.size(), words.size());
    for (size_t i = 0; i < words.size(); ++i) {
      EXPECT_NEAR(gains[i].gain, with[i] - without[i], 0.05);
      EXPECT_NEAR(gains[i].with_context, with[i], 0.05);
    }
  };
  compare({"朝の電車が遅れた", "朝の電車が送れた"});
  compare({"講演", "公園", "公演", "後援", "口演", "好演", "高遠", "公苑"});
  EXPECT_TRUE(
      scorer_.ContextGains(context, std::vector<std::string>(9, "朝")).empty());
  EXPECT_TRUE(scorer_.ContextGains("", {"雨", "飴"}).empty());
  EXPECT_TRUE(
      scorer_.ContextGains(context, {"雨", "飴"}, [] { return true; }).empty());
  compare({"朝", "朝の電車", "朝の電車が"});
}

TEST_F(LoadedRinnaTest, PrefixChainsAcrossFourRowBoundary) {
  // Check the actual tokenizer before reasoning about batch dimensions.
  auto params = llama_model_default_params();
  params.vocab_only = true;
  static ggml_backend_dev_t no_devices[] = {nullptr};
  params.devices = no_devices;
  std::unique_ptr<llama_model, decltype(&llama_model_free)> model(
      llama_model_load_from_file(std::getenv("TITIQ_RINNA_TEST_MODEL"), params),
      llama_model_free);
  ASSERT_NE(model, nullptr);
  const llama_vocab* vocab = llama_model_get_vocab(model.get());
  // Find a stable token prefix chain without assuming a character is a token.
  const std::vector<std::string> units = {"朝",  "雨", "猫", "海", "鳥", "星",
                                          "the", "a",  "I",  "to", "in", "of"};
  std::vector<std::string> chain;
  for (const std::string& unit : units) {
    chain.clear();
    std::string text;
    std::vector<llama_token> previous;
    for (int i = 1; i <= 5; ++i) {
      if (i > 1) text += " ";
      text += unit;
      llama_token tokens[8];
      if (llama_tokenize(vocab, text.data(), text.size(), tokens, 8, false,
                         false) != i ||
          !std::equal(previous.begin(), previous.end(), tokens))
        break;
      previous.assign(tokens, tokens + i);
      chain.push_back(text);
    }
    if (chain.size() == 5) break;
  }
  ASSERT_EQ(chain.size(), 5);
  // The last token is predicted but not decoded. With a one-token candidate
  // the scorer starts at the first prediction and returns all output rows.
  // BOS gives 3/3, a two-token context gives 4/3 (input/output rows).
  for (const std::string& context : {std::string(), chain[1]}) {
    const auto pair = scorer_.Score(context, {chain[0], chain[2]});
    ASSERT_EQ(pair.size(), 2);
    const auto reversed =
        scorer_.Score(context, {chain[2], chain[2], chain[0]});
    ASSERT_EQ(reversed.size(), 3);
    EXPECT_DOUBLE_EQ(reversed[0], reversed[1]);
    EXPECT_DOUBLE_EQ(reversed[0], pair[1]);
    EXPECT_DOUBLE_EQ(reversed[2], pair[0]);
    // Growing the same branch adds one real row without changing the
    // earlier predictions. The short candidate is now the last sequence.
    const auto extended =
        scorer_.Score(context, {chain[3], chain[2], chain[0]});
    ASSERT_EQ(extended.size(), 3);
    EXPECT_NEAR(extended[1], pair[1], 0.001);
    EXPECT_NEAR(extended[2], pair[0], 0.001);
  }
  // Three input rows but only one requested output, at the final position.
  const auto single = scorer_.Score("", {chain[2]});
  const auto duplicate = scorer_.Score("", {chain[2], chain[2]});
  ASSERT_EQ(single.size(), 1);
  ASSERT_EQ(duplicate.size(), 2);
  EXPECT_DOUBLE_EQ(single[0], duplicate[0]);
  EXPECT_DOUBLE_EQ(single[0], duplicate[1]);

  // Five output rows do not split evenly across four workers. The fifth
  // prediction alone must equal the increment over the four-token prefix.
  const auto five = scorer_.Score("", {chain[0], chain[3], chain[4]});
  const auto last = scorer_.Score("", {chain[4]});
  ASSERT_EQ(five.size(), 3);
  ASSERT_EQ(last.size(), 1);
  EXPECT_NEAR(five[2] - five[1], last[0], 0.001);

  // Each two-token candidate contributes one decoded row to the shared
  // 510-token context, provided their initial tokens are distinct.
  std::string context = chain[0];
  for (int i = 1; i < 510; ++i) context += " " + chain[0];
  llama_token tokens[512];
  ASSERT_EQ(llama_tokenize(vocab, context.data(), context.size(), tokens, 512,
                           false, false),
            510);
  std::vector<llama_token> first;
  std::vector<std::string> branches;
  for (const auto& unit : units) {
    const std::string text = unit + " " + chain[0];
    if (llama_tokenize(vocab, text.data(), text.size(), tokens, 512, false,
                       false) != 2 ||
        std::find(first.begin(), first.end(), tokens[0]) != first.end()) {
      continue;
    }
    first.push_back(tokens[0]);
    branches.push_back(text);
    if (branches.size() == 3) break;
  }
  ASSERT_EQ(branches.size(), 3);
  const auto& a = branches[0];
  const auto& b = branches[1];
  const auto below = scorer_.Score(context, {a});
  ASSERT_EQ(below.size(), 1);
  EXPECT_TRUE(std::isfinite(below[0]));
  const auto repeated = scorer_.Score(context, {a, a});
  ASSERT_EQ(repeated.size(), 2);
  EXPECT_DOUBLE_EQ(repeated[0], below[0]);
  EXPECT_DOUBLE_EQ(repeated[1], below[0]);
  const auto full = scorer_.Score(context, {a, b});
  ASSERT_EQ(full.size(), 2);
  EXPECT_TRUE(scorer_.Score(context, branches).empty());
  const auto recovered = scorer_.Score(context, {b, a, b});
  ASSERT_EQ(recovered.size(), 3);
  EXPECT_NEAR(recovered[0], full[1], 0.001);
  EXPECT_NEAR(recovered[1], full[0], 0.001);
  EXPECT_DOUBLE_EQ(recovered[0], recovered[2]);
}

TEST_F(LoadedRinnaTest, InterruptedDecodeDoesNotAffectNextBatch) {
  const std::vector<std::string> candidates = {"朝", "朝の電車",
                                               "朝の電車が遅れた"};
  const auto expected = scorer_.Score("今日は", candidates);
  ASSERT_EQ(expected.size(), candidates.size());
  // The first check precedes decode. Cancel from the graph callback.
  int checks = 0;
  const auto stopped = scorer_.Score("昨日は", {"夕方の空", "夕方の雲"},
                                     [&] { return ++checks >= 2; });
  EXPECT_GE(checks, 2);
  EXPECT_TRUE(stopped.empty());
  const auto next = scorer_.Score("今日は", candidates);
  ASSERT_EQ(next.size(), expected.size());
  for (size_t i = 0; i < expected.size(); ++i) {
    EXPECT_DOUBLE_EQ(next[i], expected[i]);
  }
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
