// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <AppKit/AppKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <InputMethodKit/InputMethodKit.h>
#import <os/log.h>

#import "mac/swift_input_candidate/ControllerSDK.h"

#include <atomic>
#include <cstdio>
#include <cstring>
#include <sysexits.h>

#if !defined(TITIQ_COCOA_BINDING_BUNDLE_ID) || !defined(TITIQ_COCOA_BINDING_BUNDLE_NAME)
#error The callback probe must be built only for the distinct developer bundle.
#endif

#define TITIQ_QUOTE_IMPL(value) #value
#define TITIQ_QUOTE(value) TITIQ_QUOTE_IMPL(value)

namespace {
constexpr unsigned kConstructed = 1, kInitMatches = 2, kActivated = 4,
                   kSenderMatches = 8, kServerMatches = 16, kInitMain = 32,
                   kDeactivated = 64, kClosed = 128, kMismatch = 256,
                   kActivationMain = 512, kDeactivationMain = 1024,
                   kCloseMain = 2048, kDeactivationMatches = 4096;
std::atomic_flag first_controller = ATOMIC_FLAG_INIT;
std::atomic<unsigned> facts{0};
__weak IMKServer* own_server;

bool ExpectedSources(NSBundle* bundle, NSString* bundleID) {
  id component = [bundle objectForInfoDictionaryKey:@"ComponentInputModeDict"];
  if (![component isKindOfClass:NSDictionary.class]) return false;
  id modes = [component objectForKey:@"tsInputModeListKey"];
  if (![modes isKindOfClass:NSDictionary.class]) return false;
  NSDictionary<NSString*, NSString*>* suffixes = @{
    @"com.apple.inputmethod.Japanese": @".base",
    @"com.apple.inputmethod.Japanese.Katakana": @".Katakana",
    @"com.apple.inputmethod.Japanese.HalfWidthKana": @".HalfWidthKana",
    @"com.apple.inputmethod.Japanese.FullWidthRoman": @".FullWidthRoman",
    @"com.apple.inputmethod.Roman": @".Roman",
  };
  if ([modes count] != suffixes.count) return false;
  for (NSString* mode in suffixes) {
    id descriptor = [modes objectForKey:mode];
    if (![descriptor isKindOfClass:NSDictionary.class] ||
        ![[bundleID stringByAppendingString:suffixes[mode]]
            isEqual:[descriptor objectForKey:@"TISInputSourceID"]]) {
      return false;
    }
  }
  return true;
}

bool IsPerUserInstall(NSBundle* bundle, NSString* bundleName) {
  NSString* home = NSHomeDirectory();
  if (!home.length || !bundle.bundleURL.isFileURL || !bundle.executableURL.isFileURL) return false;
  NSString* root = [home stringByAppendingPathComponent:@"Library/Input Methods"];
  NSString* expected = [root stringByAppendingPathComponent:[bundleName stringByAppendingString:@".app"]];
  NSString* app = bundle.bundleURL.path;
  NSString* executable = bundle.executableURL.path;
  NSString* expectedExecutable = [[expected stringByAppendingPathComponent:@"Contents/MacOS"]
      stringByAppendingPathComponent:bundleName];
  return [expected isEqualToString:app] && [expected isEqualToString:app.stringByResolvingSymlinksInPath] &&
         [expectedExecutable isEqualToString:executable] &&
         [expectedExecutable isEqualToString:executable.stringByResolvingSymlinksInPath];
}
}  // namespace

// Only the developer probe server uses this subclass. Its real TQ initializer
// leaves the private binding absent, so it requests no edits or key events.
@interface TQCocoaBindingObserver : TQSwiftInputController
@end

@implementation TQCocoaBindingObserver {
  __weak id _constructorClient;
  __weak IMKServer* _constructorServer;
  BOOL _record;
}
- (instancetype)initWithServer:(IMKServer*)server delegate:(id)delegate client:(id)client {
  self = [super initWithServer:server delegate:nil client:client];
  if (self && !first_controller.test_and_set()) {
    _record = YES;
    _constructorClient = client;
    _constructorServer = server;
    const bool main = NSThread.isMainThread;
    const bool matches = main && client && [self client] == client &&
                         server && [self server] == server;
    facts.fetch_or(kConstructed | (main ? kInitMain : 0) |
                   (matches ? kInitMatches : kMismatch));
  }
  return self;
}

- (void)activateServer:(id)sender {
  if (!_record) return;
  const bool main = NSThread.isMainThread;
  const id bound = _constructorClient;
  IMKServer* server = own_server;
  const bool sameSender = main && bound && sender == bound && [self client] == bound;
  const bool sameServer = main && server && server == _constructorServer &&
                          [self server] == server;
  if (sameSender && sameServer) [super activateServer:sender];
  facts.fetch_or(kActivated | (main ? kActivationMain : 0) |
                 (sameSender ? kSenderMatches : kMismatch) |
                 (sameServer ? kServerMatches : kMismatch));
}

