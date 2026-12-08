// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/continuation_key_tap.h"

#import <Carbon/Carbon.h>

#include <initializer_list>

#include "testing/gunit.h"

namespace {

// What the tap does with a press of |key| with |flags|: whether the handler
// was asked, and whether the application still gets the key.
struct Outcome {
  bool asked = false;
  bool passed = false;
};

Outcome Press(CGKeyCode key, CGEventFlags flags, bool take, CGEventType type = kCGEventKeyDown) {
  MozcContinuationKeyTap *tap = [[MozcContinuationKeyTap alloc] init];
  CGEventRef event = CGEventCreateKeyboardEvent(nullptr, key, type == kCGEventKeyDown);
  CGEventSetFlags(event, flags);
  __block bool asked = false;
  CGEventRef result = [tap handleEvent:event
                                ofType:type
                               handler:^BOOL {
                                 asked = true;
                                 return take;
                               }];
  Outcome outcome;
  outcome.asked = asked;
  outcome.passed = result == event;
  CFRelease(event);
  return outcome;
}

TEST(ContinuationKeyTapTest, TabIsTakenWhenTheHandlerTakesIt) {
  const Outcome outcome = Press(kVK_Tab, 0, true);
  EXPECT_TRUE(outcome.asked);
  EXPECT_FALSE(outcome.passed);
}

TEST(ContinuationKeyTapTest, TabGoesOnWhenTheHandlerDoesNotTakeIt) {
  const Outcome outcome = Press(kVK_Tab, 0, false);
  EXPECT_TRUE(outcome.asked);
  EXPECT_TRUE(outcome.passed);
}

TEST(ContinuationKeyTapTest, TabWithAModifierGoesOn) {
  for (const CGEventFlags flags : std::initializer_list<CGEventFlags>{kCGEventFlagMaskShift, kCGEventFlagMaskControl,
                                   kCGEventFlagMaskAlternate, kCGEventFlagMaskCommand}) {
    const Outcome outcome = Press(kVK_Tab, flags, true);
    EXPECT_FALSE(outcome.asked) << flags;
    EXPECT_TRUE(outcome.passed) << flags;
  }
}

TEST(ContinuationKeyTapTest, OtherKeysGoOn) {
  for (const int key : std::initializer_list<int>{kVK_RightArrow, kVK_Return, kVK_Escape, kVK_Space, kVK_ANSI_A}) {
    const Outcome outcome = Press(static_cast<CGKeyCode>(key), 0, true);
    EXPECT_FALSE(outcome.asked) << key;
    EXPECT_TRUE(outcome.passed) << key;
  }
}

TEST(ContinuationKeyTapTest, TheReleaseOfTabGoesOn) {
  const Outcome outcome = Press(kVK_Tab, 0, true, kCGEventKeyUp);
  EXPECT_FALSE(outcome.asked);
  EXPECT_TRUE(outcome.passed);
}

TEST(ContinuationKeyTapTest, NothingRunsBeforeStart) {
  MozcContinuationKeyTap *tap = [[MozcContinuationKeyTap alloc] init];
  EXPECT_FALSE(tap.running);
  [tap stop];
  EXPECT_FALSE(tap.running);
}

}  // namespace
