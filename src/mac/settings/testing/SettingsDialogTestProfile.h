// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT BOOL MKInstallDialogProfile(NSInteger number, NSInteger keymap);
FOUNDATION_EXPORT NSInteger MKDialogSettingsCategory(NSData *data);
FOUNDATION_EXPORT NSInteger MKDialogAppearanceWindow(NSData *data);
FOUNDATION_EXPORT NSDictionary<NSString *, id> *MKDialogRoman(NSData *data);
FOUNDATION_EXPORT BOOL MKDialogMatchesKeymap(NSData *data, NSInteger preset);
FOUNDATION_EXPORT BOOL MKDialogMatchesEnglishEdit(NSData *data);
FOUNDATION_EXPORT BOOL MKDialogSuppressesEnglishInput(NSData *data, NSString *input);
FOUNDATION_EXPORT BOOL MKDialogMatchesFontEdit(NSData *data, BOOL editedHeight);
FOUNDATION_EXPORT BOOL MKDialogExplicitIndicator(NSData *data);
FOUNDATION_EXPORT BOOL MKDialogMatchesSourceRename(NSData *data);
NS_ASSUME_NONNULL_END
