// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "zenz_scorer/llama_verifier.h"

#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <future>
#include <iterator>
#include <limits>
#include <memory>
#include <numeric>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "llama.h"
#include "testing/gunit.h"
#include "zenz/zenz_token_info.h"
#include "zenz/zenz_wire_protocol.h"
#include "zenz_scorer/metal_weights.h"

namespace mozc::zenz_scorer {
namespace {

// The model is large and not in the repository: the test runs with
// TITIQ_ZENZ_TEST_MODEL set to it (tools/titiq_verify stages it), and
// skips otherwise.
std::string ModelPath() {
  const char* path = std::getenv("TITIQ_ZENZ_TEST_MODEL");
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

// Exercise uneven worker partitions, partial scratch chunks and a trailing
// unquantized tensor that must move when both preceding tensors grow.
class MetalWeightsTest : public ::testing::Test {
 protected:
  static constexpr int kCount = 67 * 256;
  std::unique_ptr<gguf_context, decltype(&gguf_free)> meta{gguf_init_empty(),
                                                           gguf_free};
  std::vector<uint8_t> bytes;

  void SetUp() override {
    std::unique_ptr<ggml_context, decltype(&ggml_free)> ctx(
        ggml_init({3 * ggml_tensor_overhead(), nullptr, true}), ggml_free);
    ASSERT_NE(ctx, nullptr);
    auto add = [&](const char* name, ggml_type type) {
      auto* tensor = ggml_new_tensor_1d(ctx.get(), type, kCount);
      ggml_set_name(tensor, name);
      gguf_add_tensor(meta.get(), tensor);
    };
    add("first", GGML_TYPE_Q5_K);
    add("second", GGML_TYPE_Q6_K);
    add("last", GGML_TYPE_F32);
    const size_t header = gguf_get_meta_size(meta.get());
    bytes.resize(header + gguf_get_tensor_offset(meta.get(), 2) +
                 gguf_get_tensor_size(meta.get(), 2));
    gguf_get_meta_data(meta.get(), bytes.data());
    std::vector<float> values(kCount);
    for (int i = 0; i < kCount; ++i) values[i] = (i % 23 - 11) * 0.25f;
    for (int i = 0; i < 2; ++i) {
      const auto* traits =
          ggml_get_type_traits(gguf_get_tensor_type(meta.get(), i));
      ASSERT_NE(traits->from_float_ref, nullptr);
      traits->from_float_ref(values.data(), Data(i), kCount);
    }
    std::memcpy(Data(2), values.data(), values.size() * sizeof(float));
  }

  uint8_t* Data(int i) {
    return bytes.data() + gguf_get_meta_size(meta.get()) +
           gguf_get_tensor_offset(meta.get(), i);
  }
};

TEST_F(MetalWeightsTest, ExpandsWholeRowsAndPreservesFloatTensor) {
  const auto original = bytes;
  const auto image = internal::ExpandMetalWeights(bytes);
  ASSERT_NE(image, nullptr);
  EXPECT_EQ(bytes, original);
  const size_t size = image.get_deleter().size;
  decltype(meta) out(gguf_init_from_buffer(image.get(), size, {true, nullptr}),
                     gguf_free);
  ASSERT_NE(out, nullptr);
  ASSERT_EQ(gguf_get_n_tensors(out.get()), 3);
  const size_t header = gguf_get_data_offset(out.get());
  ASSERT_EQ(size,
            header + 2 * kCount * sizeof(ggml_fp16_t) + kCount * sizeof(float));
  for (int i = 0; i < 3; ++i) {
    EXPECT_STREQ(gguf_get_tensor_name(out.get(), i),
                 gguf_get_tensor_name(meta.get(), i));
    ASSERT_EQ(gguf_get_tensor_offset(out.get(), i),
              i * kCount * sizeof(ggml_fp16_t));
    const uint8_t* result =
        image.get() + header + gguf_get_tensor_offset(out.get(), i);
    if (i == 2) {
      EXPECT_EQ(gguf_get_tensor_type(out.get(), i), GGML_TYPE_F32);
      EXPECT_EQ(std::memcmp(result, Data(i), kCount * sizeof(float)), 0);
      continue;
    }
    EXPECT_EQ(gguf_get_tensor_type(out.get(), i), GGML_TYPE_F16);
    std::vector<float> decoded(kCount);
    std::vector<ggml_fp16_t> expected(kCount);
    ggml_get_type_traits(gguf_get_tensor_type(meta.get(), i))
        ->to_float(Data(i), decoded.data(), kCount);
    ggml_fp32_to_fp16_row(decoded.data(), expected.data(), kCount);
    EXPECT_EQ(
        std::memcmp(result, expected.data(), kCount * sizeof(ggml_fp16_t)), 0);
  }
}

TEST_F(MetalWeightsTest, RejectsCorruptionAndTruncation) {
  EXPECT_FALSE(internal::ExpandMetalWeights({}));
  EXPECT_FALSE(internal::ExpandMetalWeights({bytes.data(), bytes.size() - 1}));
  const float nan = std::numeric_limits<float>::quiet_NaN();
  std::memcpy(Data(2), &nan, sizeof(nan));
  EXPECT_FALSE(internal::ExpandMetalWeights(bytes));
  bytes[0] = 0;
  EXPECT_FALSE(internal::ExpandMetalWeights(bytes));
}

class LlamaVerifierTest : public ::testing::TestWithParam<bool> {};

TEST(LlamaVerifierRankingTest, MatchesScalarLogSoftmaxAcrossBlocks) {
  std::vector<float> row;
  for (int n : {1, 255, 256, 257, 8193}) {
    SCOPED_TRACE(n);
    std::vector<float> logits(n);
    for (int i = 0; i < n; ++i) {
      logits[i] = ((37 * i) % 997 - 500) / 16.0f;
    }
    // A maximum only in the tail requires normalization across blocks.
    if (n == 257) {
      std::fill(logits.begin(), logits.end() - 1, 0.0f);
      logits.back() = 1000.0f;
    } else {
      logits.back() = 32.0f;
      if (n == 8193) logits.front() = logits.back();
    }
    const float max = *std::max_element(logits.begin(), logits.end());
    double sum = 0.0;
    for (float x : logits) sum += std::exp(static_cast<double>(x - max));
    const float log_sum = max + static_cast<float>(std::log(sum));
    internal::LogSoftmax(logits.data(), n, &row);
    ASSERT_EQ(row.size(), logits.size());
    for (int i = 0; i < n; ++i) {
      EXPECT_EQ(row[i], std::min(0.0f, logits[i] - log_sum)) << i;
    }
  }
  internal::LogSoftmax(nullptr, 0, &row);
  EXPECT_TRUE(row.empty());
}

TEST(LlamaVerifierRankingTest, TiesKeepLowerTokenIdsAtTheCutoff) {
  EXPECT_EQ(internal::TopTokenIds({-3, -2, -2, -2, 0, -1, -2}, 4),
            (std::vector<int32_t>{4, 5, 1, 2}));
  EXPECT_EQ(internal::TopTokenIds({-1, -1, -1}, 1),
            (std::vector<int32_t>{0}));
  EXPECT_TRUE(internal::TopTokenIds({}, 10).empty());
  EXPECT_TRUE(internal::TopTokenIds({-1, 0}, 0).empty());
  EXPECT_TRUE(internal::TopTokenIds({-1, 0}, -1).empty());
}

TEST(LlamaVerifierRankingTest, FindsSingleImprovementInEveryLaneAndTail) {
  // The first block only ties the cutoff. A one-ULP improvement in the
  // next block must win even if it is followed by an equally good token.
  constexpr int k = 3;
  for (int lane = 0; lane < 16; ++lane) {
    SCOPED_TRACE(lane);
    const int id = k + 16 + lane;
    std::vector<float> row(k + 32 + lane, -1.0f);
    row[id] = std::nextafter(-1.0f, 0.0f);
    if (lane > 0) row.back() = row[id];
    const std::vector<int32_t> expected =
        lane == 0 ? std::vector<int32_t>{id, 0, 1}
                  : std::vector<int32_t>{id, k + 31 + lane, 0};
    EXPECT_EQ(internal::TopTokenIds(row, k), expected);
  }
}

TEST(LlamaVerifierRankingTest, MatchesFullStableRanking) {
  // Many ties, with better candidates arriving after the heap fills.
  std::vector<float> row;
  for (int i = 0; i < 257; ++i) row.push_back(-((37 * i + 19) % 43));
  std::vector<int32_t> order(row.size());
  std::iota(order.begin(), order.end(), 0);
  std::stable_sort(order.begin(), order.end(),
                   [&](int32_t a, int32_t b) { return row[a] > row[b]; });
  for (int k : {1, 2, 3, 10, 16, 256, 257, 300}) {
    SCOPED_TRACE(k);
    auto expected = order;
    if (k < static_cast<int>(expected.size())) expected.resize(k);
    EXPECT_EQ(internal::TopTokenIds(row, k), expected);
  }
}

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

TEST_P(LlamaVerifierTest, RejectsNonFiniteOriginalWeights) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.use_gpu = GetParam();
  options.model_path =
      std::string(::testing::TempDir()) +
      (options.use_gpu ? "/zenz_nan_gpu.gguf" : "/zenz_nan_cpu.gguf");
  // Never overwrite an existing file or follow a symlink to the real model.
  ASSERT_TRUE(std::filesystem::copy_file(ModelPath(), options.model_path));
  struct RemoveCopy {
    const std::string& path;
    ~RemoveCopy() { std::remove(path.c_str()); }
  } cleanup{options.model_path};
  {
    std::unique_ptr<gguf_context, decltype(&gguf_free)> meta(
        gguf_init_from_file(options.model_path.c_str(), {true, nullptr}),
        gguf_free);
    ASSERT_NE(meta, nullptr);
    const int64_t count = gguf_get_n_tensors(meta.get());
    int64_t i = 0;
    while (i < count && gguf_get_tensor_type(meta.get(), i) != GGML_TYPE_F32)
      ++i;
    ASSERT_LT(i, count);
    const size_t offset = gguf_get_data_offset(meta.get()) +
                          gguf_get_tensor_offset(meta.get(), i);
    std::unique_ptr<FILE, decltype(&fclose)> file(
        fopen(options.model_path.c_str(), "r+b"), fclose);
    ASSERT_NE(file, nullptr);
    ASSERT_EQ(fseek(file.get(), offset, SEEK_SET), 0);
    const float nan = std::numeric_limits<float>::quiet_NaN();
    ASSERT_EQ(fwrite(&nan, sizeof(nan), 1, file.get()), 1);
    ASSERT_EQ(fflush(file.get()), 0);
  }
  LlamaVerifier verifier(options);
  std::string error;
  EXPECT_FALSE(verifier.Load(&error));
  EXPECT_EQ(error, "verifier_model_load_failed");
}

// A model that could not load is not loaded again at every request: requests
// get the error at once until the wait has passed.
TEST(LlamaVerifyBackendTest, LoadIsRetriedOnlyAfterTheWait) {
  const std::string model = ModelPath();
  if (model.empty()) {
    GTEST_SKIP() << "TITIQ_ZENZ_TEST_MODEL is not set";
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
    int preparations = 0;
    options.on_first_context = [&] { ++preparations; };
    const PosixZenzBackend backend = CreateLlamaVerifyBackend(
        std::make_shared<LlamaVerifier>(options),
        wait ? std::chrono::steady_clock::duration(std::chrono::hours(1))
             : std::chrono::steady_clock::duration::zero());
    PosixZenzResponse response = backend(request);
    EXPECT_EQ(response.status, zenz::kZenzWireStatusError);
    EXPECT_EQ(response.debug, "verifier_model_load_failed");
    EXPECT_EQ(preparations, 0);
    // The model is there now.
    std::filesystem::create_symlink(model, link);
    response = backend(request);
    EXPECT_EQ(preparations, wait ? 0 : 1);
    if (wait) {
      EXPECT_EQ(response.status, zenz::kZenzWireStatusError);
      EXPECT_EQ(response.debug, "verifier_model_load_failed");
    } else {
      EXPECT_EQ(response.status, zenz::kZenzWireStatusOk) << response.debug;
    }
  }
  std::filesystem::remove(link);
}

TEST(LlamaVerifyBackendTest, RerankIsolatesTheFirstCheckFromOtherInputs) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  LlamaVerifier verifier(options);
  std::string error;
  ASSERT_TRUE(verifier.Load(&error)) << error;
  LlamaVerifierStats stats;
  std::vector<zenz::ZenzTokenInfo> tokens;
  const auto check = [&](std::string_view prompt, bool first) {
    return verifier.Verify(prompt, kTarget, &tokens, &stats, &error,
                           first ? LlamaVerifier::Check::kIsolated
                                 : LlamaVerifier::Check::kRegular);
  };
  const std::string prompt = "\uEE02今日の\uEE00カタガコル\uEE01";
  ASSERT_TRUE(check("\uEE02別の\uEE00カタガコル\uEE01", false));
  ASSERT_TRUE(check(prompt, true));
  EXPECT_EQ(stats.reused_tokens, 0);
  const std::string after_other = zenz::EncodeZenzTokenInfo(tokens);
  ASSERT_FALSE(after_other.empty());
  ASSERT_TRUE(check(prompt, true));
  EXPECT_EQ(stats.reused_tokens, 0);
  EXPECT_EQ(zenz::EncodeZenzTokenInfo(tokens), after_other);
  LlamaVerifier cold(options);
  ASSERT_TRUE(cold.Load(&error)) << error;
  ASSERT_TRUE(cold.Verify(prompt, kTarget, &tokens, &stats, &error,
                          LlamaVerifier::Check::kIsolated));
  EXPECT_EQ(stats.reused_tokens, 0);
  EXPECT_EQ(zenz::EncodeZenzTokenInfo(tokens), after_other);
  ASSERT_TRUE(check("\uEE02別の\uEE00カタガコル\uEE01", false));
  EXPECT_EQ(stats.reused_tokens, stats.prompt_tokens + stats.target_tokens);
}

TEST(LlamaVerifyBackendTest, CpuTailMatchesFullWindowAndReusesOnlyRealTokens) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  options.initial_batch_threads = 8;
  using Check = LlamaVerifier::Check;
  std::string error;
  LlamaVerifierStats stats;
  std::vector<zenz::ZenzTokenInfo> got, expected;
  const auto compare = [&] {
    ASSERT_TRUE(SameTokens(got, expected));
    for (size_t i = 0; i < got.size(); ++i) {
      EXPECT_TRUE(std::isfinite(got[i].logprob));
      ASSERT_EQ(got[i].top.size(), expected[i].top.size());
      for (size_t j = 0; j < got[i].top.size(); ++j) {
        EXPECT_EQ(got[i].top[j].bytes, expected[i].top[j].bytes);
        EXPECT_NEAR(got[i].top[j].logprob, expected[i].top[j].logprob, 1e-3);
      }
    }
  };
  // Compare a full window (no room to round up) with the same request
  // in the default window. Vary how many rows need output projections.
  constexpr int n = 31;
  auto full = options;
  full.reuse_prefix = false;
  full.context_size = n;
  LlamaVerifier exact(full);
  ASSERT_TRUE(exact.Load(&error)) << error;
  bool rounded_output = false, ordinary_output = false;
  std::string prompt = kPrompt;
  for (int i = 0; i < 4; ++i) {
    LlamaVerifier verifier(options);
    ASSERT_TRUE(verifier.Load(&error)) << error;
    std::string target = kTarget;
    ASSERT_TRUE(exact.Verify(prompt, target, &expected, &stats, &error));
    for (int length = stats.prompt_tokens + stats.target_tokens; length < n;
         ++length)
      target += "あ";
    ASSERT_TRUE(exact.Verify(prompt, target, &expected, &stats, &error,
                             Check::kInitialSpace))
        << error;
    ASSERT_EQ(stats.prompt_tokens + stats.target_tokens, n);
    rounded_output |= stats.scoring_rows % 4 == 3;
    ordinary_output |= stats.scoring_rows % 4 != 3;
    int asked = 0;
    verifier.SetStop([&] { return ++asked >= 2; });
    EXPECT_FALSE(verifier.Verify(prompt, target, &got, &stats, &error,
                                 Check::kInitialSpace));
    EXPECT_EQ(error, "verifier_stopped");
    verifier.SetStop({});
    ASSERT_TRUE(verifier.Verify(prompt, target, &got, &stats, &error,
                                Check::kInitialSpace))
        << error;
    EXPECT_EQ(stats.reused_tokens, 0);
    EXPECT_EQ(stats.scoring_rows, stats.target_tokens + 1);
    compare();
    ASSERT_TRUE(verifier.Verify(prompt, target, &got, &stats, &error));
    EXPECT_EQ(stats.reused_tokens, n);
    compare();
    prompt.insert(3, "ア");
  }
  EXPECT_TRUE(rounded_output);
  EXPECT_TRUE(ordinary_output);
}

