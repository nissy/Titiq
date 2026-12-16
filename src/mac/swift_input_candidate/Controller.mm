// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "mac/swift_input_candidate/ControllerSDKInternal.h"

namespace {
using mozc::mac_candidate::sdk_internal::InputCallbacks;

// Keep the port out of the SDK's Objective-C selector surface.
struct SDKBinding {
  id port = nil;
  const InputCallbacks* callbacks = nullptr;
};
}  // namespace

@implementation TQSwiftInputController {
 @package
  SDKBinding _binding;
}

- (instancetype)initWithServer:(IMKServer*)server delegate:(id)delegate client:(id)client {
  if (!server) return nil;
  self = [super initWithServer:server delegate:delegate client:client];
  // A normal SDK initializer never creates or discovers an editing port.
  return self;
}

- (void)activateServer:(id)sender {
  __attribute__((objc_precise_lifetime)) id port = _binding.port;
  if (port) _binding.callbacks->activate(port, sender);
}

- (void)deactivateServer:(id)sender {
  __attribute__((objc_precise_lifetime)) id port = _binding.port;
  if (port) _binding.callbacks->deactivate(port, sender);
}

- (NSUInteger)recognizedEvents:(id)sender {
  __attribute__((objc_precise_lifetime)) id port = _binding.port;
  return port ? _binding.callbacks->recognized_events(port) : 0;
}

// Only trialOffer, after Swift's authorization, may write the document.
// Native composition callbacks and selector commands remain unsupported until
// they are routed through Swift. Ordinary key handling follows handleEvent.
- (void)updateComposition {}
- (void)cancelComposition {}
- (void)commitComposition:(id)sender {}
- (void)doCommandBySelector:(SEL)action commandDictionary:(NSDictionary*)parameters {}

- (BOOL)handleEvent:(NSEvent*)event client:(id)sender {
  __attribute__((objc_precise_lifetime)) id port = _binding.port;
  return port ? _binding.callbacks->handle_event(port, event, sender) : NO;
}

- (void)setValue:(id)value forTag:(long)tag client:(id)sender {
  __attribute__((objc_precise_lifetime)) id port = _binding.port;
  if (port) _binding.callbacks->set_mode(port, value, sender);
}

@end

namespace mozc::mac_candidate::sdk_internal {

TQSwiftInputController* MakeBoundController(id port, const InputCallbacks& callbacks) {
  if (!port) return nil;
  TQSwiftInputController* controller = [TQSwiftInputController new];
  if (controller) {
    controller->_binding.callbacks = &callbacks;
    controller->_binding.port = port;
  }
  return controller;
}

void SelectBoundFixtureCandidate(TQSwiftInputController* controller, int32_t row,
                                 uint64_t ticket, id sender) {
  __attribute__((objc_precise_lifetime)) id port = controller ? controller->_binding.port : nil;
  if (port) controller->_binding.callbacks->select_fixture_candidate(port, row, ticket, sender);
}

}  // namespace mozc::mac_candidate::sdk_internal
