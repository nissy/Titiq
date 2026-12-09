#include "zenz/zenz_token_info.h"

#include <limits>
#include <string>
#include <vector>

#include "testing/gunit.h"

namespace mozc {
namespace zenz {
namespace {

std::vector<ZenzTokenInfo> SampleTokens() {
  ZenzTokenInfo first;
  first.bytes = "う";
  first.logprob = -0.585f;
  first.top = {{"う", -0.585f}, {"鬱", -1.75f}, {"ウ", -2.17f}};
  ZenzTokenInfo end;
  end.bytes = "";
  end.logprob = -0.001f;
  end.top = {{"", -0.001f}};
  return {first, end};
}

TEST(ZenzTokenInfoTest, RoundTrips) {
  const std::string encoded = EncodeZenzTokenInfo(SampleTokens());
  ASSERT_FALSE(encoded.empty());
  std::vector<ZenzTokenInfo> decoded;
  ASSERT_TRUE(DecodeZenzTokenInfo(encoded, &decoded));
  ASSERT_EQ(decoded.size(), 2);
  EXPECT_EQ(decoded[0].bytes, "う");
  EXPECT_FLOAT_EQ(decoded[0].logprob, -0.585f);
  ASSERT_EQ(decoded[0].top.size(), 3);
  EXPECT_EQ(decoded[0].top[1].bytes, "鬱");
  EXPECT_FLOAT_EQ(decoded[0].top[1].logprob, -1.75f);
  EXPECT_EQ(decoded[1].bytes, "");
  ASSERT_EQ(decoded[1].top.size(), 1);
}

TEST(ZenzTokenInfoTest, EncodesNothingOutOfBounds) {
  EXPECT_EQ(EncodeZenzTokenInfo({}), "");

  std::vector<ZenzTokenInfo> positive = SampleTokens();
  positive[0].logprob = 0.5f;
  EXPECT_EQ(EncodeZenzTokenInfo(positive), "");

  std::vector<ZenzTokenInfo> not_finite = SampleTokens();
  not_finite[0].top[0].logprob = -std::numeric_limits<float>::infinity();
  EXPECT_EQ(EncodeZenzTokenInfo(not_finite), "");

  std::vector<ZenzTokenInfo> long_token = SampleTokens();
  long_token[0].bytes.assign(kMaxZenzTokenInfoBytes + 1, 'a');
  EXPECT_EQ(EncodeZenzTokenInfo(long_token), "");

  std::vector<ZenzTokenInfo> many(kMaxZenzTokenInfoTokens + 1,
                                  SampleTokens()[1]);
  EXPECT_EQ(EncodeZenzTokenInfo(many), "");
}

TEST(ZenzTokenInfoTest, RejectsDamagedInput) {
  const std::string encoded = EncodeZenzTokenInfo(SampleTokens());
  std::vector<ZenzTokenInfo> decoded;
  EXPECT_FALSE(DecodeZenzTokenInfo("", &decoded));
  for (size_t size = 0; size < encoded.size(); ++size) {
    EXPECT_FALSE(DecodeZenzTokenInfo(encoded.substr(0, size), &decoded))
        << size;
    EXPECT_TRUE(decoded.empty());
  }
  EXPECT_FALSE(DecodeZenzTokenInfo(encoded + "x", &decoded));

  std::string other_version = encoded;
  other_version[0] = 2;
  EXPECT_FALSE(DecodeZenzTokenInfo(other_version, &decoded));
}

}  // namespace
}  // namespace zenz
}  // namespace mozc
