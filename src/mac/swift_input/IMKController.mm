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

#if TITIQ_SWIFT_TRACE
#import "mac/swift_input/Trace.h"
#endif

@interface MozcImkInputController () <TitiqRendererSink>
@end

@implementation MozcImkInputController {
  TitiqInputDriver *driver_;
  uint64_t activation_;
}

+ (void)setGlobalRendererReceiver:(RendererReceiver *)receiver {
  [TitiqRendererBridge setReceiver:receiver];
}

- (id)initWithServer:(IMKServer *)server delegate:(id)delegate client:(id)inputClient {
  self = [super initWithServer:server delegate:delegate client:inputClient];
  if (!self) return nil;
  TitiqConfigureMarkStyles(self);
  driver_ = [[TitiqInputDriver alloc] init];
  [[NSBundle mainBundle] loadNibNamed:@"Config" owner:self topLevelObjects:nil];
  return self;
}

- (NSMenu *)menu {
  return menu_;
}

- (id)menuClient {
  const uint64_t activation = activation_;
  id client = [self client];
  if (activation != activation_ || ![TitiqRendererBridge ownsClient:client sink:self]) return nil;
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
  id client = [self menuClient];
  if (client) {
    [driver_ registerWord:client];
  } else {
    [TitiqToolActions launch:mozc::commands::Output::WORD_REGISTER_DIALOG selection:nil];
  }
}

- (IBAction)aboutDialogClicked:(id)sender {
  mozc::MacProcess::LaunchMozcTool("about_dialog");
}

- (void)activateServer:(id)sender {
#if TITIQ_SWIFT_TRACE
  TitiqTrace(@"t221-v2 activation entered");
#endif
  if (!sender) {
#if TITIQ_SWIFT_TRACE
    TitiqTrace(@"t221-v2 activation imk-rejected");
#endif
    return;
  }
  // IMK can still report the old client until super has completed. A nested
  // activation of the same client must win as well.
  const uint64_t activation = ++activation_;
  [TitiqRendererBridge activateSink:self client:sender];
  [super activateServer:sender];
  if (activation != activation_ || ![self ownsInput:sender]) {
#if TITIQ_SWIFT_TRACE
    TitiqTrace(@"t221-v2 activation imk-rejected");
#endif
    return;
  }
#if TITIQ_SWIFT_TRACE
  TitiqTrace(@"t221-v2 activation imk-accepted");
#endif
  [driver_ activate:sender];
}

- (void)deactivateServer:(id)sender {
  if (!sender || sender != [self client]) return;
#if TITIQ_SWIFT_TRACE
  TitiqTrace(@"t221-v2 activation deactivating");
#endif
  const uint64_t activation = ++activation_;
  [TitiqRendererBridge deactivateSink:self client:sender];
  [driver_ deactivate:sender];
  if (activation == activation_ && sender == [self client]) [super deactivateServer:sender];
}

- (BOOL)ownsInput:(id)sender {
  return sender && sender == [self client] && [TitiqRendererBridge ownsClient:sender sink:self];
}

- (void)setValue:(id)value forTag:(long)tag client:(id)sender {
  if (![self ownsInput:sender]) return;
  const uint64_t activation = activation_;
  NSNumber *mode = [TitiqRendererBridge modeForIdentifier:value];
  if (mode) [driver_ mode:mode.intValue client:sender];
  if (activation == activation_ && [self ownsInput:sender]) {
    [super setValue:value forTag:tag client:sender];
  }
}

- (NSUInteger)recognizedEvents:(id)sender {
  return NSEventMaskKeyDown | NSEventMaskFlagsChanged | NSEventMaskLeftMouseDown;
}

- (BOOL)handleEvent:(NSEvent *)event client:(id)sender {
  const BOOL owned = [self ownsInput:sender];
  if (![event isKindOfClass:[NSEvent class]]) return NO;
#if TITIQ_SWIFT_TRACE
  if (event.type == NSEventTypeKeyDown) {
    TitiqTrace(owned ? @"t221-v2 input received" : @"t221-v2 input imk-rejected");
  }
#endif
  if (!owned) return NO;
  return [driver_ handle:event client:sender];
}

- (void)commitComposition:(id)sender {
  // A commit can arrive after deactivation. The driver verifies the mark.
  if (sender && sender == [self client]) [driver_ commit:sender];
}

- (void)receiveList:(uint64_t)list action:(TitiqRowAction)action category:(int32_t)category
         identifier:(int32_t)identifier value:(NSString *)value client:(id)client {
  if (![self ownsInput:client]) return;
  [driver_ candidate:list kind:static_cast<int32_t>(action) category:category
          identifier:identifier value:value client:client];
}

- (void)receiveToolResult:(TitiqKeyReply *)reply client:(id)client {
  if (![TitiqRendererBridge ownsClient:client sink:self]) return;
  [driver_ outputResult:reply client:client];
}

@end

@implementation GoogleJapaneseInputController
@end
