// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <Foundation/Foundation.h>

// Owns a real session server on private Mach ports and a new profile.
@interface MKTestSession : NSObject
- (instancetype)initWithDirectory:(NSString *)directory;
- (BOOL)verifyOriginalSettings;
- (BOOL)verifyTypingCorrection;
- (BOOL)verifyLiveConversion;
- (BOOL)verifyPersistedSettings;
- (BOOL)verifyHiraganaCommitWithKey:(NSString * _Nonnull)key NS_SWIFT_NAME(verifyHiraganaCommit(key:));
- (void)shutdown;
@end

FOUNDATION_EXPORT NSString * _Nonnull MKTableFingerprint(NSData * _Nonnull data);
FOUNDATION_EXPORT NSString * _Nullable MKSettingsFileDifference(
    NSData * _Nonnull before, NSData * _Nonnull after,
    NSDictionary<NSString *, id> * _Nonnull changes);
