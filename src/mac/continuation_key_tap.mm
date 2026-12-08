// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/continuation_key_tap.h"

#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>

NSString *const kMozcContinuationKeyAccessRequest =
    @"org.mozc.inputmethod.Japanese.ContinuationKeyAccessRequest";

namespace {
// macOS refused a tap although it said the permission was there. It says so
// for a while after the permission is taken away, and asking for a tap
// without the permission makes macOS show its dialog: do not ask again until
// it has said no once.
bool g_refused = false;

CGEventRef TapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon);
}  // namespace

@implementation MozcContinuationKeyTap {
  CFMachPortRef _tap;
  CFRunLoopSourceRef _source;
  BOOL (^_handler)(void);
}

+ (BOOL)isAllowed {
  if (AXIsProcessTrusted()) return YES;
  g_refused = false;
  return NO;
}

+ (void)answerAccessRequests {
  [[NSDistributedNotificationCenter defaultCenter]
             addObserver:self
                selector:@selector(accessRequested:)
                    name:kMozcContinuationKeyAccessRequest
                  object:nil
      suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
}

+ (void)accessRequested:(NSNotification *)notification {
  NSDictionary *options = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES};
  AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
}

- (void)dealloc {
  [self stop];
}

- (BOOL)running {
  return _tap != nullptr;
}

- (BOOL)startWithHandler:(BOOL (^)(void))handler {
  [self stop];
  if (![MozcContinuationKeyTap isAllowed] || g_refused) return NO;
  // At the session, after the key remappers that tap the HID events.
  _tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                          CGEventMaskBit(kCGEventKeyDown), TapCallback, (__bridge void *)self);
  if (!_tap) {
    g_refused = true;
    return NO;
  }
  _handler = [handler copy];
  _source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, _tap, 0);
  CFRunLoopAddSource(CFRunLoopGetMain(), _source, kCFRunLoopCommonModes);
  CGEventTapEnable(_tap, true);
  return YES;
}

- (void)stop {
  if (!_tap) return;
  CGEventTapEnable(_tap, false);
  CFRunLoopRemoveSource(CFRunLoopGetMain(), _source, kCFRunLoopCommonModes);
  CFRelease(_source);
  _source = nullptr;
  CFMachPortInvalidate(_tap);
  CFRelease(_tap);
  _tap = nullptr;
  _handler = nil;
}

- (CGEventRef)handleEvent:(CGEventRef)event
                   ofType:(CGEventType)type
                  handler:(BOOL (^)(void))handler {
  if (type != kCGEventKeyDown ||
      CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode) != kVK_Tab) {
    return event;
  }
  const CGEventFlags modifiers = kCGEventFlagMaskShift | kCGEventFlagMaskControl |
                                 kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand;
  if (CGEventGetFlags(event) & modifiers) return event;
  return handler() ? nullptr : event;
}

- (CGEventRef)tapped:(CGEventRef)event ofType:(CGEventType)type {
  if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
    // macOS turned the tap off, for example after a slow answer. The keys go
    // to the application meanwhile.
    if (_tap) CGEventTapEnable(_tap, true);
    return event;
  }
  BOOL (^handler)(void) = _handler;
  if (!handler) return event;
  return [self handleEvent:event ofType:type handler:handler];
}
@end

namespace {
CGEventRef TapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
  return [(__bridge MozcContinuationKeyTap *)refcon tapped:event ofType:type];
}
}  // namespace
