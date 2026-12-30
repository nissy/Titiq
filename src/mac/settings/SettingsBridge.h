// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@class NSEvent;

@interface MKKeyRecorder : NSObject
@property(nonatomic, readonly) BOOL canAccept;
- (nullable NSString *)bindingForEvent:(NSEvent *)event distinguishSides:(BOOL)distinguish
    NS_SWIFT_NAME(binding(for:distinguishSides:));
@end

typedef NS_ENUM(NSInteger, MKActionResult) {
  MKActionResultDone,
  MKActionResultFailed,    // The server could not do all of it.
  MKActionResultNoAnswer,  // The server did not answer.
};

@interface MKSettingsClient : NSObject
- (nullable NSDictionary<NSString *, id> *)load;
- (NSDictionary<NSString *, id> *)values;
- (NSDictionary<NSString *, id> *)defaults;
// Explicit, separately confirmed transactions on the loaded snapshot.
- (nullable NSString *)unifyHistory;
- (nullable NSString *)recoverConfig;
- (BOOL)englishRuleMetadataChangedForSources:(NSDictionary<NSString *, NSString *> *)sources
    NS_SWIFT_NAME(englishRuleMetadataChanged(sources:));
// nil on success. The server compares the original snapshot atomically.
- (nullable NSString *)save:(NSDictionary<NSString *, id> *)changes reset:(BOOL)reset;
- (nullable NSString *)save:(NSDictionary<NSString *, id> *)changes reset:(BOOL)reset
          englishRuleSources:(nullable NSDictionary<NSString *, NSString *> *)sources;
- (NSArray<NSData *> *)externalSourceUnknownFields;
- (BOOL)hasSameExternalSourcesAs:(MKSettingsClient *)other NS_SWIFT_NAME(hasSameExternalSources(as:));
- (nullable NSString *)save:(NSDictionary<NSString *, id> *)changes reset:(BOOL)reset
          englishRuleSources:(nullable NSDictionary<NSString *, NSString *> *)sources
 externalSourceUnknownFields:(nullable NSArray<NSData *> *)unknownFields;
- (nullable NSData *)projectedConfig:(NSDictionary<NSString *, id> *)changes reset:(BOOL)reset
                    englishRuleSources:(nullable NSDictionary<NSString *, NSString *> *)sources
           externalSourceUnknownFields:(nullable NSArray<NSData *> *)unknownFields
    NS_SWIFT_NAME(projectedConfig(_:reset:englishRuleSources:externalSourceUnknownFields:));
@property(nonatomic, readonly) BOOL lastSaveCommittedConfig;
// The last save met another change of the settings, or its result is unknown.
@property(nonatomic, readonly) BOOL lastSaveNeedsReload;
- (BOOL)isLoginItemEnabled NS_SWIFT_NAME(isLoginItemEnabled());
- (BOOL)setLoginItemEnabled:(BOOL)enabled;
- (MKActionResult)performAction:(NSString *)action;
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
- (NSUInteger)personalRuleCount:(NSData *)table;
- (BOOL)romanConflicts:(NSString *)text;
- (NSArray<NSDictionary<NSString *, id> *> *)recommendedEnglish;
@end
FOUNDATION_EXPORT NSData *MKExternalFieldsWithoutMatchMode(NSData *data);
FOUNDATION_EXPORT void MKInitialize(void);
NS_ASSUME_NONNULL_END
