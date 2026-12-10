// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "zenz_scorer/llama_verifier.h"

#include <cmath>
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

// A model that could not load is not loaded again at every request: requests
// get the error at once until the wait has passed.
// The text before the reading gives way from its start; the markers, the
// conditions and the reading stay.
TEST(LlamaVerifierContextTest, DropContextFrontKeepsTheRest) {
  const std::string context = "\xEE\xB8\x82";   // U+EE02
  const std::string profile = "\xEE\xB8\x83";   // U+EE03
  const std::string reading = "\xEE\xB8\x80";   // U+EE00
  const std::string output = "\xEE\xB8\x81";    // U+EE01
  std::string prompt =
      context + "前の文です" + profile + "学生" + reading + "カタ" + output;
  EXPECT_TRUE(LlamaVerifier::DropContextFront(2, &prompt));
  EXPECT_EQ(prompt,
            context + "文です" + profile + "学生" + reading + "カタ" + output);
  EXPECT_TRUE(LlamaVerifier::DropContextFront(100, &prompt));
  EXPECT_EQ(prompt, context + profile + "学生" + reading + "カタ" + output);
  // Nothing is left to drop: the prompt cannot be made shorter.
  EXPECT_FALSE(LlamaVerifier::DropContextFront(1, &prompt));
  std::string no_context = reading + "カタ" + output;
  EXPECT_FALSE(LlamaVerifier::DropContextFront(1, &no_context));
}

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

INSTANTIATE_TEST_SUITE_P(Devices, LlamaVerifierTest,
                         ::testing::Values(false, true),
                         [](const auto& info) {
                           return info.param ? "Gpu" : "Cpu";
                         });

}  // namespace
}  // namespace mozc::zenz_scorer
