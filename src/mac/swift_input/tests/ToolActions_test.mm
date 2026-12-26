// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import <AppKit/AppKit.h>
#import <objc/runtime.h>

#include <cstdlib>
#include <optional>
#include <string>

#include "base/mac/mac_process_testing.h"

#import "mac/renderer_receiver.h"
#import "mac/swift_input/BridgeTypes.h"
#import "mac/swift_input/HostCalls.h"
#import "mac/swift_input/IMKController.h"
#import "mac/swift_input/ToolActions.h"
#import "mac/swift_input/input_driver-Swift.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "testing/gunit.h"

using mozc::commands::Output;

@interface ToolSink : NSObject <TitiqRendererSink>
@property(nonatomic, strong) TitiqKeyReply *last;
@property(nonatomic, strong) id destination;
@property(nonatomic) int count;
@end

@implementation ToolSink
- (void)receiveCandidate:(TitiqCandidateAction *)action client:(id)client {
  ADD_FAILURE() << "A tool result was treated as a candidate click";
}
- (void)receiveToolResult:(TitiqKeyReply *)reply client:(id)client {
  self.destination = client;
  self.last = reply;
  self.count++;
}
@end

// This test executable uses no IMK process, renderer window, or IPC connection.
// In particular a utility's result is independent of the candidate list.
TEST(SwiftToolActions, OnlyTheActiveFieldCanReceiveResultsWithOrWithoutCandidates) {
  RendererReceiver *receiver = [[RendererReceiver alloc] init];
  [TitiqRendererBridge setReceiver:receiver];
  ToolSink *sink = [[ToolSink alloc] init];
  TitiqRendererBridge *presenter = [[TitiqRendererBridge alloc] initWithSink:sink];
  NSObject *client = [[NSObject alloc] init];
  // The input driver holds the field; here a flag stands for it.
  __block BOOL held = NO;
  __weak NSObject *weakClient = client;
  presenter.owner = ^BOOL(id value) { return held && value == weakClient; };
  EXPECT_FALSE([presenter bind:client japaneseLayout:NO]);
  held = YES;
  EXPECT_TRUE([presenter bind:client japaneseLayout:NO]);

  Output output;
  auto deliver = [&] {
    const std::string bytes = output.SerializeAsString();
    [receiver outputResult:[NSData dataWithBytes:bytes.data() length:bytes.size()]];
  };
  output.set_launch_tool_mode(Output::CONFIG_DIALOG);
  deliver();
  EXPECT_EQ(sink.count, 0);
  output.set_private_input(true);
  output.mutable_result()->set_type(mozc::commands::Result::STRING);
  output.mutable_result()->set_value("補");
  output.mutable_result()->set_undo_id(47);
  deliver();
  EXPECT_EQ(sink.count, 1);
  EXPECT_TRUE(sink.destination == client);
  EXPECT_TRUE([sink.last.result isEqualToString:@"補"]);
  EXPECT_TRUE(sink.last.privateInput.boolValue);
  EXPECT_EQ(sink.last.undoID.intValue, 47);
  EXPECT_TRUE(sink.last.launchTool == nil);

  mozc::commands::CandidateWindow before;
  [receiver bindCandidateWindow:&before];
  EXPECT_TRUE([presenter hide:1 edit:nil client:client]);
  mozc::commands::CandidateWindow after;
  [receiver bindCandidateWindow:&after];
  EXPECT_FALSE(after.mac_input_session_id().empty());
  EXPECT_NE(before.mac_input_session_id(), after.mac_input_session_id());
  deliver();
  EXPECT_EQ(sink.count, 2);
  held = NO;
  [presenter releaseClaim];
  deliver();
  EXPECT_EQ(sink.count, 2);
  EXPECT_TRUE(receiver.currentController == nil);
}

