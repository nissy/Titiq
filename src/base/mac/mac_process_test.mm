// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "base/mac/mac_process.h"

#import <Cocoa/Cocoa.h>

#include "base/const.h"
#include "base/mac/mac_process_testing.h"
#include "base/mac/mac_util.h"
#include "testing/gunit.h"

namespace mozc {
namespace {

NSString *ServerDirectory() {
  return [NSString stringWithUTF8String:MacUtil::GetServerDirectory().c_str()];
}

// #282: the launch request carries the tool's application and the
// environment of this launch only. Nothing here opens an application.
TEST(MacProcessTest, ANamedToolOpensItsOwnApplicationWithTheGivenEnvironment) {
  NSDictionary *selection = @{@"TITIQ_TEST_SELECTION" : @"value"};
  const MacToolLaunch word = MacToolLaunchFor("word_register_dialog", selection);
  EXPECT_TRUE([word.url.path
      isEqualToString:[ServerDirectory() stringByAppendingPathComponent:@"WordRegisterDialog.app"]]);
  EXPECT_TRUE([word.environment isEqualToDictionary:selection]);

  const MacToolLaunch dictionary = MacToolLaunchFor("dictionary_tool", nil);
  EXPECT_TRUE([dictionary.url.lastPathComponent isEqualToString:@"DictionaryTool.app"]);
  EXPECT_EQ(dictionary.environment.count, 0u);
}

TEST(MacProcessTest, AnotherModeOpensTheToolWithOnlyItsMode) {
  const MacToolLaunch other = MacToolLaunchFor("some_mode", @{@"TITIQ_TEST_SELECTION" : @"value"});
  EXPECT_TRUE([other.url.lastPathComponent isEqualToString:@kProductPrefix "Tool.app"]);
  EXPECT_TRUE([other.environment isEqualToDictionary:@{@"FLAGS_mode" : @"some_mode"}]);
}

// FakeMacLauncher records the request and opens nothing, whatever is
// installed. True means the request was made; whether the launch succeeds is
// known only later, inside the launcher.
TEST(MacProcessTest, ATitiqToolIsRequestedWithItsEnvironmentFromItsOwnBundle) {
  FakeMacLauncher launch;
  NSDictionary *selection = @{@"TITIQ_TEST_SELECTION" : @"value"};
  EXPECT_TRUE(LaunchWordRegisterDialog(selection));
  EXPECT_EQ(launch.applications, 1);
  EXPECT_TRUE([launch.url.lastPathComponent isEqualToString:@"WordRegisterDialog.app"]);
  EXPECT_TRUE([launch.configuration.environment isEqualToDictionary:selection]);
  EXPECT_FALSE(launch.configuration.allowsRunningApplicationSubstitution);
  EXPECT_TRUE(launch.configuration.activates);
  EXPECT_FALSE(launch.configuration.createsNewApplicationInstance);
}

TEST(MacProcessTest, AnotherApplicationMayBeSubstitutedAndAnEmptyPathIsRefused) {
  FakeMacLauncher launch;
  EXPECT_TRUE(MacProcess::OpenApplication("/nonexistent-titiq-test/Other.app"));
  EXPECT_EQ(launch.applications, 1);
  EXPECT_TRUE([launch.url.path isEqualToString:@"/nonexistent-titiq-test/Other.app"]);
  EXPECT_EQ(launch.configuration.environment.count, 0u);
  EXPECT_TRUE(launch.configuration.allowsRunningApplicationSubstitution);
  EXPECT_FALSE(MacProcess::OpenApplication(""));
  EXPECT_EQ(launch.applications, 1);
}

TEST(MacProcessTest, LinksGoThroughTheLauncher) {
  FakeMacLauncher launch;
  EXPECT_TRUE(MacProcess::OpenURL([NSURL URLWithString:@"https://example.invalid/"]));
  EXPECT_TRUE(MacProcess::OpenBrowserForMac("https://example.invalid/page"));
  EXPECT_EQ(launch.urls, 2);
  EXPECT_TRUE([launch.url.absoluteString isEqualToString:@"https://example.invalid/page"]);
  launch.open_url_result = false;
  EXPECT_FALSE(MacProcess::OpenURL(launch.url));
  EXPECT_FALSE(MacProcess::OpenURL(nil));
  EXPECT_EQ(launch.urls, 3);
}

// #282: a process that did not enable launching opens nothing, whatever it
// asks for, and every request is counted.
TEST(MacProcessTest, NothingOpensUntilTheProcessEnablesIt) {
  const int before = RefusedMacLaunches();
  EXPECT_FALSE(LaunchWordRegisterDialog(@{@"TITIQ_TEST_SELECTION" : @"value"}));
  EXPECT_FALSE(MacProcess::LaunchMozcTool("config_dialog"));
  EXPECT_FALSE(MacProcess::OpenApplication("/nonexistent-titiq-test/Other.app"));
  EXPECT_FALSE(MacProcess::OpenURL([NSURL URLWithString:@"https://example.invalid/"]));
  EXPECT_FALSE(MacProcess::OpenBrowserForMac("https://example.invalid/"));
  EXPECT_EQ(RefusedMacLaunches(), before + 5);
  // Only the kind is kept, never the rest of the URL.
  EXPECT_EQ(LastRefusedMacLaunch(), "url https");
  EXPECT_FALSE(MacProcess::OpenApplication("/nonexistent-titiq-test/Other.app"));
  EXPECT_EQ(LastRefusedMacLaunch(), "application");
  EXPECT_FALSE(MacProcess::LaunchMozcTool("config_dialog"));
  EXPECT_EQ(LastRefusedMacLaunch(), "application ConfigDialog.app");
}

TEST(MacProcessTest, AnInnerFakeGivesTheOuterOneBack) {
  FakeMacLauncher outer;
  {
    FakeMacLauncher inner;
    EXPECT_TRUE(MacProcess::OpenURL([NSURL URLWithString:@"https://example.invalid/"]));
    EXPECT_EQ(inner.urls, 1);
  }
  EXPECT_TRUE(MacProcess::OpenURL([NSURL URLWithString:@"https://example.invalid/"]));
  EXPECT_EQ(outer.urls, 1);
}

}  // namespace
}  // namespace mozc