TEST(LlamaVerifyBackendTest, RerankWidensOnlyInitialSpaceAndRestoresOnStop) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  options.initial_batch_threads = 8;
  LlamaVerifier verifier(options);
  std::string error;
  ASSERT_TRUE(verifier.Load(&error)) << error;
  LlamaVerifierStats stats;
  std::vector<zenz::ZenzTokenInfo> tokens;
  using Check = LlamaVerifier::Check;
  const auto check = [&](Check mode) {
    return verifier.Verify(kPrompt, kTarget, &tokens, &stats, &error, mode);
  };
  ASSERT_TRUE(check(Check::kInitialSpace));
  EXPECT_EQ(stats.settings.batch, 8);
  EXPECT_EQ(stats.settings.single, options.cpu.single);
  auto expected = tokens;
  ASSERT_TRUE(check(Check::kRegular));
  EXPECT_EQ(stats.settings.batch, options.cpu.batch);
  EXPECT_EQ(stats.reused_tokens, stats.prompt_tokens + stats.target_tokens);
  EXPECT_TRUE(SameTokens(tokens, expected));
  verifier.SetStop([] { return true; });
  EXPECT_FALSE(check(Check::kInitialSpace));
  verifier.SetStop({});
  ASSERT_TRUE(check(Check::kIsolated));
  EXPECT_EQ(stats.settings.batch, options.cpu.batch);
  EXPECT_EQ(stats.reused_tokens, 0);
  ASSERT_TRUE(check(Check::kRegular));
  EXPECT_EQ(stats.settings.batch, options.cpu.batch);
  EXPECT_TRUE(SameTokens(tokens, expected));

  // Interrupt a different, wide graph, then run at both widths again.
  int asked = 0;
  verifier.SetStop([&asked] { return ++asked >= 2; });
  EXPECT_FALSE(verifier.Verify("\uEE00ホカノヨミ\uEE01", "他の読み", &tokens,
                               &stats, &error, Check::kInitialSpace));
  EXPECT_EQ(error, "verifier_stopped");
  EXPECT_GE(asked, 2);
  verifier.SetStop({});
  ASSERT_TRUE(check(Check::kIsolated));
  EXPECT_EQ(stats.settings.batch, options.cpu.batch);
  EXPECT_TRUE(SameTokens(tokens, expected));
  ASSERT_TRUE(verifier.Verify("\uEE00ホカノヨミ\uEE01", "他の読み", &tokens,
                              &stats, &error, Check::kInitialSpace));
  EXPECT_EQ(stats.settings.batch, 8);
  ASSERT_TRUE(check(Check::kRegular));
  EXPECT_TRUE(SameTokens(tokens, expected));
}

TEST(LlamaVerifyBackendTest, RerankLimitsOverridesOfCheckedKanjiCompounds) {
  using internal::RequiredLead;
  EXPECT_GT(RequiredLead("送信を", "発進を", false, 7), -2);
  EXPECT_LT(RequiredLead("発進予定", "送信予定", false, 7), -4);
  EXPECT_LT(RequiredLead("運航予定", "運行予定", false, 6), -2);
  EXPECT_GT(RequiredLead("会員制", "開院税", false, 10), -5);
  EXPECT_LT(RequiredLead("交渉を", "公称を", false, 12), -3);
  EXPECT_DOUBLE_EQ(RequiredLead("交渉を", "公称を", true, 12), 0);
}

TEST(LlamaVerifyBackendTest, RerankIsolatesStrictScoresFromOrdinaryChecks) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  auto verifier = std::make_shared<LlamaVerifier>(options);
  std::string error;
  ASSERT_TRUE(verifier->Load(&error)) << error;
  auto backend =
      CreateLlamaVerifyBackend(verifier, std::chrono::seconds(60),
                               [](auto, const auto&, const auto&, uint32_t) {
                                 return std::vector<double>{-100, -1};
                               });
  LlamaVerifierStats stats;
  std::vector<zenz::ZenzTokenInfo> before, after;
  ASSERT_TRUE(verifier->Verify(kPrompt, kTarget, &before, &stats, &error));
  PosixZenzRequest request;
  request.verify = request.rerank = true;
  request.prompt = "\uEE00ハシヲワタル\uEE01";
  request.verify_target = std::string("B箸を渡る") + '\0' + "橋を渡る";
  const auto other = backend(request);
  ASSERT_EQ(other.status, zenz::kZenzWireStatusOk);
#if defined(TITIQ_VERIFY_INSTANCE)
  EXPECT_NE(other.debug, "reused_prompt");
