// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/IMKController.h"

#import <AppKit/AppKit.h>

#include "base/mac/mac_process.h"
#import "mac/swift_input/BridgeTypes.h"
#import "mac/swift_input/HostCalls.h"
#import "mac/swift_input/ToolActions.h"
#import "mac/swift_input/input_driver-Swift.h"
#include "protocol/commands.pb.h"
#ifdef TITIQ_VERIFY_INSTANCE
#include "renderer/renderer_interface.h"
#endif

#if TITIQ_SWIFT_TRACE
#import "mac/swift_input/Trace.h"
#endif

@interface MozcImkInputController () <TitiqRendererSink>
@end

@implementation MozcImkInputController {
  TitiqInputDriver *driver_;
#ifdef TITIQ_VERIFY_INSTANCE
  __weak id editor_;
#endif
}

+ (void)setGlobalRendererReceiver:(RendererReceiver *)receiver {
  [TitiqRendererBridge setReceiver:receiver];
}

- (id)initWithServer:(IMKServer *)server delegate:(id)delegate client:(id)inputClient {
#ifdef TITIQ_VERIFY_INSTANCE
  // LiveEditor has no IMK server. Only the client lookup is local.
  self = [super init];
  if (self) editor_ = inputClient;
#else
  self = [super initWithServer:server delegate:delegate client:inputClient];
#endif
  if (!self) return nil;
  [TitiqInputDriver configureMarkStyles:self];
  driver_ = [[TitiqInputDriver alloc] initWithSink:self];
  [[NSBundle mainBundle] loadNibNamed:@"Config" owner:self topLevelObjects:nil];
  return self;
}

#ifdef TITIQ_VERIFY_INSTANCE
- (id)client { return editor_; }
- (void)setRenderer:(std::unique_ptr<mozc::renderer::RendererInterface>)renderer {
  [driver_.renderer setRenderer:std::move(renderer)];
}
- (void)handleConfig { [driver_ refreshEditorSettings]; }
- (BOOL)hasDelayedSessionCommandForTest { return driver_.hasDelayedSessionCommandForTest; }
- (NSInteger)verifiedKeyCount { return driver_.verifiedKeyCount; }
#endif

- (NSMenu *)menu {
  return menu_;
}

- (id)menuClient {
  const uint64_t serial = driver_.switching;
  id client = [self client];
  if (serial != driver_.switching || !client || ![driver_ claims:client]) return nil;
  return client;
}

- (IBAction)reconversionClicked:(id)sender {
  id client = [self menuClient];
  if (client) [driver_ reedit:client];
}

- (IBAction)configClicked:(id)sender {
  [TitiqToolActions launch:mozc::commands::Output::CONFIG_DIALOG selection:nil];
}

- (IBAction)dictionaryToolClicked:(id)sender {
  [TitiqToolActions launch:mozc::commands::Output::DICTIONARY_TOOL selection:nil];
}

- (IBAction)registerWordClicked:(id)sender {
  // The driver opens the word register even without a field to read (#269).
  [driver_ registerWord:[self menuClient]];
}

- (IBAction)aboutDialogClicked:(id)sender {
  mozc::MacProcess::LaunchMozcTool("about_dialog");
}

- (void)activateServer:(id)sender {
#if TITIQ_SWIFT_TRACE
  TitiqTrace(@"imk.activateServer");
#endif
  if (!sender) return;
  // IMK can still report the old client until super has completed. A nested
  // activation of the same client must win as well.
  const uint64_t serial = [driver_ beginActivation:sender];
#ifndef TITIQ_VERIFY_INSTANCE
  // IMK dereferences its server here. LiveEditor has only a local field.
  [super activateServer:sender];
#endif
  if (serial != driver_.switching || ![self ownsInput:sender]) return;
  [driver_ activate:sender];
}

- (void)deactivateServer:(id)sender {
#if TITIQ_SWIFT_TRACE
  TitiqTrace(@"imk.deactivateServer");
#endif
  if (!sender || sender != [self client]) return;
  const uint64_t serial = [driver_ beginDeactivation:sender];
  if (serial != driver_.switching) return;
  [driver_ deactivate:sender];
#ifndef TITIQ_VERIFY_INSTANCE
  if (serial == driver_.switching && sender == [self client]) [super deactivateServer:sender];
#endif
}

- (BOOL)ownsInput:(id)sender {
  return sender && sender == [self client] && [driver_ claims:sender];
}

- (void)setValue:(id)value forTag:(long)tag client:(id)sender {
#if TITIQ_SWIFT_TRACE
  TitiqTrace(@"imk.setValue");
#endif
  if (![self ownsInput:sender]) return;
  [[maybe_unused]] const uint64_t serial = driver_.switching;
  NSNumber *mode = [TitiqRendererBridge modeForIdentifier:value];
  if (mode) [driver_ mode:mode.intValue client:sender];
#ifndef TITIQ_VERIFY_INSTANCE
  if (serial == driver_.switching && [self ownsInput:sender]) {
    [super setValue:value forTag:tag client:sender];
  }
#endif
}

- (NSUInteger)recognizedEvents:(id)sender {
  return NSEventMaskKeyDown | NSEventMaskFlagsChanged | NSEventMaskLeftMouseDown;
}

- (BOOL)handleEvent:(NSEvent *)event client:(id)sender {
#if TITIQ_SWIFT_TRACE
  TitiqTrace(@"imk.handleEvent");
#endif
  if (![self ownsInput:sender] || ![event isKindOfClass:[NSEvent class]]) return NO;
  return [driver_ handle:event client:sender];
}

- (void)commitComposition:(id)sender {
#if TITIQ_SWIFT_TRACE
  TitiqTrace(@"imk.commitComposition");
#endif
  // A commit can arrive after deactivation. The driver verifies the mark.
  if (sender && sender == [self client]) [driver_ commit:sender];
}

- (void)receiveList:(uint64_t)list action:(TitiqRowAction)action category:(int32_t)category
         identifier:(int32_t)identifier value:(NSString *)value client:(id)client {
#if TITIQ_SWIFT_TRACE
  TitiqTrace(@"imk.receiveList");
#endif
  if (![self ownsInput:client]) return;
  [driver_ candidate:list kind:static_cast<int32_t>(action) category:category
          identifier:identifier value:value client:client];
}

- (void)receiveToolResult:(TitiqKeyReply *)reply client:(id)client {
#if TITIQ_SWIFT_TRACE
  TitiqTrace(@"imk.receiveToolResult");
#endif
  if (!client || ![driver_ claims:client]) return;
  [driver_ outputResult:reply client:client];
}

@end

@implementation GoogleJapaneseInputController
@end
