// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import <AppKit/AppKit.h>
#import <objc/runtime.h>

#include <string>

#import "mac/renderer_receiver.h"
#import "mac/swift_input/BridgeTypes.h"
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
- (void)receiveList:(uint64_t)list action:(TitiqRowAction)action category:(int32_t)category
         identifier:(int32_t)identifier value:(NSString *)value client:(id)client {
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
  EXPECT_TRUE(sink.last.launchToolMode == nil);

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
@property(nonatomic, copy) void (^onOverride)(void);
@end
@implementation LayoutField
- (void)overrideKeyboardWithKeyboardNamed:(NSString *)name {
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
  EXPECT_FALSE([d.a.renderer bind:field japaneseLayout:YES]);
  EXPECT_FALSE([d.a.renderer hide:1 edit:nil client:field]);
  EXPECT_TRUE([d.b claims:d.fieldB]);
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

@interface ToolWorkspace : NSObject
@property(nonatomic, copy) NSString *application;
@property(nonatomic, copy) NSDictionary *environment;
@property(nonatomic) int opens;
@property(nonatomic) int launches;
@end

@implementation ToolWorkspace
- (BOOL)openURL:(NSURL *)url {
  self.opens++;
  return YES;
}
- (void)openApplicationAtURL:(NSURL *)url
               configuration:(NSWorkspaceOpenConfiguration *)configuration
           completionHandler:(void (^)(NSRunningApplication *, NSError *))completion {
  self.application = url.lastPathComponent;
  self.environment = configuration.environment;
  self.launches++;
  // Include a failed launch followed by an empty selection.
  if (completion) completion(nil, [NSError errorWithDomain:NSCocoaErrorDomain code:4 userInfo:nil]);
}
@end

// mozc_imk_input_controller_test.mm: OpenLink and WordRegisterScopesTheSelectionToOneLaunch.
// Replace the workspace in this test process before any action can launch a tool.
TEST(SwiftToolActions, LaunchesUseTheCorrectAppAndOnlyTheCurrentSelection) {
  ToolWorkspace *workspace = [[ToolWorkspace alloc] init];
  Method method = class_getClassMethod(NSWorkspace.class, @selector(sharedWorkspace));
  ASSERT_TRUE(method != nullptr);
  IMP stub = imp_implementationWithBlock(^id(id) { return workspace; });
  IMP original = method_setImplementation(method, stub);
  @try {
    ASSERT_TRUE((id)NSWorkspace.sharedWorkspace == workspace);
    NSString *address = @"https://example.invalid/";
    EXPECT_TRUE([TitiqToolActions open:address from:@"test.client"]);
    EXPECT_FALSE([TitiqToolActions open:address from:@"com.apple.securityagent"]);
    EXPECT_FALSE([TitiqToolActions open:address from:nil]);
    EXPECT_EQ(workspace.opens, 1);
    EXPECT_TRUE([TitiqToolActions launch:Output::WORD_REGISTER_DIALOG selection:@"　単\r語\n例 "]);
    EXPECT_TRUE([workspace.application isEqualToString:@"WordRegisterDialog.app"]);
    EXPECT_TRUE([workspace.environment[@"TITIQ_REGISTER_WORD"] isEqualToString:@"単語例"]);
    EXPECT_TRUE([TitiqToolActions launch:Output::WORD_REGISTER_DIALOG selection:nil]);
    EXPECT_TRUE([workspace.environment[@"TITIQ_REGISTER_WORD"] isEqualToString:@""]);
    EXPECT_TRUE([TitiqToolActions launch:Output::CONFIG_DIALOG selection:@"語"]);
    EXPECT_TRUE([workspace.application isEqualToString:@"ConfigDialog.app"]);
    EXPECT_EQ(workspace.environment.count, 0);
    EXPECT_TRUE([TitiqToolActions launch:Output::DICTIONARY_TOOL selection:nil]);
    EXPECT_TRUE([workspace.application isEqualToString:@"DictionaryTool.app"]);
    EXPECT_FALSE([TitiqToolActions launch:Output::NO_TOOL selection:nil]);
    EXPECT_EQ(workspace.launches, 4);
  } @finally {
    method_setImplementation(method, original);
    imp_removeBlock(stub);
  }
}