#endif
  request.prompt = kPrompt;
  request.verify_target = std::string("B肩が凝る") + '\0' + kTarget;
  const auto same = backend(request);
  ASSERT_EQ(same.status, zenz::kZenzWireStatusOk);
  auto fresh = std::make_shared<LlamaVerifier>(options);
  ASSERT_TRUE(fresh->Load(&error)) << error;
  const auto uncached =
      CreateLlamaVerifyBackend(fresh, std::chrono::seconds(60),
                               [](auto, const auto&, const auto&, uint32_t) {
                                 return std::vector<double>{-100, -1};
                               })(request);
  ASSERT_EQ(uncached.status, zenz::kZenzWireStatusOk);
  EXPECT_EQ(same.value, uncached.value);
#if defined(TITIQ_VERIFY_INSTANCE)
  EXPECT_NE(uncached.debug, "reused_prompt");
  EXPECT_TRUE(same.debug.starts_with("reused_prompt"));
#endif
  ASSERT_TRUE(verifier->Verify(kPrompt, kTarget, &after, &stats, &error));
  EXPECT_EQ(stats.reused_tokens, stats.prompt_tokens + stats.target_tokens);
  EXPECT_TRUE(SameTokens(before, after));
  ASSERT_EQ(before.size(), after.size());
  for (size_t i = 0; i < before.size(); ++i) {
    ASSERT_EQ(before[i].top.size(), after[i].top.size());
    for (size_t j = 0; j < before[i].top.size(); ++j) {
      EXPECT_EQ(before[i].top[j].bytes, after[i].top[j].bytes);
      EXPECT_EQ(before[i].top[j].logprob, after[i].top[j].logprob);
    }
  }
  ASSERT_TRUE(verifier->Verify(kPrompt, "肩がこります", &after, &stats, &error));
  EXPECT_GT(stats.reused_tokens, 0);

  LlamaVerifier control(options);
  ASSERT_TRUE(control.Load(&error)) << error;
  ASSERT_TRUE(control.Verify(kPrompt, kTarget, &before, &stats, &error));
  ASSERT_TRUE(control.Verify(kPrompt, "肩がこります", &before, &stats, &error));
  EXPECT_TRUE(SameTokens(before, after));
}

TEST(LlamaVerifyBackendTest, CloseStrictLeadUsesTheIndependentComparison) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  options.initial_batch_threads = 8;
  PosixZenzRequest request;
  request.verify = request.rerank = true;
  request.prompt = "\uEE02本格的だし、\uEE00ゼッタイニキクトオモウノデ\uEE01";
  const std::string original = "絶対に聞くと思うので";
  request.verify_target = "B" + original + '\0' + "絶対に効くと思うので";
  std::string independent;
  for (bool warm : {false, true}) {
    auto verifier = std::make_shared<LlamaVerifier>(options);
    std::string error;
    ASSERT_TRUE(verifier->Load(&error)) << error;
    if (warm) {
      // Share just the context marker with a preceding request, then the
      // entire prompt with the strict comparison.
      LlamaVerifierStats stats;
      std::vector<zenz::ZenzTokenInfo> tokens;
      ASSERT_TRUE(verifier->Verify("\uEE02前文\uEE00ヨミ\uEE01", "読み",
                                   &tokens, &stats, &error));
      ASSERT_TRUE(verifier->Verify(request.prompt, original, &tokens, &stats,
                                   &error,
                                   LlamaVerifier::Check::kInitialSpace));
    }
    int votes = 0;
    auto backend =
        CreateLlamaVerifyBackend(verifier, std::chrono::seconds(60),
                                 [&](auto, const auto&, const auto&, uint32_t) {
                                   ++votes;
                                   return std::vector<double>{-4, 0};
                                 });
    const auto result = backend(request);
    ASSERT_EQ(result.status, zenz::kZenzWireStatusOk);
    EXPECT_EQ(votes, 1);
    if (!warm) {
      independent = result.value;
    } else {
      EXPECT_EQ(result.value, independent);
#if defined(TITIQ_VERIFY_INSTANCE) && defined(__aarch64__)
      EXPECT_EQ(result.debug, "reused_prompt rechecked");
#endif
    }
  }
}

TEST(LlamaVerifyBackendTest, HeadReviewRestoresPreviousReadingAndWords) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  auto verifier = std::make_shared<LlamaVerifier>(options);
  std::string error;
  ASSERT_TRUE(verifier->Load(&error)) << error;
  auto backend =
      CreateLlamaVerifyBackend(verifier, std::chrono::seconds(60),
                               [](auto, const auto&, const auto&, uint32_t) {
                                 return std::vector<double>{0, 8, -1};
                               });
  const std::string prompt = "\uEE02講堂で\uEE00コウエンヲキク\uEE01";
  LlamaVerifierStats stats;
  std::vector<zenz::ZenzTokenInfo> before, after;
  ASSERT_TRUE(verifier->Verify(prompt, "公園を聞く", &before, &stats, &error));
  PosixZenzRequest request;
  request.verify = request.rerank = true;
  request.verify_target =
      std::string("C公園をきく") + '\0' + "講演をきく" + '\0' + "後援をきく";
  for (const auto& context :
       {prompt, std::string("\uEE02外で\uEE00コウエンヲキク\uEE01")}) {
    request.prompt = context;
    const auto response = backend(request);
    EXPECT_EQ(response.status, zenz::kZenzWireStatusOk);
#if defined(TITIQ_VERIFY_INSTANCE)
    EXPECT_EQ(response.debug == "reused_prompt", context == prompt);
#endif
    if (context == prompt) EXPECT_EQ(response.value, std::string(1, 1));
    ASSERT_TRUE(verifier->Verify(prompt, "公園を聞く", &after, &stats, &error));
    EXPECT_EQ(stats.reused_tokens, stats.prompt_tokens + stats.target_tokens);
    EXPECT_TRUE(SameTokens(before, after));
  }
}

TEST(LlamaVerifyBackendTest, RerankRequiresEvidenceForCompoundSpellings) {
  using internal::RequiredLead;
  EXPECT_DOUBLE_EQ(RequiredLead("ハッカクを", "八角を", false, 6), 0);
  EXPECT_LT(RequiredLead("ハッカクした", "発覚した", false, 8), 0);
  EXPECT_DOUBLE_EQ(RequiredLead("けん査に", "検査に", false, 5), 0);
  EXPECT_DOUBLE_EQ(RequiredLead("からだの", "身体の", true, 10),
                   std::log(3.0));
  EXPECT_LT(RequiredLead("色シロの", "色白の", false, 5), 0);
  EXPECT_DOUBLE_EQ(RequiredLead("規格を決める", "企画をきめる", false, 5), 0);
  EXPECT_LT(RequiredLead("原稿を校正", "原稿を構成", false, 5), 0);
  EXPECT_LT(RequiredLead("タイヤ2個の石", "タイヤ2個の意思", false, 5), 0);
  EXPECT_DOUBLE_EQ(RequiredLead("かえる", "帰る", true, 4), std::log(2.0));
}

TEST(LlamaVerifyBackendTest, JointRevisionKeepsOrdinaryWinnerAndRequiresBoth) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  auto verifier = std::make_shared<LlamaVerifier>(options);
  std::vector<double> scores{0, 1.5, 1.3};
  int calls = 0;
  auto backend = CreateLlamaVerifyBackend(
      verifier, std::chrono::seconds(60),
      [&](auto, const auto&, const auto&, uint32_t) {
        ++calls;
        return scores;
      },
      [] { return true; });
  PosixZenzRequest request;
  request.verify = request.rerank = true;
  request.prompt = kPrompt;
  const auto texts =
      std::string("型が凝る") + '\0' + "肩が凍る" + '\0' + kTarget;
  for (const auto* prefix : {"E", "E02", "E32", "E13", "E2x", "E120", "E122"}) {
    request.verify_target = prefix + texts;
    EXPECT_NE(backend(request).status, zenz::kZenzWireStatusOk);
  }
  EXPECT_EQ(calls, 0);
  request.verify_target = "E121" + texts;
  EXPECT_EQ(backend(request).value, std::string(1, 2));
  scores = {0, -1, 9};
  EXPECT_EQ(backend(request).value, std::string(1, 0));
  scores = {0, 1.5, 0.3};
  EXPECT_EQ(backend(request).value, std::string(1, 0));
  scores = {0, 3.2, 1.5};
  EXPECT_EQ(backend(request).value, std::string(1, 0));
  request.verify_target =
      std::string("E121") + kTarget + '\0' + "肩が凍る" + '\0' + "型が凝る";
  scores = {0, 1, 9};
  EXPECT_EQ(backend(request).value, std::string(1, 0));
  request.verify_target =
      std::string("E121型が凝る") + '\0' + kTarget + '\0' + "肩が凍る";
  scores = {0, 1.5, 1.4};
  EXPECT_EQ(backend(request).value, std::string(1, 0));
  scores = {0, 6, 9};
  EXPECT_EQ(backend(request).value, std::string(1, 1));
}

TEST(LlamaVerifyBackendTest, TwoWordsRequireContextAndClearWinner) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.use_gpu = false;
  options.model_path = ModelPath();
  auto verifier = std::make_shared<LlamaVerifier>(options);
  int calls = 0;
  auto backend = CreateLlamaVerifyBackend(
      verifier, std::chrono::seconds(60),
      [&](auto, const auto&, const auto&, uint32_t) {
        ++calls;
        return std::vector<double>{0, -1, 0};
      },
      [] { return true; });
  PosixZenzRequest request;
  request.verify = request.rerank = true;
  request.prompt = "\uEE02会場で\uEE00コウエンヲキク\uEE01";
  request.verify_target = std::string("G公園をきく") + '\0' + "公園を聞く";
  EXPECT_NE(backend(request).status, zenz::kZenzWireStatusOk);
  request.verify_target += std::string(1, 0) + "講演を聴く";
  EXPECT_EQ(backend(request).value, std::string(1, 0));
  request.prompt = "\uEE02\uEE00コウエンヲキク\uEE01";
  EXPECT_NE(backend(request).status, zenz::kZenzWireStatusOk);
  EXPECT_EQ(calls, 1);
}

TEST(LlamaVerifyBackendTest, ReplayedStemNeedsContextAndExactlyTwoChoices) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  auto verifier = std::make_shared<LlamaVerifier>(options);
  int calls = 0;
  auto backend = CreateLlamaVerifyBackend(
      verifier, std::chrono::seconds(60),
      [&](auto, const auto&, const auto&, uint32_t) {
        ++calls;
        return std::vector<double>{0, 1};
      },
      [] { return true; });
  PosixZenzRequest request;
  request.verify = request.rerank = true;
  request.prompt = "\uEE02\uEE00カキダス\uEE01";
  request.verify_target = std::string("F書き出す") + '\0' + "描き出す";
  EXPECT_EQ(backend(request).value, std::string(1, 0));
  request.verify_target += std::string(1, 0) + "掻き出す";
  EXPECT_NE(backend(request).status, zenz::kZenzWireStatusOk);
  EXPECT_EQ(calls, 1);
}