// #282 C6: the driver alone holds the field from the start of IMK's
// activation. The controller calls these in the order IMK does; the inner
// calls below stand for a nested IMK call made while super is running. No
// field is activated, so nothing connects to the server.
namespace {
struct Drivers {
  ToolSink *sinkA = [[ToolSink alloc] init];
  ToolSink *sinkB = [[ToolSink alloc] init];
  TitiqInputDriver *a = [[TitiqInputDriver alloc] initWithSink:sinkA];
  TitiqInputDriver *b = [[TitiqInputDriver alloc] initWithSink:sinkB];
  NSObject *fieldA = [[NSObject alloc] init];
  NSObject *fieldB = [[NSObject alloc] init];
};
}  // namespace

TEST(SwiftOwnership, AnotherFieldActivatedDuringSuperWins) {
  Drivers d;
  const uint64_t outer = [d.a beginActivation:d.fieldA];
  [d.b beginActivation:d.fieldB];
  // The outer activation of A must not go on to activate A.
  EXPECT_EQ(outer, d.a.switching);
  EXPECT_FALSE([d.a claims:d.fieldA]);
  EXPECT_TRUE([d.b claims:d.fieldB]);
}

TEST(SwiftOwnership, TheSameFieldActivatedAgainDuringSuperWinsOnce) {
  Drivers d;
  const uint64_t outer = [d.a beginActivation:d.fieldA];
  const uint64_t inner = [d.a beginActivation:d.fieldA];
  EXPECT_NE(outer, d.a.switching);
  EXPECT_EQ(inner, d.a.switching);
  EXPECT_TRUE([d.a claims:d.fieldA]);
}

TEST(SwiftOwnership, AThenBThenANestedRevivesOnlyTheInnermost) {
  Drivers d;
  const uint64_t first = [d.a beginActivation:d.fieldA];
  const uint64_t middle = [d.b beginActivation:d.fieldB];
  const uint64_t last = [d.a beginActivation:d.fieldA];
  EXPECT_NE(first, d.a.switching);
  EXPECT_EQ(middle, d.b.switching);
  EXPECT_FALSE([d.b claims:d.fieldB]);
  EXPECT_EQ(last, d.a.switching);
  EXPECT_TRUE([d.a claims:d.fieldA]);
}

TEST(SwiftOwnership, AnOldDeactivationKeepsTheNewField) {
  Drivers d;
  [d.a beginActivation:d.fieldA];
  [d.b beginActivation:d.fieldB];
  [d.a beginDeactivation:d.fieldA];
  EXPECT_TRUE([d.b claims:d.fieldB]);
  // Another field of the same driver is not this field either.
  [d.b beginDeactivation:d.fieldA];
  EXPECT_TRUE([d.b claims:d.fieldB]);
}

TEST(SwiftOwnership, ReactivationDuringDeactivationKeepsTheField) {
  Drivers d;
  [d.a beginActivation:d.fieldA];
  const uint64_t leaving = [d.a beginDeactivation:d.fieldA];
  EXPECT_FALSE([d.a claims:d.fieldA]);
  [d.a beginActivation:d.fieldA];
  // The outer deactivation must not reach super or end the new activation.
  EXPECT_NE(leaving, d.a.switching);
  EXPECT_TRUE([d.a claims:d.fieldA]);
}

TEST(SwiftOwnership, LeavingTheOldFieldDoesNotCancelTheNext) {
  Drivers d;
  [d.a beginActivation:d.fieldA];
  const uint64_t next = [d.a beginActivation:d.fieldB];
  // IMK still reports the old field while super runs and deactivates it.
  [d.a beginDeactivation:d.fieldA];
  EXPECT_EQ(next, d.a.switching);
  EXPECT_TRUE([d.a claims:d.fieldB]);
}

TEST(SwiftOwnership, TheHeldFieldIsNotKeptAlive) {
  Drivers d;
  __weak NSObject *probe = nil;
  @autoreleasepool {
    NSObject *field = [[NSObject alloc] init];
    probe = field;
    [d.a beginActivation:field];
    EXPECT_TRUE([d.a claims:field]);
  }
  EXPECT_TRUE(probe == nil);
}

