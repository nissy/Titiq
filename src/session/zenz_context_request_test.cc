// Copyright 2026
// Licensed under the same terms as Mozc.

#include "session/zenz_context_request.h"

#include "gtest/gtest.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"

namespace mozc {
namespace session {
namespace {

config::Config EnabledConfig() {
  config::Config config;
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  return config;
}

TEST(ZenzContextRequestTest, DisabledZenzRequestsNothing) {
  config::Config config;
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(false);

  EXPECT_EQ(GetZenzPrecedingTextRequestLength(config,
                                              commands::Context::NORMAL, true),
            0);
}

TEST(ZenzContextRequestTest, DisabledLiveConversionStillRequests) {
  // With live conversion off, Space runs the Zenz check, which wants the
  // preceding text too.
  config::Config config;
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);

  EXPECT_EQ(GetZenzPrecedingTextRequestLength(config,
                                              commands::Context::NORMAL, true),
            24);
}

TEST(ZenzContextRequestTest, NonSnapshotStateRequestsNothing) {
  EXPECT_EQ(GetZenzPrecedingTextRequestLength(
                EnabledConfig(), commands::Context::NORMAL, false),
            0);
}

TEST(ZenzContextRequestTest, PasswordRequestsNothing) {
  EXPECT_EQ(GetZenzPrecedingTextRequestLength(
                EnabledConfig(), commands::Context::PASSWORD, true),
            0);
}

TEST(ZenzContextRequestTest, UsesProtoDefaultLength) {
  const config::Config config = EnabledConfig();
  EXPECT_FALSE(config.has_zenz_live_correction_left_context_length());

  EXPECT_EQ(GetZenzPrecedingTextRequestLength(config,
                                              commands::Context::NORMAL, true),
            24);
}

TEST(ZenzContextRequestTest, ClampsForAcquisition) {
  config::Config config = EnabledConfig();
  config.set_zenz_live_correction_left_context_length(4096);

  EXPECT_EQ(GetZenzPrecedingTextRequestLength(config,
                                              commands::Context::NORMAL, true),
            128);
}

TEST(ZenzContextRequestTest, ExplicitZeroLengthRemainsZero) {
  config::Config config = EnabledConfig();
  config.set_zenz_live_correction_left_context_length(0);

  EXPECT_EQ(GetZenzPrecedingTextRequestLength(config,
                                              commands::Context::NORMAL, true),
            0);
}

TEST(ZenzContextRequestTest, AttachUsesPresenceOnlyForNonzeroLength) {
  commands::Output output;

  AttachZenzPrecedingTextRequest(24, &output);
  ASSERT_TRUE(output.has_zenz_preceding_text_request_length());
  EXPECT_EQ(output.zenz_preceding_text_request_length(), 24);

  AttachZenzPrecedingTextRequest(0, &output);
  EXPECT_FALSE(output.has_zenz_preceding_text_request_length());
}

TEST(ZenzContextRequestTest, NullOutputIsAccepted) {
  AttachZenzPrecedingTextRequest(24, nullptr);
}

}  // namespace
}  // namespace session
}  // namespace mozc
