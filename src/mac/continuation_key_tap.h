// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_CONTINUATION_KEY_TAP_H_
#define MOZC_MAC_CONTINUATION_KEY_TAP_H_

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/** The distributed notification by which the settings window asks the input method to request the
 * Accessibility permission. mac/settings/InputPage.swift posts the same name. */
FOUNDATION_EXPORT NSString *const kMozcContinuationKeyAccessRequest;

/** Takes Tab before the frontmost application, while a continuation is offered.
 *
 * Some applications keep Tab for themselves when there is no composition (Zed, Terminal), so the
 * key never reaches an input method. An event tap sees it first. macOS allows such a tap only to a
 * process that has the Accessibility permission; without it nothing is tapped and nothing is asked
 * of the user. Every other key, and Tab with a modifier, goes on to the application untouched. */
@interface MozcContinuationKeyTap : NSObject

/** Whether macOS lets this process take keys before applications. */
+ (BOOL)isAllowed;

/** Starts to answer |kMozcContinuationKeyAccessRequest|: macOS then lists this process under
 * Accessibility and shows its own dialog, unless the permission is given already. Nothing else in
 * this class makes macOS ask. */
+ (void)answerAccessRequests;

/** Taps key presses until -stop. |handler| is called on the main thread for a Tab without
 * modifiers; when it returns YES the application does not get that Tab. NO when there is no
 * permission or macOS refuses the tap: then nothing is tapped. */
- (BOOL)startWithHandler:(BOOL (^)(void))handler;
- (void)stop;
@property(nonatomic, readonly) BOOL running;

/** What the tap does with |event|: NULL when it is taken, otherwise |event|. For tests. */
- (nullable CGEventRef)handleEvent:(CGEventRef)event
                            ofType:(CGEventType)type
                           handler:(BOOL (^)(void))handler;
@end

NS_ASSUME_NONNULL_END

#endif  // MOZC_MAC_CONTINUATION_KEY_TAP_H_