// The previous holder's display is withdrawn when another driver takes the
// field and when its own field is left.
TEST(SwiftOwnership, TheOldHoldersDisplayIsWithdrawn) {
  RendererReceiver *receiver = [[RendererReceiver alloc] init];
  [TitiqRendererBridge setReceiver:receiver];
  Drivers d;
  [d.a beginActivation:d.fieldA];
  EXPECT_TRUE([d.a.renderer bind:d.fieldA japaneseLayout:NO]);
  EXPECT_TRUE(receiver.currentController == d.a.renderer);
  [d.b beginActivation:d.fieldB];
  EXPECT_TRUE(receiver.currentController == nil);
  EXPECT_FALSE([d.a.renderer hide:1 edit:nil client:d.fieldA]);

  EXPECT_TRUE([d.b.renderer bind:d.fieldB japaneseLayout:NO]);
  EXPECT_TRUE(receiver.currentController == d.b.renderer);
  [d.b beginDeactivation:d.fieldB];
  EXPECT_TRUE(receiver.currentController == nil);
}

@interface LayoutField : NSObject
@property(nonatomic, copy) NSString *bundleIdentifier;
@property(nonatomic, copy) NSString *layoutName;
@property(nonatomic) NSUInteger layoutCount;
@property(nonatomic, copy) void (^onOverride)(void);
@end
@implementation LayoutField
- (void)overrideKeyboardWithKeyboardNamed:(NSString *)name {
  self.layoutName = name;
  ++self.layoutCount;
  if (self.onOverride) self.onOverride();
}
@end

// Another field takes over while the keyboard layout of this one changes:
// this bind must not keep the display.
TEST(SwiftOwnership, ABindLosesToAFieldTakenDuringTheLayoutChange) {
  RendererReceiver *receiver = [[RendererReceiver alloc] init];
  [TitiqRendererBridge setReceiver:receiver];
  Drivers d;
  LayoutField *field = [[LayoutField alloc] init];
  [d.a beginActivation:field];
  TitiqInputDriver *other = d.b;
  NSObject *next = d.fieldB;
  field.onOverride = ^{ [other beginActivation:next]; };
  EXPECT_TRUE([d.a.renderer bind:field japaneseLayout:NO]);
  EXPECT_EQ(field.layoutCount, 0);
  EXPECT_FALSE([d.a.renderer bind:field japaneseLayout:YES]);
  EXPECT_EQ(field.layoutCount, 1);
  EXPECT_TRUE([field.layoutName isEqualToString:@"com.apple.keylayout.US"]);
  EXPECT_FALSE([d.a.renderer hide:1 edit:nil client:field]);
  EXPECT_TRUE([d.b claims:d.fieldB]);
}

// The controller must request clicks from IMK before the input tests
// for invalidating undo and preserving the underline can apply.
TEST(SwiftToolActions, ControllerRequestsLeftClicks) {
  GoogleJapaneseInputController *controller = [[GoogleJapaneseInputController alloc] init];
  EXPECT_NE([controller recognizedEvents:nil] & NSEventMaskLeftMouseDown, 0u);
}

// Match the selector names used by English.lproj and Japanese.lproj/Config.xib.
TEST(SwiftToolActions, MenuOutletsAndActions) {
  Class controller = [GoogleJapaneseInputController class];
  EXPECT_TRUE(class_getInstanceVariable(controller, "menu_") != nullptr);
  EXPECT_TRUE([controller instancesRespondToSelector:@selector(reconversionClicked:)]);
  EXPECT_TRUE([controller instancesRespondToSelector:@selector(configClicked:)]);
  EXPECT_TRUE([controller instancesRespondToSelector:@selector(dictionaryToolClicked:)]);
  EXPECT_TRUE([controller instancesRespondToSelector:@selector(registerWordClicked:)]);
  EXPECT_TRUE([controller instancesRespondToSelector:@selector(aboutDialogClicked:)]);
}