TEST(LlamaVerifyBackendTest, RetainedWordRequiresUnchangedQuantity) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  auto verifier = std::make_shared<LlamaVerifier>(options);
  int calls = 0;
  auto backend = CreateLlamaVerifyBackend(
      verifier, std::chrono::seconds(60),
      [&](auto, const auto&, const auto&, uint32_t) {
        ++calls;
        return std::vector<double>{0, 2};
      },
      [] { return true; });
  PosixZenzRequest request;
  request.verify = true;
  request.rerank = true;
  request.prompt = "\uEE02\uEE00コウエンニカイ\uEE01";
  const auto prefix = std::string("D公園2回") + '\0';
  for (const auto* word : {"講演3回", "講演2階", "講演", "講2回", "七円2回"}) {
    request.verify_target = prefix + word;
    EXPECT_NE(backend(request).status, zenz::kZenzWireStatusOk);
  }
  EXPECT_EQ(calls, 0);
  request.verify_target = prefix + "講演2回";
  EXPECT_EQ(backend(request).value, std::string(1, 0));
  EXPECT_EQ(calls, 1);
}

TEST(LlamaVerifyBackendTest, HomophonesRequireCompleteScores) {
  using internal::SelectHomophone;
  EXPECT_EQ(SelectHomophone({}, {}), 0);
  EXPECT_EQ(SelectHomophone({"修復"}, {{1, -3}}), 0);
  EXPECT_EQ(SelectHomophone({"修復", "修福"}, {{1, -3}}), 0);
  std::vector<std::string> words(9, "修復");
  std::vector<ContextScore> scores(9, {1, -3});
  words[1] = "修福";
  scores[1] = {3, -2};
  EXPECT_EQ(SelectHomophone(words, scores), 0);
  words.pop_back();
  scores.pop_back();
  EXPECT_EQ(SelectHomophone(words, scores), 1);
}

TEST(LlamaVerifyBackendTest, HomophonesCompareCloseDictionaryCandidates) {
  std::vector<std::string> words = {"修復", "修福", "習服"};
  const auto check = [&](const std::vector<ContextScore>& scores,
                         size_t expected) {
    EXPECT_EQ(internal::SelectHomophone(words, scores), expected);
  };
  const double inf = std::numeric_limits<double>::infinity();
  check({{1, -3}, {2.5, inf}, {3, -9}}, 0);
  check({{1, -3}, {2.5, -2}, {2.5, -9}}, 0);
  // At both gain limits, 4.375 / 2 - 1 + 1/16 gives exactly 1.25.
  check({{1, -3}, {2.5, -2}, {3.5, -6.375}}, 1);
  check({{1, -3}, {2.5, -2}, {3.5, -6.374}}, 2);
  check({{1, -3}, {2.5, -2}, {3.51, -9}}, 2);
  check({{1, -3}, {2.49, -2}, {3, -9}}, 2);
  // The challenger shares the original's first kanji. A tie in context
  // disqualifies it, even if the combined score would win.
  check({{1, -3}, {2.5, -3}, {3, -9}}, 2);
  // A later dictionary entry cannot displace an earlier gain winner.
  check({{1, -10}, {3, -9}, {2.5, -2}}, 1);
  words = {"修復", "修ふく", "習服"};
  check({{1, -3}, {2.5, -2}, {3, -9}}, 2);
  std::swap(words[1], words[2]);
  check({{1, -3}, {2.5, -2}, {3, -9}}, 2);
  words = {"修復", "修福", "秋服", "習服"};
  // One rank offsets 1/16 of gain. Keep the gain winner on a combined tie.
  check({{1, -3}, {2.5, -2}, {2.5625, -2}, {3.5, -9}}, 3);
  check({{1, -3}, {2.5, -2}, {2.5625, -1}, {3.5, -9}}, 2);
  // A rejected gain winner cannot be rescued by either earlier candidate.
  std::swap(words[1], words[3]);
  check({{1, -3}, {2.5, -2}, {2.5625, -1}, {3.5, -9}}, 0);
}

TEST(LlamaVerifyBackendTest, ExtendedHomophonesNeedSeparatedContextGain) {
  using internal::SelectHomophone;
  const std::vector<std::string> verbs = {"収める", "納める", "治める"};
  std::vector<ContextScore> scores = {
      {-1.5, -3}, {0, -4.99}, {-std::log(2.0), -4}};
  EXPECT_EQ(SelectHomophone(verbs, scores), 1);
  scores[1].with_context = -5;
  EXPECT_EQ(SelectHomophone(verbs, scores), 0);
  scores[1].with_context = -2;
  scores[2].gain = -0.69;
  EXPECT_EQ(SelectHomophone(verbs, scores), 0);
  scores[2].gain = -1;
  scores[0].gain = -1.49;
  EXPECT_EQ(SelectHomophone(verbs, scores), 0);
  scores[0].gain = -2;
  scores[2].gain = std::numeric_limits<double>::quiet_NaN();
  EXPECT_EQ(SelectHomophone(verbs, scores), 0);

  const std::vector<ContextScore> pair = {{0, -1}, {2, -2}};
  EXPECT_EQ(SelectHomophone({"公証人", "交渉人"}, pair), 1);
  EXPECT_EQ(SelectHomophone({"公証人", "交渉人"}, {{0, -1}, {2, -3}}), 0);
  EXPECT_EQ(SelectHomophone({"収める", "治まる"}, pair), 0);
  EXPECT_EQ(SelectHomophone({"収める", "納税する"}, pair), 0);
  EXPECT_EQ(SelectHomophone({"二千円札", "日本銀行"}, pair), 0);
  // The original two-kanji comparison has neither of the new vetoes.
  EXPECT_EQ(
      SelectHomophone({"千円", "公園", "講演"}, {{0, -1}, {2, -5}, {1.99, -5}}),
      1);
}

TEST(LlamaVerifyBackendTest, HomophonesCompareContextGainWithinInitialCheck) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  auto verifier = std::make_shared<LlamaVerifier>(options);
  PosixZenzRequest request;
  request.verify = true;
  request.prepare_rerank = true;
  request.timeout_msec = 2000;
  request.prompt = "\uEE02壊れた箇所の\uEE03設定\uEE00シュウフク\uEE01";
  request.verify_target = "修復";
  request.homophones = {"修復", "修福", "習服"};
  const auto check = [&](bool ready, std::vector<ContextScore> gains,
                         size_t expected, uint8_t lower = 0) {
    std::atomic<int> calls{0};
    {
      auto backend = CreateLlamaVerifyBackend(
          verifier, std::chrono::seconds(60),
          [](auto, const auto&, const auto&, uint32_t) {
            ADD_FAILURE() << "unexpected ordinary rerank";
            return std::vector<double>{};
          },
          [ready] { return ready; },
          [&](auto prefix, const auto& words, const auto&) {
            ++calls;
            EXPECT_EQ(words, request.homophones);
            EXPECT_EQ(prefix, "壊れた箇所の");
            return gains;
          });
      const auto answer = backend(request);
      EXPECT_EQ(answer.status, zenz::kZenzWireStatusOk);
      EXPECT_FALSE(answer.token_info.empty());
      std::string decision(1, static_cast<char>(expected));
      if (lower) decision.push_back(static_cast<char>(lower));
      EXPECT_EQ(answer.value, decision);
      EXPECT_EQ(answer.debug.ends_with(" rinna=1"), ready);
    }
    EXPECT_EQ(calls.load(), ready && request.prompt != kPrompt ? 1 : 0);
  };
  const std::vector<ContextScore> winner = {{1, -3}, {2.5, -2}, {2, -4}};
  check(false, winner, 0);
  check(true, winner, 1);
  check(true, {{1, -3}, {2.49, -2}, {2, -4}}, 0);
  check(true, {{1, -3}, {3, -2}, {3, -4}}, 0);
  // The gain winner has a different first kanji, so it need not win
  // on the absolute score as well.
  check(true, {{1, -3}, {3, -2}, {4, -4}}, 2);
  // Sharing the first kanji requires a strict contextual advantage.
  // The eligible runner-up must never replace a rejected gain winner.
  check(true, {{0.09, -8.3}, {4.84, -10.48}, {3, -7}}, 0);
  check(true, {{0.09, -8.3}, {4.84, -8.3}, {3, -7}}, 0);
  check(true, {{0.09, -8.3}, {4.84, -8.29}, {3, -7}}, 1, 1);
  // Strong gain only authorizes overriding strictly weaker scores.
  check(true, {{1, -3}, {3, -2}, {2, -2}}, 1, 1);
  check(true, {{1, -3}, {3, -2}, {2, -4}}, 1, 5);
  check(true, {{1, -3}, {3, -2}, {2.4, -4}}, 1);
  const double inf = std::numeric_limits<double>::infinity();
  check(true, {{1, -3}, {inf, -2}, {4, -4}}, 0);
  check(true, {{1, -3}, {3, inf}, {2, -4}}, 0);
  check(true, {}, 0);
  check(true, {{1, -3}, {2.5, -2}, {3.5, -6.375}}, 1);
  request.prompt = kPrompt;
  check(true, winner, 0);
}

