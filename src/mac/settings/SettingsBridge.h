// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface MKSettingsClient : NSObject
- (nullable NSDictionary<NSString *, id> *)load;
- (NSDictionary<NSString *, id> *)values;
- (NSDictionary<NSString *, id> *)defaults;
- (NSDictionary<NSString *, id> *)appearanceDefaults;
// nil on success. The server compares the original snapshot atomically.
- (nullable NSString *)save:(NSDictionary<NSString *, id> *)changes reset:(BOOL)reset;
- (BOOL)performAction:(NSString *)action;
- (NSString *)keymap:(NSInteger)preset;
- (NSString *)romanTable:(NSString *)preset;
- (NSArray<NSString *> *)commands;
- (BOOL)validKey:(NSString *)key;
- (BOOL)visibleKey:(NSString *)key;
- (BOOL)key:(NSString *)key overlaps:(NSString *)other;
- (nullable NSString *)romanError:(NSString *)text personal:(BOOL)personal;
- (BOOL)romanConflicts:(NSString *)text;
- (NSArray<NSDictionary *> *)recommendedEnglish;
- (NSArray<NSDictionary *> *)feedback:(NSDictionary *)values;
- (BOOL)feedbackAction:(NSString *)action row:(NSDictionary *)row path:(NSString *)path;
@end
FOUNDATION_EXPORT void MKInitialize(void);
NS_ASSUME_NONNULL_END
