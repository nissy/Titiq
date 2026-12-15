// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <InputMethodKit/InputMethodKit.h>

#import "mac/KeyCodeMap.h"
#import "mac/lifecycle_trial/WireFacts.h"

// Every SDK-created controller takes its own port but uses this one Swift
// owner. The SDK instance and client remain distinct identity facts.
static TQTrialLifecycle* SharedLifecycle() {
  static TQTrialLifecycle* lifecycle = [TQTrialLifecycle new];
  return lifecycle;
}

@interface TQSwiftInputController : IMKInputController
- (id<TQTrialPort>)admittedPort;
- (void)candidateRow:(int32_t)row ticket:(uint64_t)ticket client:(id)client;
@end

@implementation TQSwiftInputController {
  KeyCodeMap* _keyMap;
}

- (instancetype)initWithServer:(IMKServer*)server delegate:(id)delegate client:(id)client {
  if (!server) return nil;
  self = [super initWithServer:server delegate:delegate client:client];
  if (self) _keyMap = [KeyCodeMap new];
  return self;
}

- (id<TQTrialPort>)admittedPort {
  // Link-only candidate. A product root must explicitly inject a transport
  // already bound to an admitted peer. Do not discover, start or fall back.
  return nil;
}

- (void)activateServer:(id)sender {
  id<TQTrialPort> port = [self admittedPort];
  if (port && sender) [SharedLifecycle() activateHost:sender port:port];
}

- (void)deactivateServer:(id)sender {
  id<TQTrialPort> port = [self admittedPort];
  if (port && sender) [SharedLifecycle() deactivateHost:sender port:port];
}

- (NSUInteger)recognizedEvents:(id)sender {
  return NSEventMaskKeyDown;
}

- (BOOL)handleEvent:(NSEvent*)event client:(id)sender {
  id<TQTrialPort> port = [self admittedPort];
  if (!port || !sender) return NO;
  TQTrialKeyIntent intent = TQTrialKeyIntentOrdinary;
  TQKeyPacket* key = TrialKey(_keyMap, event, intent);
  return key && [SharedLifecycle() handleKey:key code:key->key.key_code()
                                     intent:intent host:sender port:port];
}

- (void)setValue:(id)value forTag:(long)tag client:(id)sender {
  id<TQTrialPort> port = [self admittedPort];
  if (port && sender && [value isKindOfClass:[NSString class]]) {
    [SharedLifecycle() inputSourceModeIdentifier:(NSString*)value host:sender port:port];
  }
}

- (void)candidateRow:(int32_t)row ticket:(uint64_t)ticket client:(id)client {
  id<TQTrialPort> port = [self admittedPort];
  if (port && client) [SharedLifecycle() candidate:row ticket:ticket host:client port:port];
}
@end