#if defined(__APPLE__)
TEST(LlamaVerifyBackendTest, HomophonesReuseOnlyConsecutiveExactGpuChecks) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  auto verifier = std::make_shared<LlamaVerifier>(options);
  std::string error;
  ASSERT_TRUE(verifier->Load(&error)) << error;
  if (!verifier->reuses_gpu_prefix()) GTEST_SKIP() << "Metal is unavailable";

  PosixZenzRequest initial;
  initial.verify = true;
  initial.prepare_rerank = true;
  initial.timeout_msec = 2000;
  initial.prompt = "\uEE02壊れた箇所の\uEE03設定\uEE00シュウフク\uEE01";
  initial.verify_target = "修復";
  initial.homophones = {"修復", "修福", "習服"};
  enum Change {
    kOrder,
    kWord,
    kCount,
    kBoundary,
    kContext,
    kCondition,
    kDisconnect
  };
  for (auto change :
       {kOrder, kWord, kCount, kBoundary, kContext, kCondition, kDisconnect}) {
    SCOPED_TRACE(change);
    // Populate an unrelated prefix so the first comparison runs alongside
    // real Metal work, just as it does on the first input.
    std::vector<zenz::ZenzTokenInfo> tokens;
    ASSERT_TRUE(verifier->Verify(kPrompt, kTarget, &tokens, nullptr, &error))
        << error;
    std::atomic<int> calls{0};
    {
      auto backend = CreateLlamaVerifyBackend(
          verifier, std::chrono::seconds(60),
          [](auto, const auto&, const auto&, uint32_t) {
            return std::vector<double>{};
          },
          [] { return true; },
          [&](auto, const auto&, const auto&) {
            // Only the first call provides a winner. A missed cache hit
            // cannot pass just because the recomputed position was equal.
            if (++calls == 1)
              return std::vector<ContextScore>{{1, -3}, {3, -2}, {2, -4}};
            return std::vector<ContextScore>{};
          });
      const auto first = backend(initial);
      ASSERT_EQ(first.status, zenz::kZenzWireStatusOk);
      ASSERT_EQ(first.value, (std::string{1, 5})) << first.debug;
      ASSERT_FALSE(first.token_info.empty());
      for (int i = 0; i < 2; ++i) {
        auto repeated = initial;
        repeated.generation = i + 1;
        const auto hit = backend(repeated);
        ASSERT_EQ(hit.status, zenz::kZenzWireStatusOk);
        ASSERT_EQ(hit.value, first.value) << hit.debug;
        EXPECT_EQ(hit.token_info, first.token_info);
        EXPECT_EQ(calls.load(), 1);
      }
      auto changed = initial;
      switch (change) {
        case kOrder:
          std::swap(changed.homophones[1], changed.homophones[2]);
          break;
        case kWord:
          changed.homophones[2] = "秋服";
          break;
        case kCount:
          changed.homophones.pop_back();
          break;
        case kBoundary:
          changed.homophones = {"修復", "修福習", "服"};
          break;
        case kContext:
          changed.prompt = "\uEE02破れた箇所の\uEE03設定\uEE00シュウフク\uEE01";
          break;
        case kCondition:
          changed.prompt = "\uEE02壊れた箇所の\uEE03条件\uEE00シュウフク\uEE01";
          break;
        case kDisconnect: {
          int sockets[2];
          ASSERT_EQ(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets), 0);
          close(sockets[1]);
          changed.peer_fd = sockets[0];
          const auto failure = backend(changed);
          close(sockets[0]);
          ASSERT_EQ(failure.status, zenz::kZenzWireStatusError);
          EXPECT_EQ(calls.load(), 1);
          // The failed request must consume the previous winner even
          // though the verifier's ordinary GPU prefix is still reusable.
          changed = initial;
          break;
        }
      }
      const auto miss = backend(changed);
      EXPECT_EQ(miss.status, zenz::kZenzWireStatusOk);
      EXPECT_EQ(miss.value, std::string(1, 0)) << miss.debug;
    }
    EXPECT_EQ(calls.load(), 2);
  }
}
#endif

TEST(LlamaVerifyBackendTest,
     BlockedHomophonesDoNotBlockOrdinaryChecksOrOverlapRerank) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  auto verifier = std::make_shared<LlamaVerifier>(options);
  PosixZenzRequest request;
  request.verify = true;
  request.prepare_rerank = true;
  request.timeout_msec = 2000;
  request.prompt = "\uEE02音楽の\uEE00コウエン\uEE01";
  request.verify_target = "公園";
  request.homophones = {"公園", "公演"};
  std::promise<void> release;
  auto gate = release.get_future();
  std::atomic<int> starts{0};
  std::atomic<bool> finished{false};
  {
    auto backend = CreateLlamaVerifyBackend(
        verifier, std::chrono::seconds(60),
        [](auto, const auto&, const auto&, uint32_t) {
          ADD_FAILURE() << "ordinary rerank overlaps blocked worker";
          return std::vector<double>{};
        },
        [] { return true; },
        [&](auto, const auto&, const auto& stop) {
          ++starts;
          // Hold the worker even after cancellation. A future destroyed
          // in the ordinary request would wait for the safety timeout.
          EXPECT_EQ(gate.wait_for(std::chrono::seconds(3)),
                    std::future_status::ready);
          EXPECT_TRUE(stop());
          finished = true;
          return std::vector<ContextScore>{{0, -3}, {5, -2}};
        });
    for (int i = 0; i < 2; ++i) {
      const auto answer = backend(request);
      EXPECT_EQ(answer.status, zenz::kZenzWireStatusOk);
      EXPECT_FALSE(answer.token_info.empty());
      EXPECT_EQ(answer.value, std::string(1, 0));
      EXPECT_FALSE(finished.load());
    }
    request.prepare_rerank = false;
    request.homophones.clear();
    request.rerank = true;
    request.verify_target = std::string("B公園") + '\0' + "公演";
    EXPECT_NE(backend(request).status, zenz::kZenzWireStatusOk);
    release.set_value();
  }
  EXPECT_TRUE(finished.load());
  EXPECT_EQ(starts.load(), 1);
}

TEST(LlamaVerifyBackendTest, RerankIsOptionalAndReturnsOnlyAnIndex) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  auto verifier = std::make_shared<LlamaVerifier>(options);
  PosixZenzRequest request;
  request.verify = true;
  request.rerank = true;
  request.prompt = "\uEE02運動の後は\uEE03設定\uEE00カタガコル\uEE01";
  request.verify_target = std::string("C型が凝る") + '\0' + kTarget;
  EXPECT_NE(CreateLlamaVerifyBackend(verifier)(request).status,
            zenz::kZenzWireStatusOk);
  int calls = 0;
  double margin = 0;
  bool ready = false;
  auto backend = CreateLlamaVerifyBackend(
      verifier, std::chrono::seconds(60),
      [&](auto context, const auto& words, const auto&, uint32_t) {
        ++calls;
        EXPECT_EQ(context, "運動の後は");
        EXPECT_EQ(words, (std::vector<std::string>{"型が凝る", kTarget}));
        return std::vector<double>{-100, -100 + margin};
      },
      [&] { return ready; });
  PosixZenzRequest initial = request;
  initial.rerank = false;
  initial.verify_target = kTarget;
  const auto pending = backend(initial);
  EXPECT_EQ(pending.status, zenz::kZenzWireStatusOk);
  EXPECT_EQ(pending.debug.find(" rinna=1"), std::string::npos);
  EXPECT_NE(backend(request).status, zenz::kZenzWireStatusOk);
  EXPECT_EQ(calls, 0);
  ready = true;
  EXPECT_NE(backend(initial).debug.find(" rinna=1"), std::string::npos);
  EXPECT_EQ(backend(request).value, std::string(1, 0));
  margin = 99;
  const auto response = backend(request);
  EXPECT_EQ(response.status, zenz::kZenzWireStatusOk);
  EXPECT_EQ(response.value, std::string(1, 1));
  EXPECT_TRUE(response.token_info.empty());
  EXPECT_TRUE(response.debug.empty());
  request.verify_target.push_back('\0');
  EXPECT_NE(backend(request).status, zenz::kZenzWireStatusOk);
  request.verify_target = std::string("2型が凝る") + '\0' + kTarget;
  EXPECT_NE(backend(request).status, zenz::kZenzWireStatusOk);
  EXPECT_EQ(calls, 2);
  request.verify_target.front() = 'A';
  margin = 0.6;
  EXPECT_EQ(backend(request).value, std::string(1, 0));
  margin = 0.8;
  EXPECT_EQ(backend(request).value, std::string(1, 1));
  request.verify_target += std::string(1, '\0') + "第三案";
  EXPECT_NE(backend(request).status, zenz::kZenzWireStatusOk);
  EXPECT_EQ(calls, 4);
}

TEST(LlamaVerifyBackendTest, RerankStopsAtDisconnectEvenBetweenPolls) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  auto verifier = std::make_shared<LlamaVerifier>(options);
  PosixZenzRequest request;
  request.verify = request.rerank = true;
  request.prompt = "\uEE02橋の架設工事のために事務所の\uEE00カセツヒ\uEE01";
  request.verify_target = std::string("C仮設費") + '\0' + "架設費";
  int calls = 0;
  int disconnect = 0;
  int peer = -1;
  bool during = false;
  auto backend = CreateLlamaVerifyBackend(
      verifier, std::chrono::seconds(60),
      [&](auto, const auto&, const auto& stop, uint32_t) {
        EXPECT_FALSE(stop());
        if (++calls == disconnect) {
          EXPECT_EQ(shutdown(peer, SHUT_WR), 0);
          if (during) {
            const auto limit =
                std::chrono::steady_clock::now() + std::chrono::seconds(1);
            while (!stop() && std::chrono::steady_clock::now() < limit) {
            }
            EXPECT_TRUE(stop());
            EXPECT_TRUE(stop());
          }
        }
        // Even if the scorer finishes before another callback, neither
        // the full nor the local comparison may accept a stale answer.
        return std::vector<double>{-10, calls == 1 ? -2.0 : -9.0};
      });
  for (int at : {1, 2, 0}) {
    for (bool in_decode : {false, true}) {
      int sockets[2];
      ASSERT_EQ(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets), 0);
      request.peer_fd = sockets[0];
      peer = sockets[1];
      calls = 0;
      disconnect = at;
      during = in_decode;
      const auto response = backend(request);
      close(peer);
      close(request.peer_fd);
      EXPECT_EQ(calls, at ? at : 2);
      if (at) {
        EXPECT_EQ(response.status, zenz::kZenzWireStatusError);
        EXPECT_TRUE(response.value.empty());
      } else {
        EXPECT_EQ(response.status, zenz::kZenzWireStatusOk);
        EXPECT_EQ(response.value, std::string(1, 0));
      }
    }
  }
}

TEST(LlamaVerifyBackendTest, RepeatedCompoundRequiresLocalSupport) {
  if (ModelPath().empty()) GTEST_SKIP();
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  options.use_gpu = false;
  auto verifier = std::make_shared<LlamaVerifier>(options);
  std::vector<std::string> contexts;
  auto backend = CreateLlamaVerifyBackend(
      verifier, std::chrono::seconds(60),
      [&](auto context, const auto&, const auto&, uint32_t rerank_budget_msec) {
        EXPECT_EQ(rerank_budget_msec, 40u);
        contexts.emplace_back(context);
        return std::vector<double>{-10, contexts.size() == 1 ? -2.0 : -9.0};
      });
  PosixZenzRequest request;
  request.verify = request.rerank = true;
  request.timeout_msec = 50;
  request.rerank_budget_msec = 40;
  request.prompt = "\uEE02橋の架設工事のために事務所の\uEE00カセツヒ\uEE01";
  request.verify_target = std::string("C仮設費") + '\0' + "架設費";
  EXPECT_EQ(backend(request).value, std::string(1, 0));
  EXPECT_EQ(contexts, (std::vector<std::string>{"橋の架設工事のために事務所の",
                                                "工事のために事務所の"}));
}

