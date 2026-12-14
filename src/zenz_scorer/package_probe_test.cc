// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "zenz_scorer/package_probe.h"

#include <sys/socket.h>
#include <unistd.h>

#include <cstdint>
#include <string>

#include "testing/gunit.h"
#include "zenz/zenz_token_info.h"
#include "zenz/zenz_wire_protocol.h"

namespace mozc::zenz_scorer {
namespace {

class PackageProbeTest : public ::testing::Test {
 protected:
  void SetUp() override {
    ASSERT_EQ(socketpair(AF_UNIX, SOCK_STREAM, 0, pair_), 0);
    reply.magic = zenz::kZenzWireMagic;
    reply.version = zenz::kZenzWireVersionVerify;
    reply.kind = zenz::kZenzWireKindResponse;
    reply.generation = kProbeGeneration;
    reply.status = zenz::kZenzWireStatusOk;
    reply.debug_size = debug.size();
  }

  void TearDown() override {
    for (int fd : pair_) {
      if (fd >= 0) close(fd);
    }
  }

  void Check(bool expected) {
    const zenz::ZenzWireTokenInfoHeader header = {
        static_cast<uint32_t>(encoded.size())};
    std::string wire(reinterpret_cast<const char*>(&reply), sizeof(reply));
    wire.append(reinterpret_cast<const char*>(&header), sizeof(header));
    wire += debug;
    wire += encoded;
    if (truncate) wire.pop_back();
    ASSERT_EQ(write(pair_[1], wire.data(), wire.size()),
              static_cast<ssize_t>(wire.size()));
    ASSERT_EQ(shutdown(pair_[1], SHUT_WR), 0);
    EXPECT_EQ(VerifyPackagedScorer(pair_[0]), expected);
    ASSERT_EQ(shutdown(pair_[0], SHUT_WR), 0);
  }

  int pair_[2] = {-1, -1};
  zenz::ZenzWireResponseHeader reply = {};
  std::string debug = "verify target_tokens=3";
  std::string encoded = zenz::EncodeZenzTokenInfo(
      {{"テ"}, {"ス"}, {"ト"}, {""}});
  bool truncate = false;
};

TEST_F(PackageProbeTest, SendsSentenceCheck) {
  Check(true);
  zenz::ZenzWireRequestHeader request = {};
  ASSERT_EQ(recv(pair_[1], &request, sizeof(request), MSG_WAITALL),
            static_cast<ssize_t>(sizeof(request)));
  EXPECT_EQ(request.magic, zenz::kZenzWireMagic);
  EXPECT_EQ(request.kind, zenz::kZenzWireKindRequest);
  EXPECT_EQ(request.generation, kProbeGeneration);
  EXPECT_EQ(request.version, zenz::kZenzWireVersionVerify);
  zenz::ZenzWireVerifyHeader verify = {};
  ASSERT_EQ(recv(pair_[1], &verify, sizeof(verify), MSG_WAITALL),
            static_cast<ssize_t>(sizeof(verify)));
  const std::string prompt = "\uEE02\uEE00テスト\uEE01";
  EXPECT_EQ(request.prompt_size, prompt.size());
  EXPECT_EQ(verify.target_size, 9);
  char data[128];
  const auto count = recv(pair_[1], data, sizeof(data), MSG_WAITALL);
  ASSERT_GT(count, 0);
  EXPECT_EQ(std::string(data, count), prompt + "テスト");
}

TEST_F(PackageProbeTest, TokenBoundariesNeedNotMatchCharacters) {
  const std::string text = "テスト";
  encoded = zenz::EncodeZenzTokenInfo(
      {{text.substr(0, 1)}, {text.substr(1)}, {""}});
  Check(true);
}

TEST_F(PackageProbeTest, WrongMagic) {
  ++reply.magic;
  Check(false);
}

TEST_F(PackageProbeTest, MissingTokens) {
  encoded.clear();
  Check(false);
}

TEST_F(PackageProbeTest, OldVersion) {
  reply.version = zenz::kZenzWireVersion;
  Check(false);
}

TEST_F(PackageProbeTest, Rejected) {
  reply.status = zenz::kZenzWireStatusError;
  Check(false);
}

TEST_F(PackageProbeTest, WrongGeneration) {
  ++reply.generation;
  Check(false);
}

TEST_F(PackageProbeTest, WrongKind) {
  reply.kind = zenz::kZenzWireKindRequest;
  Check(false);
}

TEST_F(PackageProbeTest, UnexpectedValue) {
  reply.value_size = 1;
  Check(false);
}

TEST_F(PackageProbeTest, Truncated) {
  truncate = true;
  Check(false);
}

TEST_F(PackageProbeTest, MalformedEncoding) {
  encoded += "extra";
  Check(false);
}

TEST_F(PackageProbeTest, WrongSentence) {
  encoded = zenz::EncodeZenzTokenInfo({{"別"}, {""}});
  Check(false);
}

TEST_F(PackageProbeTest, MissingTerminator) {
  encoded = zenz::EncodeZenzTokenInfo({{"テスト"}});
  Check(false);
}

TEST_F(PackageProbeTest, EarlyTerminator) {
  encoded = zenz::EncodeZenzTokenInfo({{"テ"}, {""}, {"スト"}, {""}});
  Check(false);
}

}  // namespace
}  // namespace mozc::zenz_scorer
