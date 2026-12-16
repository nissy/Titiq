// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <AppKit/AppKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <InputMethodKit/InputMethodKit.h>

#include <atomic>
#include <cstdio>
#include <cstring>
#include <sysexits.h>

#define TITIQ_QUOTE_IMPL(value) #value
#define TITIQ_QUOTE(value) TITIQ_QUOTE_IMPL(value)

namespace {
constexpr unsigned kConstructed = 1, kInitMatches = 2, kActivated = 4,
                   kSenderMatches = 8, kServerMatches = 16, kLocalField = 32,
                   kDeactivated = 64, kClosed = 128, kMismatch = 256;
std::atomic_flag first_controller = ATOMIC_FLAG_INIT;
std::atomic<unsigned> facts{0};
__weak IMKServer* own_server;
}  // namespace

// Installed only on the explicit probe server. No Swift controller or
// edit endpoint; SDK composition and selector-dispatch defaults are disabled.
@interface TQCocoaBindingObserver : IMKInputController
@end

@implementation TQCocoaBindingObserver {
  __weak id _constructorClient;
  BOOL _record;
}
- (instancetype)initWithServer:(IMKServer*)server delegate:(id)delegate client:(id)client {
  self = [super initWithServer:server delegate:nil client:client];
  if (self && !first_controller.test_and_set()) {
    _record = YES;
    _constructorClient = client;
    facts.fetch_or(kConstructed | (client && [self client] == client ? kInitMatches : kMismatch));
  }
  return self;
}

- (void)activateServer:(id)sender {
  if (!_record) return;
  const id bound = _constructorClient;
  IMKServer* server = own_server;
  const bool sameSender = bound && sender == bound && [self client] == bound;
  const bool sameServer = server && [self server] == server;
  // This is only a local observation, not a way to resolve a remote proxy.
  const bool main = NSThread.isMainThread;
  id local = main ? NSTextInputContext.currentInputContext.client : nil;
  const bool localField = local && local == sender && local == NSApp.keyWindow.firstResponder &&
                          [local isKindOfClass:NSTextView.class];
  facts.fetch_or(kActivated | (sameSender ? kSenderMatches : kMismatch) |
                 (sameServer ? kServerMatches : kMismatch) | (localField ? kLocalField : 0));
}

- (void)deactivateServer:(id)sender {
  if (!_record) return;
  const id bound = _constructorClient;
  facts.fetch_or(kDeactivated | (bound && sender == bound ? 0 : kMismatch));
}
- (void)inputControllerWillClose {
  if (_record) facts.fetch_or(kClosed);
}

- (NSUInteger)recognizedEvents:(id)sender { return 0; }
- (BOOL)handleEvent:(NSEvent*)event client:(id)sender { return NO; }
- (BOOL)inputText:(NSString*)text client:(id)sender { return NO; }
- (BOOL)inputText:(NSString*)text key:(NSInteger)key modifiers:(NSUInteger)flags client:(id)sender { return NO; }
- (BOOL)didCommandBySelector:(SEL)action client:(id)sender { return NO; }
- (void)doCommandBySelector:(SEL)action commandDictionary:(NSDictionary*)parameters {}
- (void)showPreferences:(id)sender {}
- (NSMenu*)menu { return nil; }
- (NSDictionary*)modes:(id)sender { return nil; }
- (id)valueForTag:(long)tag client:(id)sender { return nil; }
- (void)setValue:(id)value forTag:(long)tag client:(id)sender {}
- (void)setDelegate:(id)delegate {}
- (id)delegate { return nil; }
- (id)composedString:(id)sender { return nil; }
- (NSAttributedString*)originalString:(id)sender { return nil; }
- (NSRange)selectionRange { return NSMakeRange(NSNotFound, NSNotFound); }
- (NSRange)replacementRange { return NSMakeRange(NSNotFound, NSNotFound); }
- (void)commitComposition:(id)sender {}
- (void)updateComposition {}
- (void)cancelComposition {}
- (NSMutableDictionary*)compositionAttributesAtRange:(NSRange)range { return nil; }
- (NSDictionary*)markForStyle:(NSInteger)style atRange:(NSRange)range { return nil; }
- (NSArray*)candidates:(id)sender { return nil; }
- (void)candidateSelectionChanged:(NSAttributedString*)candidate {}
- (void)candidateSelected:(NSAttributedString*)candidate {}
- (void)annotationSelected:(NSAttributedString*)annotation forCandidate:(NSAttributedString*)candidate {}
- (void)hidePalettes {}
- (BOOL)mouseDownOnCharacterIndex:(NSUInteger)index coordinate:(NSPoint)point
                    withModifier:(NSUInteger)flags continueTracking:(BOOL*)track client:(id)sender { return NO; }
- (BOOL)mouseUpOnCharacterIndex:(NSUInteger)index coordinate:(NSPoint)point
                  withModifier:(NSUInteger)flags client:(id)sender { return NO; }
- (BOOL)mouseMovedOnCharacterIndex:(NSUInteger)index coordinate:(NSPoint)point
                     withModifier:(NSUInteger)flags client:(id)sender { return NO; }
@end

int main(int argc, char** argv) {
  @autoreleasepool {
    if (argc != 2 || std::strcmp(argv[1], "--probe-imk-callbacks") != 0 || !NSThread.isMainThread) {
      return EX_UNAVAILABLE;
    }
    NSBundle* bundle = NSBundle.mainBundle;
    NSString* name = [bundle objectForInfoDictionaryKey:@"InputMethodConnectionName"];
    NSString* expectedID = [NSString stringWithUTF8String:TITIQ_QUOTE(TITIQ_COCOA_BINDING_BUNDLE_ID)];
    if (!expectedID || ![bundle.bundleIdentifier isEqualToString:expectedID] ||
        ![name isKindOfClass:NSString.class] || ![name isEqualToString:@"TitiqSwiftCandidate_1_Connection"]) {
      return EX_UNAVAILABLE;
    }
    NSApplication* app = NSApplication.sharedApplication;
    if (!app || app.active || app.activationPolicy != NSApplicationActivationPolicyProhibited) {
      return EX_UNAVAILABLE;
    }
    __attribute__((objc_precise_lifetime)) IMKServer* server =
        [[IMKServer alloc] initWithName:name controllerClass:TQCocoaBindingObserver.class delegateClass:Nil];
    if (!server) return EX_UNAVAILABLE;
    own_server = server;
    // The harness, if separately approved, still needs its own hard timeout.
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 15, false);
    const auto seen = facts.load();
    std::printf("{\"constructed\":%d,\"constructor_matches\":%d,\"activated\":%d,"
                "\"sender_matches\":%d,\"server_matches\":%d,\"local_field_matches\":%d,"
                "\"deactivated\":%d,\"closed\":%d,\"mismatch\":%d,\"owned_field_proven\":0}\n",
                !!(seen & kConstructed), !!(seen & kInitMatches), !!(seen & kActivated),
                !!(seen & kSenderMatches), !!(seen & kServerMatches), !!(seen & kLocalField),
                !!(seen & kDeactivated), !!(seen & kClosed), !!(seen & kMismatch));
    // This process did not provision an owned editor. Even a local responder
    // observation is not a grant to connect an endpoint or allow editing.
    return EX_UNAVAILABLE;
  }
}