TEST_P(LlamaVerifierTest, ReusedRankingDoesNotFreezeNextTokenOrEnd) {
  const std::string model = ModelPath();
  if (model.empty()) {
    GTEST_SKIP() << "TITIQ_ZENZ_TEST_MODEL is not set";
  }
  struct Request {
    const char* prompt;
    const char* target;
  };
  const Request requests[] = {{kPrompt, kTarget}, {kPrompt, kTarget},
                              {kPrompt, "方がこる"}, {kPrompt, ""},
                              {kPrompt, kTarget}, {"カタガコオル", kTarget}};
  using Answer = std::vector<zenz::ZenzTokenInfo>;
  std::vector<Answer> fresh;
  for (bool reuse : {false, true}) {
    SCOPED_TRACE(reuse);
    LlamaVerifierOptions options;
    options.model_path = model;
    options.use_gpu = GetParam();
    options.reuse_prefix = reuse;
    LlamaVerifier verifier(options);
    std::string error;
    ASSERT_TRUE(verifier.Load(&error)) << error;
    Answer got;
    Answer previous;
    float first_score = 0;
    for (size_t n = 0; n < std::size(requests); ++n) {
      SCOPED_TRACE(n);
      const auto& [prompt, target] = requests[n];
      LlamaVerifierStats stats;
      ASSERT_TRUE(verifier.Verify(prompt, target, &got, &stats, &error))
          << error;
      ASSERT_EQ(got.size(), stats.target_tokens + 1);
      ASSERT_TRUE(got.back().bytes.empty());
      std::string spelled;
      for (const auto& token : got) {
        spelled += token.bytes;
        ASSERT_EQ(token.top.size(), options.top_k);
      }
      EXPECT_EQ(spelled, target);
      if (!reuse) {
        EXPECT_EQ(stats.reused_tokens, 0);
        fresh.push_back(got);
        continue;
      }
      ASSERT_EQ(got.size(), fresh[n].size());
      if (n == 0) first_score = got.front().logprob;
      // After the first two identical requests, reusing a prefix changes
      // the decode batch. Metal can round scores differently across batches
      // even without the ranking cache. Always check the actual token and
      // every rank, and compare cached rows exactly below.
      const bool compare_scores = !stats.gpu || n <= 1;
      if (compare_scores) {
        ASSERT_TRUE(SameTokens(got, fresh[n]));
      }
      if (n == 1) {
        EXPECT_EQ(stats.reused_tokens,
                  stats.prompt_tokens + stats.target_tokens);
      }
      if (n >= 2 && n <= 4) {
        // The first row successively predicts 肩, 方, end, then 肩 again.
        EXPECT_GE(stats.reused_tokens, stats.prompt_tokens);
        EXPECT_NE(got.front().bytes, previous.front().bytes);
        EXPECT_NE(got.front().logprob, previous.front().logprob);
      }
      for (size_t i = 0; i < got.size(); ++i) {
        EXPECT_EQ(got[i].bytes, fresh[n][i].bytes);
        EXPECT_TRUE(std::isfinite(got[i].logprob));
        if (n == 1) EXPECT_EQ(got[i].logprob, previous[i].logprob);
        if (n == 4 && i == 0) {
          // Returning from end to the original token on the same row
          // must also restore that token's own score.
          EXPECT_EQ(got[i].logprob, first_score);
        }
        for (size_t j = 0; j < got[i].top.size(); ++j) {
          const auto& alt = got[i].top[j];
          const auto& expected = fresh[n][i].top[j];
          EXPECT_EQ(alt.bytes, expected.bytes);
          if (compare_scores) {
            EXPECT_NEAR(alt.logprob, expected.logprob, 1e-3);
          }
          if (n == 1 || (n >= 2 && n <= 4 && i == 0)) {
            // Identical cached rows must retain every rank exactly,
            // including the end row of the repeated sentence.
            EXPECT_EQ(alt.bytes, previous[i].top[j].bytes);
            EXPECT_EQ(alt.logprob, previous[i].top[j].logprob);
          }
        }
      }
      previous = got;
    }
  }
}

// Reuse moves rows across the four-row boundary in the arm64 kernels.
// Check every remainder against independent full decodes on the CPU.
TEST(LlamaVerifierRankingTest, CpuPrefixReuseAcrossBatchBoundaries) {
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  if (options.model_path.empty()) {
    GTEST_SKIP() << "TITIQ_ZENZ_TEST_MODEL is not set";
  }
  options.use_gpu = false;
  LlamaVerifier cached(options);
  options.reuse_prefix = false;
  LlamaVerifier full(options);
  std::string error;
  ASSERT_TRUE(cached.Load(&error)) << error;
  ASSERT_TRUE(full.Load(&error)) << error;
  bool seen[4] = {};
  for (int length = 1; length <= 12; ++length) {
    SCOPED_TRACE(length);
    std::vector<zenz::ZenzTokenInfo> got, expected;
    LlamaVerifierStats stats;
    // Reset to the same prompt before each suffix.
    ASSERT_TRUE(cached.Verify(kPrompt, "", &got, &stats, &error)) << error;
    const std::string suffix(length, 'a');
    ASSERT_TRUE(cached.Verify(kPrompt, suffix, &got, &stats, &error)) << error;
    ASSERT_EQ(stats.reused_tokens, stats.prompt_tokens);
    seen[stats.target_tokens % 4] = true;
    ASSERT_TRUE(full.Verify(kPrompt, suffix, &expected, nullptr, &error))
        << error;
    ASSERT_TRUE(SameTokens(got, expected));
    for (size_t i = 0; i < got.size(); ++i) {
      ASSERT_EQ(got[i].top.size(), expected[i].top.size());
      for (size_t j = 0; j < got[i].top.size(); ++j) {
        EXPECT_EQ(got[i].top[j].bytes, expected[i].top[j].bytes);
        EXPECT_NEAR(got[i].top[j].logprob, expected[i].top[j].logprob, 1e-3);
      }
    }
  }
  for (bool covered : seen) EXPECT_TRUE(covered);
}

void ExpectSettings(const ThreadSettings& actual, const ThreadSettings& want) {
  EXPECT_EQ(actual.single, want.single);
  EXPECT_EQ(actual.batch, want.batch);
  EXPECT_EQ(actual.scoring, want.scoring);
}

constexpr ThreadSettings kCpuDefaults{6, 6, 4};
constexpr ThreadSettings kMetalDefaults{4, 4, 4};

TEST(LlamaVerifierSettingsTest, CpuRepackBuildMatchesArchitecture) {
  const std::string features = llama_print_system_info();
#if defined(__aarch64__)
  EXPECT_NE(features.find("REPACK = 1"), std::string::npos) << features;
#else
  EXPECT_EQ(features.find("REPACK = 1"), std::string::npos) << features;
#endif
}

TEST(LlamaVerifierSettingsTest, DeviceSpecificThreadDefaults) {
  const LlamaVerifierOptions options;
  ExpectSettings(options.cpu, kCpuDefaults);
  ExpectSettings(options.metal, kMetalDefaults);
}

TEST(LlamaVerifyBackendTest, SameGenerationDoesNotAuthorizeBranchReuse) {
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  if (options.model_path.empty()) GTEST_SKIP();
  auto verifier = std::make_shared<LlamaVerifier>(options);
  auto backend = CreateLlamaVerifyBackend(verifier);
  PosixZenzRequest request;
  request.verify = true;
  request.prompt = kPrompt;
  request.generation = 42;
  const auto run = [&](const std::string& target, bool initial, uint32_t id) {
    request.prepare_rerank = initial;
    request.verify_target = target;
    request.branch_id = id;
    auto response = backend(request);
    EXPECT_EQ(response.status, zenz::kZenzWireStatusOk);
    return response.debug;
  };
  const auto start = [&] {
    auto debug = run(kTarget, true, 0);
    constexpr std::string_view field = " branch_id=";
    const auto pos = debug.find(field);
    EXPECT_EQ(debug.find(" batch_verify=1") != debug.npos, pos != debug.npos);
    if (pos == debug.npos) return uint32_t{0};
    return static_cast<uint32_t>(
        std::strtoul(debug.c_str() + pos + field.size(), nullptr, 10));
  };
  const auto first = start();
  if (!first) {
    ASSERT_NE(run(kTarget, true, 0).find("device=cpu"), std::string::npos);
    GTEST_SKIP() << "Metal is unavailable";
  }
  ASSERT_TRUE(zenz::IsZenzBranchId(first));
  for (auto stale : {uint32_t{0}, first}) {
    const auto second = start();
    ASSERT_NE(first, second);
    run("型が凝る", false, second);
    // The prompt, generation and target all match. A different session
    // without an ID, or carrying the old ID, must still decode the suffix.
    const auto debug = run(kTarget, false, stale);
    constexpr std::string_view prefix = "verify prompt_tokens=";
    ASSERT_TRUE(debug.starts_with(prefix));
    auto count = debug.substr(prefix.size());
    count = count.substr(0, count.find(' '));
    EXPECT_NE(debug.find(" reused=" + count + " "), std::string::npos);
  }
}

TEST_P(LlamaVerifierTest, VerifiesAlternativeOnlyOnAnActiveMatchingPath) {
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  if (options.model_path.empty()) GTEST_SKIP();
  options.use_gpu = GetParam();
  LlamaVerifier verifier(options);
  std::string error;
  ASSERT_TRUE(verifier.Load(&error)) << error;
  std::vector<zenz::ZenzTokenInfo> got;
  LlamaVerifierStats stats;
  constexpr char primary[] = "型が凝る";
  constexpr char alternative[] = "型がこる";
  const auto check = [&](std::string_view target, std::string_view extra = {},
                         uint32_t id = 1, std::string_view prompt = kPrompt) {
    return verifier.Verify(prompt, target, &got, &stats, &error,
                           LlamaVerifier::Check::kRegular, id, extra);
  };
  // Independent results for both suffixes, including the prediction of EOS.
  ASSERT_TRUE(check(primary)) << error;
  const auto expected_primary = got;
  ASSERT_TRUE(check(alternative)) << error;
  const auto expected_other = got;
  const auto expect_result = [&](const auto& expected) {
    ASSERT_EQ(got.size(), expected.size());
    for (size_t i = 0; i < got.size(); ++i) {
      EXPECT_EQ(got[i].bytes, expected[i].bytes);
      // Metal can round the same logits differently across batch widths.
      EXPECT_NEAR(got[i].logprob, expected[i].logprob, 0.1);
      ASSERT_FALSE(got[i].top.empty());
      EXPECT_EQ(got[i].top.front().bytes, expected[i].top.front().bytes);
    }
  };
  verifier.BeginConversion(1);
  ASSERT_TRUE(check(kTarget, primary)) << error;
  EXPECT_EQ(stats.batch_extra, 0);
  const bool gpu = stats.gpu;
  ASSERT_TRUE(check(primary, alternative)) << error;
  EXPECT_EQ(stats.gpu, gpu);
  const int extra = stats.batch_extra;
  EXPECT_EQ(extra > 0, gpu);
  expect_result(expected_primary);
  ASSERT_TRUE(check(alternative)) << error;
  EXPECT_EQ(stats.branch_saved, extra);
  EXPECT_EQ(stats.scoring_rows == 0, gpu);
  expect_result(expected_other);

  ASSERT_TRUE(check(kTarget, primary)) << error;
  EXPECT_EQ(stats.batch_extra > 0, gpu);
  ASSERT_TRUE(check(primary, alternative, 2)) << error;
  EXPECT_EQ(stats.branch_saved, 0);
  EXPECT_EQ(stats.batch_extra, 0);
  EXPECT_GT(stats.scoring_rows, 0);
  verifier.BeginConversion(2);
  ASSERT_TRUE(check(kTarget, {}, 2)) << error;
  ASSERT_TRUE(check(primary, alternative, 2, "前文カタガコル"))
      << error;
  EXPECT_EQ(stats.batch_extra, 0);
}

