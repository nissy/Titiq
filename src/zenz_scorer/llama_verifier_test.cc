// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "zenz_scorer/llama_verifier.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <memory>
#include <string>
#include <vector>

#include "testing/gunit.h"
#include "zenz/zenz_token_info.h"
#include "zenz/zenz_wire_protocol.h"

namespace mozc::zenz_scorer {
namespace {

// The model is large and not in the repository: the test runs with
// MOZCOT_ZENZ_TEST_MODEL set to it (tools/mozcot_verify stages it), and
// skips otherwise.
std::string ModelPath() {
  const char* path = std::getenv("MOZCOT_ZENZ_TEST_MODEL");
  return path == nullptr ? std::string() : std::string(path);
}

constexpr char kPrompt[] = "カタガコル";
constexpr char kTarget[] = "肩がこる";

bool SameTokens(const std::vector<zenz::ZenzTokenInfo>& a,
                const std::vector<zenz::ZenzTokenInfo>& b) {
  if (a.size() != b.size()) return false;
  for (size_t i = 0; i < a.size(); ++i) {
    // Evaluated in other batches, the values may differ in the last bits.
    if (a[i].bytes != b[i].bytes ||
        std::abs(a[i].logprob - b[i].logprob) > 1e-3) {
      return false;
    }
  }
  return true;
}

class LlamaVerifierTest : public ::testing::TestWithParam<bool> {};

const std::string kContext = "\xEE\xB8\x82";   // U+EE02
const std::string kProfile = "\xEE\xB8\x83";   // U+EE03
const std::string kTopic = "\xEE\xB8\x84";     // U+EE04
const std::string kStyle = "\xEE\xB8\x85";     // U+EE05
const std::string kSettings = "\xEE\xB8\x86";  // U+EE06
const std::string kReading = "\xEE\xB8\x80";   // U+EE00
const std::string kOutput = "\xEE\xB8\x81";    // U+EE01

// `chars` characters of `text`, made of 3-byte characters, repeated.
std::string Repeat(const std::string& text, size_t chars) {
  std::string out;
  while (out.size() < chars * 3) out += text;
  out.resize(chars * 3);
  return out;
}

// A token a character, as the model nearly is.
bool CharTokens(std::string_view text, std::vector<int32_t>* tokens) {
  tokens->clear();
  for (const char c : text) {
    if ((static_cast<unsigned char>(c) & 0xC0) != 0x80) {
      tokens->push_back(static_cast<unsigned char>(c));
    }
  }
  return true;
}

// The context gives way from its start, a whole step at a time; then the
// conditions, whole: settings, style, profile, topic. The reading stays.
TEST(LlamaVerifierFitTest, ShortenPromptLevels) {
  const size_t step = LlamaVerifier::kContextDropStepChars;
  const std::string context = Repeat("前の文です", step + 10);
  const std::string rest = kProfile + "学生" + kTopic + "医療" + kStyle +
                           "敬体" + kSettings + "半角" + kReading + "カタ" +
                           kOutput;
  const std::string prompt = kContext + context + rest;
  EXPECT_EQ(LlamaVerifier::PromptLevels(prompt), 2 + 4);
  std::string got;
  ASSERT_TRUE(LlamaVerifier::ShortenPrompt(prompt, 0, &got));
  EXPECT_EQ(got, prompt);
  ASSERT_TRUE(LlamaVerifier::ShortenPrompt(prompt, 1, &got));
  EXPECT_EQ(got, kContext + context.substr(step * 3) + rest);
  ASSERT_TRUE(LlamaVerifier::ShortenPrompt(prompt, 2, &got));
  EXPECT_EQ(got, kContext + rest);
  ASSERT_TRUE(LlamaVerifier::ShortenPrompt(prompt, 3, &got));
  EXPECT_EQ(got, kContext + kProfile + "学生" + kTopic + "医療" + kStyle +
                     "敬体" + kReading + "カタ" + kOutput);
  ASSERT_TRUE(LlamaVerifier::ShortenPrompt(prompt, 4, &got));
  EXPECT_EQ(got, kContext + kProfile + "学生" + kTopic + "医療" + kReading +
                     "カタ" + kOutput);
  ASSERT_TRUE(LlamaVerifier::ShortenPrompt(prompt, 5, &got));
  EXPECT_EQ(got, kContext + kTopic + "医療" + kReading + "カタ" + kOutput);
  ASSERT_TRUE(LlamaVerifier::ShortenPrompt(prompt, 6, &got));
  EXPECT_EQ(got, kContext + kReading + "カタ" + kOutput);
  EXPECT_FALSE(LlamaVerifier::ShortenPrompt(prompt, 7, &got));
  // Without a context or conditions there is nothing to give way.
  EXPECT_EQ(LlamaVerifier::PromptLevels(kReading + "カタ" + kOutput), 0);
}

// Long conditions give way when the context is not enough: the check runs
// whenever the reading and the sentence fit; only when they alone are over
// is it too long.
TEST(LlamaVerifierFitTest, ConditionsGiveWayAfterTheContext) {
  const std::string condition = Repeat("大学で学ぶ", 64);
  const std::string prompt = kContext + Repeat("前の文です", 100) + kProfile +
                             condition + kTopic + condition + kStyle +
                             condition + kSettings + condition + kReading +
                             Repeat("カタガコル", 192) + kOutput;
  std::vector<int32_t> tokens;
  std::string error;
  LlamaVerifier::PromptCut cut;
  // 248 tokens of sentence in a 512-token window.
  ASSERT_TRUE(LlamaVerifier::FitPrompt(prompt, 512 - 248, CharTokens, &tokens,
                                       &error, &cut))
      << error;
  // What gave way is told: the whole context (100 characters, 2 steps) and
  // three conditions.
  EXPECT_EQ(cut.context_steps, 2);
  EXPECT_EQ(cut.conditions, 3);
  EXPECT_LE(tokens.size(), 512 - 248);
  // The fewest left out, in their order: settings, style and profile go,
  // the topic stays.
  const std::string want = kContext + kTopic + condition + kReading +
                           Repeat("カタガコル", 192) + kOutput;
  std::vector<int32_t> want_tokens;
  CharTokens(want, &want_tokens);
  EXPECT_EQ(tokens, want_tokens);

  // The reading alone is over.
  EXPECT_FALSE(LlamaVerifier::FitPrompt(prompt, 190, CharTokens, &tokens,
                                        &error));
  EXPECT_EQ(error, "verifier_too_long");

  // A prompt that fits as it is: nothing gave way.
  ASSERT_TRUE(LlamaVerifier::FitPrompt(prompt, 4096, CharTokens, &tokens,
                                       &error, &cut));
  EXPECT_EQ(cut.context_steps, 0);
  EXPECT_EQ(cut.conditions, 0);
}

// As the reading grows a key at a time past the window, what is kept of the
// context stays the same from key to key, and moves only a step at a time.
TEST(LlamaVerifierFitTest, TrimmedFrontIsStableAsTheReadingGrows) {
  const std::string context = kContext + Repeat("昨日の会議で決まった", 600);
  const std::string reading_all = Repeat("カイギデキマッタ", 200);
  std::vector<int32_t> previous;
  size_t previous_prompt = 0;
  int moves = 0, keys = 0;
  for (size_t n = 1; n <= 200; ++n) {
    const std::string prompt = context + kProfile + "学生" + kReading +
                               reading_all.substr(0, n * 3) + kOutput;
    const size_t sentence = n;  // Grows with the reading.
    std::vector<int32_t> tokens;
    std::string error;
    ASSERT_TRUE(LlamaVerifier::FitPrompt(prompt, 512 - sentence, CharTokens,
                                         &tokens, &error))
        << error;
    // The part before the reading (context and conditions): the reading
    // starts n + 1 tokens before the end.
    const size_t front = tokens.size() - (n + 1) - 1;
    if (!previous.empty()) {
      ++keys;
      const bool same =
          previous_prompt == front &&
          std::equal(tokens.begin(), tokens.begin() + front, previous.begin());
      moves += !same;
    }
    previous = tokens;
    previous_prompt = front;
  }
  // Every key adds two tokens (reading and sentence): the front moves a
  // step once in step / 2 keys, not at every key.
  const int step = LlamaVerifier::kContextDropStepChars;
  EXPECT_LE(moves, 2 * keys / step + 1) << "of " << keys;
  EXPECT_GE(moves, 1);
}

// A model that could not load is not loaded again at every request: requests
// get the error at once until the wait has passed.
TEST(LlamaVerifyBackendTest, LoadIsRetriedOnlyAfterTheWait) {
  const std::string model = ModelPath();
  if (model.empty()) {
    GTEST_SKIP() << "MOZCOT_ZENZ_TEST_MODEL is not set";
  }
  const std::string link =
      std::string(::testing::TempDir()) + "/zenz_backend_model.gguf";
  std::filesystem::remove(link);
  PosixZenzRequest request;
  request.prompt = kPrompt;
  request.verify = true;
  request.verify_target = kTarget;

  for (const bool wait : {true, false}) {
    SCOPED_TRACE(wait ? "with a wait" : "without");
    std::filesystem::remove(link);
    LlamaVerifierOptions options;
    options.model_path = link;
    options.use_gpu = false;
    const PosixZenzBackend backend = CreateLlamaVerifyBackend(
        std::make_shared<LlamaVerifier>(options), 64,
        wait ? std::chrono::steady_clock::duration(std::chrono::hours(1))
             : std::chrono::steady_clock::duration::zero());
    PosixZenzResponse response = backend(request);
    EXPECT_EQ(response.status, zenz::kZenzWireStatusError);
    EXPECT_EQ(response.debug, "verifier_model_load_failed");
    // The model is there now.
    std::filesystem::create_symlink(model, link);
    response = backend(request);
    if (wait) {
      EXPECT_EQ(response.status, zenz::kZenzWireStatusError);
      EXPECT_EQ(response.debug, "verifier_model_load_failed");
    } else {
      EXPECT_EQ(response.status, zenz::kZenzWireStatusOk) << response.debug;
    }
  }
  std::filesystem::remove(link);
}

TEST_P(LlamaVerifierTest, StoppedRequestLeavesTheReuseGood) {
  const std::string model = ModelPath();
  if (model.empty()) {
    GTEST_SKIP() << "MOZCOT_ZENZ_TEST_MODEL is not set";
  }
  LlamaVerifierOptions options;
  options.model_path = model;
  options.use_gpu = GetParam();
  LlamaVerifier verifier(options);
  std::string error;
  ASSERT_TRUE(verifier.Load(&error)) << error;

  // What a check gives evaluated from nothing.
  std::vector<zenz::ZenzTokenInfo> want;
  ASSERT_TRUE(verifier.Verify(kPrompt, kTarget, &want, nullptr, &error))
      << error;

  // Stopped before it starts.
  verifier.SetStop([] { return true; });
  std::vector<zenz::ZenzTokenInfo> got;
  EXPECT_FALSE(verifier.Verify(kPrompt, "方がこる", &got, nullptr, &error));
  EXPECT_EQ(error, "verifier_stopped");

  // Stopped while the model computes: the second time it is asked.
  int asked = 0;
  verifier.SetStop([&asked] { return ++asked >= 2; });
  EXPECT_FALSE(verifier.Verify("ホカノヨミ", "他の読み", &got,
                               nullptr, &error));
  EXPECT_EQ(error, "verifier_stopped");
  EXPECT_GE(asked, 2);

  // The next request is answered as if nothing had been stopped.
  verifier.SetStop(nullptr);
  LlamaVerifierStats stats;
  ASSERT_TRUE(verifier.Verify(kPrompt, kTarget, &got, &stats, &error))
      << error;
  EXPECT_TRUE(SameTokens(got, want));
}

// A context longer than the window gives way: the check is answered, and
// the answer is the one for the context that fits.
TEST_P(LlamaVerifierTest, LongContextGivesWayToTheSentence) {
  const std::string model = ModelPath();
  if (model.empty()) {
    GTEST_SKIP() << "MOZCOT_ZENZ_TEST_MODEL is not set";
  }
  LlamaVerifierOptions options;
  options.model_path = model;
  options.use_gpu = GetParam();
  LlamaVerifier verifier(options);
  std::string error;
  ASSERT_TRUE(verifier.Load(&error)) << error;

  std::string long_context;
  for (int i = 0; i < 120; ++i) {
    long_context += "今日は良い天気です。";
  }
  const std::string context = "\xEE\xB8\x82";
  const std::string profile = "\xEE\xB8\x83学生です";
  const std::string reading = "\xEE\xB8\x80カタガコル\xEE\xB8\x81";
  std::vector<zenz::ZenzTokenInfo> got;
  ASSERT_TRUE(verifier.Verify(context + long_context + profile + reading,
                              "肩がこる", &got, nullptr, &error))
      << error;
  EXPECT_GE(got.size(), 2);  // The sentence and the end.
}


// Long conditions with the longest reading and sentence: the check runs.
TEST_P(LlamaVerifierTest, LongConditionsGiveWayToTheSentence) {
  const std::string model = ModelPath();
  if (model.empty()) {
    GTEST_SKIP() << "MOZCOT_ZENZ_TEST_MODEL is not set";
  }
  LlamaVerifierOptions options;
  options.model_path = model;
  options.use_gpu = GetParam();
  LlamaVerifier verifier(options);
  std::string error;
  ASSERT_TRUE(verifier.Load(&error)) << error;
  const std::string condition = Repeat("大学で情報科学を学ぶ学生です", 64);
  const std::string prompt =
      "\xEE\xB8\x82" + Repeat("昨日の会議で決まった内容を共有します", 200) +
      "\xEE\xB8\x83" + condition + "\xEE\xB8\x84" + condition +
      "\xEE\xB8\x85" + condition + "\xEE\xB8\x86" + condition +
      "\xEE\xB8\x80" + Repeat("カイギデキマッタナイヨウヲキョウユウシマス", 192) +
      "\xEE\xB8\x81";
  std::vector<zenz::ZenzTokenInfo> got;
  LlamaVerifierStats stats;
  EXPECT_TRUE(verifier.Verify(prompt,
                              Repeat("会議で決まった内容を共有します", 248),
                              &got, &stats, &error))
      << error;
  EXPECT_EQ(stats.target_tokens, got.size() - 1);
  // The answer tells that the context and conditions gave way.
  EXPECT_GT(stats.context_steps_dropped, 0);
  EXPECT_GT(stats.conditions_dropped, 0);
}

// Typing on past the window: the shortened context stays the same from key to
// key, so the prompt is evaluated again only now and then (it was at every
// key, about 420 tokens). Prints what was evaluated.
TEST_P(LlamaVerifierTest, LongContextIsReusedFromKeyToKey) {
  const std::string model = ModelPath();
  if (model.empty()) {
    GTEST_SKIP() << "MOZCOT_ZENZ_TEST_MODEL is not set";
  }
  LlamaVerifierOptions options;
  options.model_path = model;
  options.use_gpu = GetParam();
  LlamaVerifier verifier(options);
  std::string error;
  ASSERT_TRUE(verifier.Load(&error)) << error;
  const std::string context =
      "\xEE\xB8\x82" + Repeat("昨日の会議で決まった内容を共有します。", 400) +
      "\xEE\xB8\x83学生です";
  const std::string reading_all = Repeat("カイギデキマッタナイヨウヲキョウユウシマス", 120);
  const std::string sentence_all = Repeat("会議で決まった内容を共有します", 90);
  long total = 0, keys = 0, worst = 0, sentence = 0, moves = 0;
  long long usec = 0;
  for (size_t n = 40; n <= 120; ++n) {
    const std::string prompt = context + "\xEE\xB8\x80" +
                               reading_all.substr(0, n * 3) + "\xEE\xB8\x81";
    std::vector<zenz::ZenzTokenInfo> got;
    LlamaVerifierStats stats;
    ASSERT_TRUE(verifier.Verify(prompt, sentence_all.substr(0, n * 3 * 3 / 4 / 3 * 3),
                                &got, &stats, &error))
        << error;
    const long computed =
        stats.prompt_tokens + stats.target_tokens - stats.reused_tokens;
    if (n > 40) {
      total += computed;
      ++keys;
      worst = std::max(worst, computed);
      sentence += stats.target_tokens;
      moves += computed > stats.target_tokens + 64;
      usec += stats.decode_usec;
    }
  }
  printf("recomputed per key: mean %.1f (sentence %.1f) worst %ld, "
         "fronts moved %ld of %ld keys, decode mean %.1f ms (%s)\n",
         static_cast<double>(total) / keys,
         static_cast<double>(sentence) / keys, worst, moves, keys,
         usec / 1000.0 / keys, GetParam() ? "gpu" : "cpu");
  // About two tokens a key: a step moves once in step / 2 keys.
  EXPECT_LE(moves, 2 * keys / LlamaVerifier::kContextDropStepChars + 1);
}

INSTANTIATE_TEST_SUITE_P(Devices, LlamaVerifierTest,
                         ::testing::Values(false, true),
                         [](const auto& info) {
                           return info.param ? "Gpu" : "Cpu";
                         });

}  // namespace
}  // namespace mozc::zenz_scorer