- (void)deactivateServer:(id)sender {
  if (!_record) return;
  const bool main = NSThread.isMainThread;
  const id bound = _constructorClient;
  IMKServer* server = own_server;
  const bool matches = main && bound && sender == bound && [self client] == bound &&
                       server && server == _constructorServer && [self server] == server;
  if (matches) [super deactivateServer:sender];
  facts.fetch_or(kDeactivated | (main ? kDeactivationMain : 0) |
                 (matches ? kDeactivationMatches : kMismatch));
}

- (void)inputControllerWillClose {
  if (_record) facts.fetch_or(kClosed | (NSThread.isMainThread ? kCloseMain : kMismatch));
}

- (BOOL)inputText:(NSString*)text client:(id)sender { return NO; }
- (BOOL)inputText:(NSString*)text key:(NSInteger)key modifiers:(NSUInteger)flags client:(id)sender { return NO; }
- (BOOL)didCommandBySelector:(SEL)action client:(id)sender { return NO; }
- (void)showPreferences:(id)sender {}
- (NSMenu*)menu { return nil; }
- (NSDictionary*)modes:(id)sender { return nil; }
- (id)valueForTag:(long)tag client:(id)sender { return nil; }
- (void)setDelegate:(id)delegate {}
- (id)delegate { return nil; }
- (id)composedString:(id)sender { return nil; }
- (NSAttributedString*)originalString:(id)sender { return nil; }
- (NSRange)selectionRange { return NSMakeRange(NSNotFound, NSNotFound); }
- (NSRange)replacementRange { return NSMakeRange(NSNotFound, NSNotFound); }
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
    // No explicit option does not identify how the process was launched.
    const bool noArgument = argc == 1;
    const bool handProbe = argc == 2 && std::strcmp(argv[1], "--probe-imk-callbacks") == 0;
    if ((!noArgument && !handProbe) || !NSThread.isMainThread) return EX_UNAVAILABLE;
    NSBundle* bundle = NSBundle.mainBundle;
    NSString* expectedID = [NSString stringWithUTF8String:TITIQ_QUOTE(TITIQ_COCOA_BINDING_BUNDLE_ID)];
    NSString* expectedName = [NSString stringWithUTF8String:TITIQ_QUOTE(TITIQ_COCOA_BINDING_BUNDLE_NAME)];
    NSString* name = [expectedName stringByAppendingString:@"_1_Connection"];
    if (!expectedID.length || !expectedName.length || ![expectedID isEqualToString:bundle.bundleIdentifier] ||
        ![expectedName isEqual:[bundle objectForInfoDictionaryKey:@"CFBundleName"]] ||
        ![expectedName isEqual:[bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"]] ||
        ![expectedName isEqual:[bundle objectForInfoDictionaryKey:@"CFBundleExecutable"]] ||
        ![expectedName isEqualToString:bundle.executableURL.lastPathComponent] ||
        ![@"APPL" isEqual:[bundle objectForInfoDictionaryKey:@"CFBundlePackageType"]] ||
        ![name isEqual:[bundle objectForInfoDictionaryKey:@"InputMethodConnectionName"]] ||
        !ExpectedSources(bundle, expectedID) || (noArgument && !IsPerUserInstall(bundle, expectedName))) {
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
    char receipt[512];
    const int size = std::snprintf(receipt, sizeof(receipt),
                "{\"no_explicit_argument\":%d,\"constructed\":%d,\"construction_main\":%d,\"constructor_matches\":%d,"
                "\"activated\":%d,\"activation_main\":%d,\"sender_matches\":%d,\"server_matches\":%d,"
                "\"deactivated\":%d,\"deactivation_main\":%d,\"deactivation_matches\":%d,"
                "\"closed\":%d,\"close_main\":%d,\"mismatch\":%d,\"owned_field_proven\":0}",
                noArgument, !!(seen & kConstructed), !!(seen & kInitMain), !!(seen & kInitMatches),
                !!(seen & kActivated), !!(seen & kActivationMain), !!(seen & kSenderMatches),
                !!(seen & kServerMatches), !!(seen & kDeactivated), !!(seen & kDeactivationMain),
                !!(seen & kDeactivationMatches), !!(seen & kClosed), !!(seen & kCloseMain),
                !!(seen & kMismatch));
    if (size > 0 && static_cast<size_t>(size) < sizeof(receipt)) {
      if (noArgument) {
        os_log_t log = os_log_create(TITIQ_QUOTE(TITIQ_COCOA_BINDING_BUNDLE_ID), "NativeBinding");
        os_log_with_type(log, OS_LOG_TYPE_DEFAULT, "%{public}s", receipt);
      } else {
        std::puts(receipt);
      }
    }
    // These flags describe an SDK session, not an independently owned field.
    return EX_UNAVAILABLE;
  }
}
