// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT BOOL MKInstallQtLegacyProfile(void);
FOUNDATION_EXPORT BOOL MKQtCharacterFormMatches(NSData *config, BOOL converted);
FOUNDATION_EXPORT BOOL MKAddQtLegacySourceName(NSString *name);
FOUNDATION_EXPORT BOOL MKBeginQtCase(NSInteger number, NSString *directory);
FOUNDATION_EXPORT void MKEndQtCase(void);
FOUNDATION_EXPORT NSData *MKQtConfig(void);
FOUNDATION_EXPORT void MKReloadQtConfig(void);
FOUNDATION_EXPORT BOOL MKStoreQtConfig(NSData *data);
FOUNDATION_EXPORT BOOL MKQtHasField(NSData *data, NSString *field);
FOUNDATION_EXPORT NSDictionary<NSString *, id> * _Nullable MKQtObservedFields(NSData *data);
FOUNDATION_EXPORT NSData * _Nullable MKQtWithHistoryDisplay(NSData *data, BOOL history);
FOUNDATION_EXPORT BOOL MKQtSetSuggestionCount(int count);
FOUNDATION_EXPORT BOOL MKQtRenameFirstSource(NSString *name);
FOUNDATION_EXPORT BOOL MKQtSetExternalEnabled(BOOL enabled);
FOUNDATION_EXPORT BOOL MKQtRemoveLegacySources(void);
NS_ASSUME_NONNULL_END
