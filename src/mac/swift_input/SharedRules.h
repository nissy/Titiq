// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SWIFT_INPUT_SHARED_RULES_H_
#define MOZC_MAC_SWIFT_INPUT_SHARED_RULES_H_

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

// Rules the Swift input shares with the C++ code (#302). They call no input
// client. Each stays in C++ until its source moves to Swift.

// The field: the product's bundle prefix (a build define) and windows where
// suggestions are suppressed (base/mac/mac_util).
NSString *TitiqBundlePrefix(void);
BOOL TitiqSuppressSuggestion(void);

// Preceding text: the planned reads before `position` and the ordinary
// context limit (mac/zenz_context_acquisition).
NSArray<NSValue *> *TitiqPrecedingReads(NSUInteger position, uint32_t correctionLength);
NSUInteger TitiqOrdinaryContextLimit(void);

#ifdef __cplusplus
}  // extern "C"
#endif

NS_ASSUME_NONNULL_END

#endif  // MOZC_MAC_SWIFT_INPUT_SHARED_RULES_H_