TEST_P(LlamaVerifierTest, DisplacedSuffixIsScopedToOneConversion) {
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  if (options.model_path.empty())
    GTEST_SKIP() << "TITIQ_ZENZ_TEST_MODEL is not set";
  options.use_gpu = GetParam();
  LlamaVerifier verifier(options);
  std::string error;
  ASSERT_TRUE(verifier.Load(&error)) << error;
  std::vector<zenz::ZenzTokenInfo> got;
  LlamaVerifierStats stats;
  constexpr char other[] = "型が凝る";
  const auto check = [&](std::string_view target, uint32_t generation = 1,
                         std::string_view prompt = kPrompt) {
    return verifier.Verify(prompt, target, &got, &stats, &error,
                           LlamaVerifier::Check::kRegular, generation);
  };
  verifier.BeginConversion(1);
  ASSERT_TRUE(check(kTarget)) << error;
  const bool gpu = stats.gpu;
  const auto original = zenz::EncodeZenzTokenInfo(got);
  ASSERT_FALSE(original.empty());
  ASSERT_TRUE(check(other)) << error;
  ASSERT_TRUE(check(other)) << error;
  EXPECT_EQ(stats.scoring_rows, 0);
  ASSERT_TRUE(check(kTarget)) << error;
  EXPECT_EQ(stats.gpu, gpu);
  EXPECT_EQ(stats.branch_saved > 0, gpu);
  EXPECT_EQ(stats.scoring_rows == 0, gpu);
  if (gpu) EXPECT_EQ(zenz::EncodeZenzTokenInfo(got), original);

  // A later edit shares only part of the displaced answer. The model
  // still needs to predict the new suffix and the new end-of-text row.
  ASSERT_TRUE(check(other)) << error;
  const std::string extended = std::string(kTarget) + "ので";
  ASSERT_TRUE(check(extended)) << error;
  EXPECT_EQ(stats.branch_saved > 0, gpu);
  EXPECT_GT(stats.scoring_rows, 0);
  std::string spelled;
  for (const auto& token : got) spelled += token.bytes;
  EXPECT_EQ(spelled, extended);
  if (gpu) {
    // Compare with an independent, branch-free run. Use the same batch
    // boundary as the restored path to avoid Metal batch rounding.
    LlamaVerifier fresh(options);
    ASSERT_TRUE(fresh.Load(&error)) << error;
    std::vector<zenz::ZenzTokenInfo> expected;
    ASSERT_TRUE(fresh.Verify(kPrompt, kTarget, &expected, nullptr, &error));
    ASSERT_TRUE(fresh.Verify(kPrompt, extended, &expected, nullptr, &error));
    ASSERT_TRUE(SameTokens(got, expected));
    ASSERT_TRUE(got.back().bytes.empty());
    for (size_t i = 0; i < got.size(); ++i) {
      ASSERT_EQ(got[i].top.size(), expected[i].top.size());
      for (size_t j = 0; j < got[i].top.size(); ++j) {
        EXPECT_EQ(got[i].top[j].bytes, expected[i].top[j].bytes);
        EXPECT_NEAR(got[i].top[j].logprob, expected[i].top[j].logprob, 1e-3);
      }
    }
  }
  ASSERT_TRUE(check(other)) << error;
  verifier.SetStop([] { return true; });
  ASSERT_FALSE(check(extended));
  EXPECT_EQ(error, "verifier_stopped");
  EXPECT_TRUE(got.empty());
  verifier.SetStop({});
  ASSERT_TRUE(check(extended)) << error;
  EXPECT_EQ(stats.branch_saved, 0);
  EXPECT_GT(stats.scoring_rows, 0);
  verifier.BeginConversion(1);
  ASSERT_TRUE(check(extended)) << error;

  // A new first request invalidates the fork even if IDs are recycled.
  ASSERT_TRUE(check(other)) << error;
  verifier.BeginConversion(1);
  ASSERT_TRUE(check(extended)) << error;
  EXPECT_EQ(stats.branch_saved, 0);
  EXPECT_GT(stats.scoring_rows, 0);
  ASSERT_TRUE(check(other)) << error;
  ASSERT_TRUE(check(extended, 1, "前文カタガコル")) << error;
  EXPECT_EQ(stats.branch_saved, 0);
  ASSERT_TRUE(check(kTarget)) << error;
  ASSERT_TRUE(check(other)) << error;
  ASSERT_TRUE(check(kTarget, 2)) << error;
  EXPECT_EQ(stats.branch_saved, 0);
  EXPECT_GT(stats.scoring_rows, 0);
}

TEST_P(LlamaVerifierTest, DisplacedSuffixNeverShortensThePrompt) {
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  if (options.model_path.empty())
    GTEST_SKIP() << "TITIQ_ZENZ_TEST_MODEL is not set";
  options.use_gpu = GetParam();
  options.context_size = 128;
  LlamaVerifier verifier(options);
  std::string error;
  ASSERT_TRUE(verifier.Load(&error)) << error;
  std::vector<zenz::ZenzTokenInfo> got;
  LlamaVerifierStats stats;
  verifier.BeginConversion(1);
  for (const auto& text :
       {Repeat("あ", 80), Repeat("い", 80), Repeat("あ", 80)}) {
    ASSERT_TRUE(verifier.Verify(kPrompt, text, &got, &stats, &error,
                                LlamaVerifier::Check::kRegular, 1))
        << error;
    EXPECT_EQ(stats.branch_saved, 0);
    EXPECT_EQ(stats.scoring_rows,
              stats.target_tokens + (stats.reused_tokens == 0));
    EXPECT_EQ(stats.context_steps_dropped, 0);
    EXPECT_EQ(stats.conditions_dropped, 0);
    EXPECT_FALSE(stats.fell_back);
  }
}

TEST_P(LlamaVerifierTest, ParallelRowsRemainInTokenOrderWhenReused) {
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  if (options.model_path.empty()) {
    GTEST_SKIP() << "TITIQ_ZENZ_TEST_MODEL is not set";
  }
  options.use_gpu = GetParam();
  LlamaVerifier verifier(options);
  std::string error;
  ASSERT_TRUE(verifier.Load(&error)) << error;
  const std::string target =
      "今日は空が晴れているので、午後から近くの図書館まで歩いて行きます。";
  std::vector<zenz::ZenzTokenInfo> first, cached;
  LlamaVerifierStats stats;
  ASSERT_TRUE(verifier.Verify(kPrompt, target, &first, &stats, &error)) << error;
  ASSERT_GE(first.size(), 16);
  const bool gpu = stats.gpu;
  ExpectSettings(stats.settings, gpu ? kMetalDefaults : kCpuDefaults);
  EXPECT_EQ(stats.scoring_rows, first.size());
  EXPECT_EQ(stats.scoring_parts, 4);
  // Compare against an independent serial decode of the same full batch.
  LlamaVerifierOptions serial_options = options;
  serial_options.use_gpu = gpu;
  serial_options.cpu = {1, 1, 1};
  serial_options.metal = {1, 1, 1};
  LlamaVerifier serial(serial_options);
  ASSERT_TRUE(serial.Load(&error)) << error;
  std::vector<zenz::ZenzTokenInfo> reference;
  ASSERT_TRUE(serial.Verify(kPrompt, target, &reference, &stats, &error))
      << error;
  ASSERT_EQ(stats.gpu, gpu);
  ExpectSettings(stats.settings, {1, 1, 1});
  EXPECT_EQ(stats.scoring_rows, reference.size());
  EXPECT_EQ(stats.scoring_parts, 1);
  ASSERT_TRUE(SameTokens(first, reference));
  ASSERT_TRUE(verifier.Verify(kPrompt, target, &cached, &stats, &error)) << error;
  EXPECT_EQ(stats.reused_tokens, stats.prompt_tokens + stats.target_tokens);
  EXPECT_EQ(stats.gpu, gpu);
  ExpectSettings(stats.settings, stats.gpu ? kMetalDefaults : kCpuDefaults);
  EXPECT_EQ(stats.scoring_rows, 0);
  EXPECT_EQ(stats.scoring_parts, 0);
  ASSERT_EQ(first.size(), cached.size());
  std::string spelled;
  for (size_t i = 0; i < first.size(); ++i) {
    spelled += first[i].bytes;
    EXPECT_EQ(first[i].logprob, cached[i].logprob);
    ASSERT_EQ(first[i].top.size(), options.top_k);
    ASSERT_EQ(reference[i].top.size(), first[i].top.size());
    ASSERT_EQ(cached[i].top.size(), first[i].top.size());
    for (size_t j = 0; j < first[i].top.size(); ++j) {
      EXPECT_EQ(first[i].top[j].bytes, reference[i].top[j].bytes);
      EXPECT_NEAR(first[i].top[j].logprob, reference[i].top[j].logprob, 1e-3);
      EXPECT_EQ(first[i].top[j].bytes, cached[i].top[j].bytes);
      EXPECT_EQ(first[i].top[j].logprob, cached[i].top[j].logprob);
    }
  }
  EXPECT_EQ(spelled, target);
}

TEST_P(LlamaVerifierTest, MetalPaddingPreservesRealRowsAndTrimsBeforeReuse) {
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  if (options.model_path.empty()) GTEST_SKIP();
  options.use_gpu = GetParam();
  options.context_size = 128;
  LlamaVerifier verifier(options);
  std::string error;
  ASSERT_TRUE(verifier.Load(&error)) << error;
  LlamaVerifierStats stats;
  std::vector<zenz::ZenzTokenInfo> got;
  std::string text;
  ASSERT_TRUE(verifier.Verify(kPrompt, text, &got, &stats, &error)) << error;
  if (options.use_gpu && !stats.gpu) GTEST_SKIP() << "Metal is unavailable";
  const bool gpu = stats.gpu;
  // At the last extension only the real suffix fits. A retained EOS
  // would also corrupt the scores when extending the previous prefix.
  for (int n : {16, 17, 31, 32, 17}) {
    SCOPED_TRACE(n);
    const int prefix = stats.prompt_tokens + stats.target_tokens;
    ASSERT_LE(prefix + n, options.context_size);
    text += Repeat("あ", n);
    ASSERT_TRUE(verifier.Verify(kPrompt, text, &got, &stats, &error)) << error;
    ASSERT_EQ(stats.reused_tokens, prefix);
    EXPECT_EQ(stats.gpu, gpu);
    EXPECT_FALSE(stats.padding_retry);
    EXPECT_EQ(stats.metal_padding,
              gpu && n > 16 && n < 32 && prefix + 32 <= options.context_size
                  ? 32 - n
                  : 0);
    EXPECT_EQ(stats.scoring_rows, n);
    EXPECT_EQ(stats.prompt_tokens + stats.target_tokens, prefix + n);
    ASSERT_EQ(got.size(), stats.target_tokens + 1);
    EXPECT_TRUE(got.back().bytes.empty());
    std::string spelled;
    for (const auto& token : got) spelled += token.bytes;
    EXPECT_EQ(spelled, text);
    const auto encoded = zenz::EncodeZenzTokenInfo(got);
    ASSERT_TRUE(verifier.Verify(kPrompt, text, &got, &stats, &error)) << error;
    EXPECT_EQ(stats.reused_tokens, prefix + n);
    EXPECT_EQ(stats.metal_padding, 0);
    EXPECT_EQ(zenz::EncodeZenzTokenInfo(got), encoded);
  }
}

