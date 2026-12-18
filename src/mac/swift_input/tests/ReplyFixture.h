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

// A field whose reads longer than `limit` raise, as some hosts do. Written in
// Objective-C so the exception never unwinds through Swift frames.
@interface TitiqRaisingTextClient : NSObject
@property(nonatomic, copy) NSString *document;
@property(nonatomic) NSRange selection;
@property(nonatomic) NSUInteger limit;
@property(nonatomic, readonly) NSArray<NSValue *> *reads;
@property(nonatomic, readonly) NSUInteger selectionReads;
@property(nonatomic, readonly) NSUInteger lengthReads;
@property(nonatomic, copy, nullable) void (^onRead)(void);
- (NSRange)selectedRange;
- (NSUInteger)length;
- (nullable NSString *)stringFromRange:(NSRange)range actualRange:(nullable NSRangePointer)actualRange;
@end

// Forwards every message to `target`, but its markedRange raises while
// `raises` answers YES, as a failed mark query of a host does (#312). Written
// in Objective-C so the exception never unwinds through Swift frames.
@interface TitiqMarkRaisingClient : NSObject
- (instancetype)initWithTarget:(id)target raises:(BOOL (^)(void))raises NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (NSRange)markedRange;
@end

FOUNDATION_EXPORT TitiqKeyReply *TitiqPendingSuggestion(uint64_t session, uint32_t generation,
                                                        BOOL changed, BOOL live);

NS_ASSUME_NONNULL_END

#endif  // MOZC_MAC_SWIFT_INPUT_TESTS_REPLY_FIXTURE_H_
