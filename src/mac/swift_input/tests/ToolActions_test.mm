// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import <AppKit/AppKit.h>
#import <objc/runtime.h>

#include <string>

#import "mac/renderer_receiver.h"
#import "mac/swift_input/BridgeTypes.h"
#import "mac/swift_input/IMKController.h"
#import "mac/swift_input/ToolActions.h"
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
  TitiqRendererBridge *presenter = [[TitiqRendererBridge alloc] init];
  ToolSink *sink = [[ToolSink alloc] init];
  NSObject *client = [[NSObject alloc] init];
  [TitiqRendererBridge activateSink:sink client:client];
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
  [TitiqRendererBridge deactivateSink:sink client:client];
  deliver();
  EXPECT_EQ(sink.count, 2);
  EXPECT_TRUE(receiver.currentController == nil);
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
- (NSRunningApplication *)launchApplicationAtURL:(NSURL *)url options:(NSWorkspaceLaunchOptions)options
                                   configuration:(NSDictionary *)configuration error:(NSError **)error {
  self.application = url.lastPathComponent;
  self.environment = configuration[NSWorkspaceLaunchConfigurationEnvironment];
  self.launches++;
  return nil;  // Include a failed launch followed by an empty selection.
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
    EXPECT_FALSE([TitiqToolActions launch:Output::WORD_REGISTER_DIALOG selection:@"　単\r語\n例 "]);
    EXPECT_TRUE([workspace.application isEqualToString:@"WordRegisterDialog.app"]);
    EXPECT_TRUE([workspace.environment[@"TITIQ_REGISTER_WORD"] isEqualToString:@"単語例"]);
    EXPECT_FALSE([TitiqToolActions launch:Output::WORD_REGISTER_DIALOG selection:nil]);
    EXPECT_TRUE([workspace.environment[@"TITIQ_REGISTER_WORD"] isEqualToString:@""]);
    EXPECT_FALSE([TitiqToolActions launch:Output::CONFIG_DIALOG selection:@"語"]);
    EXPECT_TRUE([workspace.application isEqualToString:@"ConfigDialog.app"]);
    EXPECT_EQ(workspace.environment.count, 0);
    EXPECT_FALSE([TitiqToolActions launch:Output::DICTIONARY_TOOL selection:nil]);
    EXPECT_TRUE([workspace.application isEqualToString:@"DictionaryTool.app"]);
    EXPECT_FALSE([TitiqToolActions launch:Output::NO_TOOL selection:nil]);
    EXPECT_EQ(workspace.launches, 4);
  } @finally {
    method_setImplementation(method, original);
    imp_removeBlock(stub);
  }
}