// From the tests of the old controller: OpenLink and WordRegisterScopesTheSelectionToOneLaunch.
TEST(SwiftToolActions, LaunchesUseTheCorrectAppAndOnlyTheCurrentSelection) {
  mozc::FakeMacLauncher launcher;
  NSString *address = @"https://example.invalid/";
  LayoutField *field = [[LayoutField alloc] init];
  field.bundleIdentifier = @"test.client";
  EXPECT_TRUE([TitiqToolActions open:address from:TitiqFieldBundle(field)]);
  field.bundleIdentifier = @"com.apple.securityagent";
  EXPECT_FALSE([TitiqToolActions open:address from:TitiqFieldBundle(field)]);
  EXPECT_FALSE([TitiqToolActions open:address from:TitiqFieldBundle([[NSObject alloc] init])]);
  EXPECT_EQ(launcher.urls, 1);
  EXPECT_TRUE([TitiqToolActions launch:TitiqToolWordRegister selection:@"　単\r語\n例 "]);
  EXPECT_TRUE([launcher.url.lastPathComponent isEqualToString:@"WordRegisterDialog.app"]);
  EXPECT_TRUE([launcher.configuration.environment[@"TITIQ_REGISTER_WORD"] isEqualToString:@"単語例"]);
  EXPECT_FALSE(launcher.configuration.allowsRunningApplicationSubstitution);
  EXPECT_TRUE([TitiqToolActions launch:TitiqToolWordRegister selection:nil]);
  EXPECT_TRUE([launcher.configuration.environment[@"TITIQ_REGISTER_WORD"] isEqualToString:@""]);
  EXPECT_TRUE([TitiqToolActions launch:TitiqToolConfig selection:@"語"]);
  EXPECT_TRUE([launcher.url.lastPathComponent isEqualToString:@"ConfigDialog.app"]);
  EXPECT_EQ(launcher.configuration.environment.count, 0u);
  EXPECT_TRUE([TitiqToolActions launch:TitiqToolDictionary selection:nil]);
  EXPECT_TRUE([launcher.url.lastPathComponent isEqualToString:@"DictionaryTool.app"]);
  EXPECT_EQ(launcher.applications, 4);
}

// #226, old 3211. A registration selection belongs only to the launched
// application, including during launch. Never log the parent's value.
TEST(SwiftToolActions, RegistrationOnlySetsTheChildEnvironment) {
  constexpr const char *key = "TITIQ_REGISTER_WORD";
  const auto current = []() -> std::optional<std::string> {
    if (const char *value = std::getenv(key)) return value;
    return std::nullopt;
  };
  const auto saved = current();
  mozc::FakeMacLauncher launcher;
  @try {
    for (bool seeded : {true, false}) {
      SCOPED_TRACE(seeded);
      ASSERT_EQ(seeded ? setenv(key, "parent", 1) : unsetenv(key), 0);
      const auto parent = current();
      launcher.on_application = [&, parent] { EXPECT_TRUE(current() == parent); };
      for (int round = 0; round < 2; ++round) {
        for (NSString *word in @[ @"選択", @"" ]) {
          ASSERT_TRUE([TitiqToolActions launch:TitiqToolWordRegister selection:(word.length ? word : nil)]);
          EXPECT_TRUE(current() == parent);
          NSDictionary *environment = launcher.configuration.environment;
          EXPECT_EQ(environment.count, 1u);
          EXPECT_TRUE([environment[@"TITIQ_REGISTER_WORD"] isEqualToString:word]);
        }
        ASSERT_TRUE([TitiqToolActions launch:TitiqToolConfig selection:nil]);
        EXPECT_TRUE(current() == parent);
        EXPECT_EQ(launcher.configuration.environment.count, 0u);
      }
    }
    EXPECT_EQ(launcher.applications, 12);
  } @finally {
    EXPECT_EQ(saved ? setenv(key, saved->c_str(), 1) : unsetenv(key), 0);
  }
}
