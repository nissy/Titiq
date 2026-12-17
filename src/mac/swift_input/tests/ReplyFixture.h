// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SWIFT_INPUT_TESTS_REPLY_FIXTURE_H_
#define MOZC_MAC_SWIFT_INPUT_TESTS_REPLY_FIXTURE_H_

#import "mac/swift_input/BridgeTypes.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT TitiqKeyReply *TitiqCorrectionReply(NSString *reading);
FOUNDATION_EXPORT BOOL TitiqMatchesCorrectionCommand(NSData *data, NSString *reading);
FOUNDATION_EXPORT TitiqKeyReply *TitiqResumeReply(uint32_t delay);
FOUNDATION_EXPORT BOOL TitiqMatchesResumeCommand(NSData *data);
FOUNDATION_EXPORT TitiqKeyReply *TitiqImmediateReply(BOOL reconvert);

FOUNDATION_EXPORT TitiqKeyReply *TitiqPendingSuggestion(uint64_t session, uint32_t generation,
                                                        BOOL changed, BOOL live);

NS_ASSUME_NONNULL_END

#endif  // MOZC_MAC_SWIFT_INPUT_TESTS_REPLY_FIXTURE_H_