TEST(LlamaVerifierFallbackTest, MetalPaddingRetriesRealLengthBeforeCpu) {
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  if (options.model_path.empty()) GTEST_SKIP();
  std::vector<zenz::ZenzTokenInfo> expected, got;
  std::string error;
  LlamaVerifierStats stats;
  const auto target = Repeat("あ", 12);
  {
    LlamaVerifier verifier(options);
    ASSERT_TRUE(verifier.Load(&error)) << error;
    ASSERT_TRUE(verifier.Verify(kPrompt, target, &expected, &stats, &error))
        << error;
    if (!stats.gpu) GTEST_SKIP() << "Metal is unavailable";
    ASSERT_GT(stats.metal_padding, 0);
  }
  options.fail_metal_padding_for_test = true;
  LlamaVerifier verifier(options);
  ASSERT_TRUE(verifier.Load(&error)) << error;
  ASSERT_TRUE(verifier.Verify(kPrompt, target, &got, &stats, &error)) << error;
  EXPECT_TRUE(stats.padding_retry);
  EXPECT_TRUE(stats.gpu);
  EXPECT_FALSE(stats.fell_back);
  EXPECT_EQ(stats.metal_padding, 0);
  ASSERT_EQ(got.size(), expected.size());
  for (size_t i = 0; i < got.size(); ++i) {
    EXPECT_EQ(got[i].bytes, expected[i].bytes);
    EXPECT_NEAR(got[i].logprob, expected[i].logprob, 0.1);
  }
}

TEST_P(LlamaVerifierTest, ScoringSplitsOnlyNewRowsUpToTheDeviceLimit) {
  LlamaVerifierOptions options;
  options.model_path = ModelPath();
  if (options.model_path.empty()) {
    GTEST_SKIP() << "TITIQ_ZENZ_TEST_MODEL is not set";
  }
  options.use_gpu = GetParam();
  options.cpu = {1, 2, 4};
  options.metal = {2, 4, 3};
  LlamaVerifier verifier(options);
  std::string error;
  ASSERT_TRUE(verifier.Load(&error)) << error;
  LlamaVerifierStats stats;
  std::vector<zenz::ZenzTokenInfo> got;
  ASSERT_TRUE(verifier.Verify(kPrompt, kTarget, &got, &stats, &error)) << error;
  if (options.use_gpu && !stats.gpu) {
    GTEST_SKIP() << "Metal is unavailable";
  }
  const bool gpu = stats.gpu;
  const ThreadSettings expected = gpu ? options.metal : options.cpu;
  ExpectSettings(stats.settings, expected);
  // The shared prefix already includes the row predicting the first added
  // character. Each extension therefore adds exactly the suffix's rows.
  std::string target = kTarget;
  struct Extension {
    int rows;
    int parts;
  };
  constexpr Extension steps[] = {{1, 1},  {7, 1},  {8, 2},  {11, 2},
                                 {12, 3}, {15, 3}, {16, 4}, {0, 0}};
  for (const Extension step : steps) {
    SCOPED_TRACE(step.rows);
    const int prefix = stats.prompt_tokens + stats.target_tokens;
    target += Repeat("あ", step.rows);
    ASSERT_TRUE(verifier.Verify(kPrompt, target, &got, &stats, &error))
        << error;
    EXPECT_EQ(stats.gpu, gpu);
    EXPECT_FALSE(stats.fell_back);
    ExpectSettings(stats.settings, expected);
    EXPECT_EQ(stats.reused_tokens, prefix);
    ASSERT_EQ(stats.prompt_tokens + stats.target_tokens, prefix + step.rows);
    EXPECT_EQ(stats.scoring_rows, step.rows);
    EXPECT_EQ(stats.scoring_parts, std::min(step.parts, expected.scoring));
    std::string spelled;
    for (const auto& token : got) spelled += token.bytes;
    EXPECT_EQ(spelled, target);
  }
}

void CheckFallback(LlamaVerifierOptions options, const ThreadSettings& cpu_want,
                   const ThreadSettings& metal_want) {
  options.model_path = ModelPath();
  if (options.model_path.empty()) {
    GTEST_SKIP() << "TITIQ_ZENZ_TEST_MODEL is not set";
  }
  const std::string target = "今日は空が晴れているので散歩に行きます。";
  std::string error;
  LlamaVerifierStats stats;
  std::vector<zenz::ZenzTokenInfo> got, reference;
  // Establish Metal availability before injecting the first decode failure.
  {
    LlamaVerifier probe(options);
    ASSERT_TRUE(probe.Load(&error)) << error;
    ASSERT_TRUE(probe.Verify(kPrompt, target, &got, &stats, &error)) << error;
    if (!stats.gpu) {
      GTEST_SKIP() << "Metal is unavailable";
    }
    ExpectSettings(stats.settings, metal_want);
    EXPECT_FALSE(stats.fell_back);
    EXPECT_EQ(stats.scoring_parts, metal_want.scoring);
  }
  // Load has initialized the global logger. Count only repack events in
  // this serial test, restoring the original logger even on assertion exit.
  struct RepackCounter {
    ggml_log_callback previous = nullptr;
    void* data = nullptr;
    std::atomic<int> count{0};
    RepackCounter() {
      llama_log_get(&previous, &data);
      llama_log_set(
          [](ggml_log_level, const char* text, void* self) {
            if (std::string_view(text).find(": repack tensor ") !=
                std::string_view::npos) {
              ++static_cast<RepackCounter*>(self)->count;
            }
          },
          this);
    }
    ~RepackCounter() { llama_log_set(previous, data); }
  } repacks;
  // A load failure happens before Verify, so the request starts on the CPU.
  {
    LlamaVerifierOptions cpu = options;
    cpu.fail_gpu_for_test = true;
    LlamaVerifier at_load(cpu);
    ASSERT_TRUE(at_load.Load(&error)) << error;
    ASSERT_TRUE(at_load.Verify(kPrompt, target, &reference, &stats, &error))
        << error;
    EXPECT_FALSE(stats.gpu);
    EXPECT_FALSE(stats.fell_back);
    ExpectSettings(stats.settings, cpu_want);
    EXPECT_EQ(stats.scoring_parts, cpu_want.scoring);
  }
  const int cpu_repacks = repacks.count.exchange(0);
#if defined(__aarch64__)
  EXPECT_GT(cpu_repacks, 0);
#else
  EXPECT_EQ(cpu_repacks, 0);
#endif
  const std::string encoded = zenz::EncodeZenzTokenInfo(reference);
  ASSERT_FALSE(encoded.empty());
  options.fail_gpu_decode_for_test = true;
  int preparations = 0;
  options.on_first_context = [&] { ++preparations; };
  LlamaVerifier verifier(options);
  ASSERT_TRUE(verifier.Load(&error)) << error;
  EXPECT_EQ(preparations, 1);
  EXPECT_EQ(repacks.count.load(), 0);
  ASSERT_TRUE(verifier.Verify(kPrompt, target, &got, &stats, &error)) << error;
  EXPECT_TRUE(stats.fell_back);
  EXPECT_EQ(preparations, 1);
  EXPECT_EQ(repacks.count.load(), cpu_repacks);
  EXPECT_FALSE(stats.gpu);
  ExpectSettings(stats.settings, cpu_want);
  EXPECT_EQ(stats.reused_tokens, 0);
  EXPECT_EQ(stats.scoring_rows, reference.size());
  EXPECT_EQ(stats.scoring_parts, cpu_want.scoring);
  ASSERT_TRUE(SameTokens(got, reference));
  EXPECT_EQ(zenz::EncodeZenzTokenInfo(got), encoded);
  ASSERT_TRUE(verifier.Verify(kPrompt, target, &got, &stats, &error)) << error;
  EXPECT_FALSE(stats.fell_back);
  EXPECT_FALSE(stats.gpu);
  ExpectSettings(stats.settings, cpu_want);
  EXPECT_EQ(stats.reused_tokens, stats.prompt_tokens + stats.target_tokens);
  EXPECT_EQ(stats.scoring_rows, 0);
  EXPECT_EQ(stats.scoring_parts, 0);
  EXPECT_EQ(zenz::EncodeZenzTokenInfo(got), encoded);
}

TEST(LlamaVerifierFallbackTest, UsesCpuBatchDefaultAfterMetalFailure) {
  CheckFallback(LlamaVerifierOptions{}, kCpuDefaults, kMetalDefaults);
}

TEST(LlamaVerifierFallbackTest, DecodeFailureSwitchesSettingsOnlyOnce) {
  LlamaVerifierOptions options;
  options.cpu = {1, 4, 2};
  options.metal = {2, 1, 4};
  CheckFallback(options, options.cpu, options.metal);
}

TEST_P(LlamaVerifierTest, StoppedRequestLeavesTheReuseGood) {
  const std::string model = ModelPath();
  if (model.empty()) {
    GTEST_SKIP() << "TITIQ_ZENZ_TEST_MODEL is not set";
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
    GTEST_SKIP() << "TITIQ_ZENZ_TEST_MODEL is not set";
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
    GTEST_SKIP() << "TITIQ_ZENZ_TEST_MODEL is not set";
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
    GTEST_SKIP() << "TITIQ_ZENZ_TEST_MODEL is not set";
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
  bool gpu = false;
  for (size_t n = 40; n <= 120; ++n) {
    const std::string prompt = context + "\xEE\xB8\x80" +
                               reading_all.substr(0, n * 3) + "\xEE\xB8\x81";
    std::vector<zenz::ZenzTokenInfo> got;
    LlamaVerifierStats stats;
    ASSERT_TRUE(verifier.Verify(prompt, sentence_all.substr(0, n * 3 * 3 / 4 / 3 * 3),
                                &got, &stats, &error))
        << error;
    if (n == 40) gpu = stats.gpu;
    ASSERT_EQ(stats.gpu, gpu);
    ExpectSettings(stats.settings, stats.gpu ? kMetalDefaults : kCpuDefaults);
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
  printf(
      "recomputed per key: mean %.1f (sentence %.1f) worst %ld, "
      "fronts moved %ld of %ld keys, decode mean %.1f ms (%s)\n",
      static_cast<double>(total) / keys, static_cast<double>(sentence) / keys,
      worst, moves, keys, usec / 1000.0 / keys, gpu ? "gpu" : "cpu");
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
