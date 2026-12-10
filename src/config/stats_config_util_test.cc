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

#include "config/stats_config_util.h"

#include "testing/gunit.h"

#ifdef __ANDROID__
#include "base/file/temp_dir.h"
#include "config/config_handler.h"
#include "protocol/config.pb.h"
#include "testing/mozctest.h"
#endif  // __ANDROID__

#ifdef __APPLE__
#include <TargetConditionals.h>
#if TARGET_OS_OSX
#include <string>

#include "absl/strings/str_cat.h"
#include "base/file_util.h"
#include "base/system_util.h"
#include "testing/mozctest.h"
#endif  // TARGET_OS_OSX
#endif  // __APPLE__

namespace mozc {
namespace config {

#ifdef GOOGLE_JAPANESE_INPUT_BUILD

#ifdef TARGET_OS_OSX
class StatsConfigUtilTestMac : public ::mozc::testing::TestWithTempUserProfile {
 protected:
  std::string ConfigFilePath() const {
    return absl::StrCat(SystemUtil::GetUserProfileDirectory(),
                        "/.usagestats.db");
  }
};

#ifdef CHANNEL_DEV
TEST_F(StatsConfigUtilTestMac, IsEnabledIsAlwaysTrueInDevChannel) {
  // In dev channel, IsEnabled always returns true regardless of the file's
  // state.
  EXPECT_TRUE(StatsConfigUtil::IsEnabled());
  // SetEnabled is also a no-op that always returns true.
  EXPECT_TRUE(StatsConfigUtil::SetEnabled(false));
  EXPECT_TRUE(StatsConfigUtil::IsEnabled());
}

TEST_F(StatsConfigUtilTestMac, SetEnabledNeverWritesFileInDevChannel) {
  // In dev channel, SetEnabled must not touch the on-disk config file.
  EXPECT_TRUE(StatsConfigUtil::SetEnabled(true));
  EXPECT_FALSE(FileUtil::FileExists(ConfigFilePath()).ok());
  EXPECT_TRUE(StatsConfigUtil::SetEnabled(false));
  EXPECT_FALSE(FileUtil::FileExists(ConfigFilePath()).ok());
}
#else   // !CHANNEL_DEV
TEST_F(StatsConfigUtilTestMac, IsEnabledDefaultsToFalse) {
  // Without a config file, IsEnabled returns false.
  ASSERT_FALSE(FileUtil::FileExists(ConfigFilePath()).ok());
  EXPECT_FALSE(StatsConfigUtil::IsEnabled());
}

TEST_F(StatsConfigUtilTestMac, SetEnabledTrueRoundTrip) {
  EXPECT_TRUE(StatsConfigUtil::SetEnabled(true));
  EXPECT_TRUE(FileUtil::FileExists(ConfigFilePath()).ok());
  EXPECT_TRUE(StatsConfigUtil::IsEnabled());
}

TEST_F(StatsConfigUtilTestMac, SetEnabledFalseRoundTrip) {
  EXPECT_TRUE(StatsConfigUtil::SetEnabled(false));
  EXPECT_TRUE(FileUtil::FileExists(ConfigFilePath()).ok());
  EXPECT_FALSE(StatsConfigUtil::IsEnabled());
}

TEST_F(StatsConfigUtilTestMac, SetEnabledOverwritesPreviousValue) {
  EXPECT_TRUE(StatsConfigUtil::SetEnabled(true));
  EXPECT_TRUE(StatsConfigUtil::IsEnabled());
  EXPECT_TRUE(StatsConfigUtil::SetEnabled(false));
  EXPECT_FALSE(StatsConfigUtil::IsEnabled());
  EXPECT_TRUE(StatsConfigUtil::SetEnabled(true));
  EXPECT_TRUE(StatsConfigUtil::IsEnabled());
}
#endif  // CHANNEL_DEV
#endif  // TARGET_OS_OSX

#ifdef __ANDROID__
TEST(StatsConfigUtilTestAndroid, DefaultValueTest) {
  const TempFile config_file(testing::MakeTempFileOrDie());
  ConfigHandler::SetConfigFileNameForTesting(config_file.path());
  EXPECT_EQ(ConfigHandler::GetConfigFileNameForTesting(), config_file.path());
  ConfigHandler::Reload();
#ifdef CHANNEL_DEV
  EXPECT_TRUE(StatsConfigUtil::IsEnabled());
#else   // CHANNEL_DEV
  EXPECT_FALSE(StatsConfigUtil::IsEnabled());
#endif  // CHANNEL_DEV
}
#elif defined(__linux__)  // __ANDROID__
TEST(StatsConfigUtilTestLinux, DefaultValueTest) {
  EXPECT_FALSE(StatsConfigUtil::IsEnabled());
}
#endif                    // __linux__

#else   // !GOOGLE_JAPANESE_INPUT_BUILD
TEST(StatsConfigUtilTestNonOfficialBuild, DefaultValueTest) {
  EXPECT_FALSE(StatsConfigUtil::IsEnabled());
}

TEST(StatsConfigUtilTestNonOfficialBuild, NeverEnablesUsageStats) {
  EXPECT_FALSE(StatsConfigUtil::IsEnabled());

  EXPECT_FALSE(StatsConfigUtil::SetEnabled(true));
  EXPECT_FALSE(StatsConfigUtil::IsEnabled());

  EXPECT_TRUE(StatsConfigUtil::SetEnabled(false));
  EXPECT_FALSE(StatsConfigUtil::IsEnabled());
}
#endif  // GOOGLE_JAPANESE_INPUT_BUILD

}  // namespace config
}  // namespace mozc
