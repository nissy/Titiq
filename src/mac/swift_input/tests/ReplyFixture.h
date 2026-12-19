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
// A reply whose launch_tool_mode is the protobuf value `mode`, as given.
FOUNDATION_EXPORT TitiqKeyReply *TitiqLaunchReply(int32_t mode);
// A reply whose output mode, status mode and comeback mode are the protobuf
// value `mode`, whose error_code is `error` and whose candidate window's
// category is `category`, each as the client receives it: written as given,
// then parsed, so a value the protobuf does not name lands in the unknown
// fields (proto2). A negative value leaves it out.
FOUNDATION_EXPORT TitiqKeyReply *TitiqEnumReply(int32_t mode, int32_t error, int32_t category);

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

// Forwards every message to `target`, as the client of one test field. Its
// markedRange raises while `marksRaise` answers YES, as a failed mark query
// of a host does (#312), and a write raises after `target` took it while
// `writesRaise` answers YES, as a host whose edit call fails does. Written
// in Objective-C so the exception never unwinds through Swift frames.
@interface TitiqFaultClient : NSObject
- (instancetype)initWithTarget:(id)target NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@property(nonatomic, copy, nullable) BOOL (^marksRaise)(void);
@property(nonatomic, copy, nullable) BOOL (^writesRaise)(void);
- (NSRange)markedRange;
- (void)insertText:(id)text replacementRange:(NSRange)replacement;
- (void)setMarkedText:(id)text selectionRange:(NSRange)selection replacementRange:(NSRange)replacement;
@end

FOUNDATION_EXPORT TitiqKeyReply *TitiqPendingSuggestion(uint64_t session, uint32_t generation,
                                                        BOOL changed, BOOL live);

NS_ASSUME_NONNULL_END

#endif  // MOZC_MAC_SWIFT_INPUT_TESTS_REPLY_FIXTURE_H_
