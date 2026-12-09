// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN
// The input panel drawn by the renderer's own views with the settings being
// edited: one example while typing and one while choosing a candidate.
@interface MKAppearancePreview : NSView
// |values|: config fields by name, as the settings store holds them.
- (void)updateWithValues:(NSDictionary<NSString *, id> *)values dark:(BOOL)dark;
@end
NS_ASSUME_NONNULL_END
