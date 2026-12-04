// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@class NSEvent;

@interface MKKeyRecorder : NSObject
- (nullable NSString *)bindingForEvent:(NSEvent *)event distinguishSides:(BOOL)distinguish
    NS_SWIFT_NAME(binding(for:distinguishSides:));
@end

@interface MKSettingsClient : NSObject
- (nullable NSDictionary<NSString *, id> *)load;
- (NSDictionary<NSString *, id> *)values;
- (NSDictionary<NSString *, id> *)defaults;
- (NSDictionary<NSString *, id> *)appearanceDefaults;
// nil on success. The server compares the original snapshot atomically.
- (nullable NSString *)save:(NSDictionary<NSString *, id> *)changes reset:(BOOL)reset;
@property(nonatomic, readonly) BOOL lastSaveCommittedConfig;
- (BOOL)setLoginItemEnabled:(BOOL)enabled;
- (BOOL)performAction:(NSString *)action;
- (NSString *)keymap:(NSInteger)preset;
- (NSString *)romanTable:(NSString *)preset;
- (NSArray<NSString *> *)commands;
- (NSArray<NSString *> *)parseCommandSequence:(NSString *)text;
- (NSString *)canonicalCommand:(NSString *)command;
- (BOOL)mode:(NSString *)mode acceptsCommand:(NSString *)command NS_SWIFT_NAME(mode(_:accepts:));
- (BOOL)validKey:(NSString *)key;
- (BOOL)visibleKey:(NSString *)key;
- (BOOL)key:(NSString *)key overlaps:(NSString *)other;
- (nullable NSString *)romanError:(NSString *)text personal:(BOOL)personal;
- (BOOL)romanConflicts:(NSString *)text;
- (NSArray<NSDictionary<NSString *, id> *> *)recommendedEnglish;
- (NSArray<NSDictionary *> *)feedback:(NSDictionary *)values;
- (BOOL)feedbackAction:(NSString *)action row:(NSDictionary *)row path:(NSString *)path;
@end
FOUNDATION_EXPORT void MKInitialize(void);
NS_ASSUME_NONNULL_END
