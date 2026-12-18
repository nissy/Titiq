// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "base/mac/mac_process.h"

#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>

#include "base/const.h"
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

// Replaces the launch boundary of NSWorkspace for one test so that nothing
// opens, whatever is installed. The fake reports a failed launch.
// It completes synchronously, unlike NSWorkspace; the completion only logs.
SEL Launch() { return @selector(openApplicationAtURL:configuration:completionHandler:); }

class FakeLaunch {
 public:
  FakeLaunch() {
    method_ = class_getInstanceMethod(object_getClass(NSWorkspace.sharedWorkspace), Launch());
    original_ = method_getImplementation(method_);
    stub_ = imp_implementationWithBlock(
        ^(id, NSURL *url, NSWorkspaceOpenConfiguration *configuration,
          void (^completion)(NSRunningApplication *, NSError *)) {
          ++calls;
          url_ = url;
          configuration_ = [configuration copy];
          if (completion) completion(nil, [NSError errorWithDomain:NSCocoaErrorDomain code:4 userInfo:nil]);
        });
    method_setImplementation(method_, stub_);
  }
  FakeLaunch(const FakeLaunch &) = delete;
  FakeLaunch &operator=(const FakeLaunch &) = delete;
  ~FakeLaunch() {
    method_setImplementation(method_, original_);
    imp_removeBlock(stub_);
  }
  bool Installed() const { return [NSWorkspace.sharedWorkspace methodForSelector:Launch()] == stub_; }

  int calls = 0;
  NSURL *url_ = nil;
  NSWorkspaceOpenConfiguration *configuration_ = nil;

 private:
  Method method_;
  IMP original_;
  IMP stub_;
};

// The request is made and true is returned even when the launch fails later.
TEST(MacProcessTest, ATitiqToolIsRequestedWithItsEnvironmentFromItsOwnBundle) {
  FakeLaunch launch;
  ASSERT_TRUE(launch.Installed());
  NSDictionary *selection = @{@"TITIQ_TEST_SELECTION" : @"value"};
  EXPECT_TRUE(LaunchWordRegisterDialog(selection));
  EXPECT_EQ(launch.calls, 1);
  EXPECT_TRUE([launch.url_.lastPathComponent isEqualToString:@"WordRegisterDialog.app"]);
  EXPECT_TRUE([launch.configuration_.environment isEqualToDictionary:selection]);
  EXPECT_FALSE(launch.configuration_.allowsRunningApplicationSubstitution);
  EXPECT_TRUE(launch.configuration_.activates);
  EXPECT_FALSE(launch.configuration_.createsNewApplicationInstance);
}

TEST(MacProcessTest, AnotherApplicationMayBeSubstitutedAndAnEmptyPathIsRefused) {
  FakeLaunch launch;
  ASSERT_TRUE(launch.Installed());
  EXPECT_TRUE(MacProcess::OpenApplication("/nonexistent-titiq-test/Other.app"));
  EXPECT_EQ(launch.calls, 1);
  EXPECT_TRUE([launch.url_.path isEqualToString:@"/nonexistent-titiq-test/Other.app"]);
  EXPECT_EQ(launch.configuration_.environment.count, 0u);
  EXPECT_TRUE(launch.configuration_.allowsRunningApplicationSubstitution);
  EXPECT_FALSE(MacProcess::OpenApplication(""));
  EXPECT_EQ(launch.calls, 1);
}

}  // namespace
}  // namespace mozc
