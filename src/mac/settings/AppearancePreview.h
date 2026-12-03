// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN
@interface MKAppearancePreview : NSView
- (void)updateWithValues:(NSDictionary<NSString *, id> *)values
                    kind:(NSString *)kind state:(NSString *)state dark:(BOOL)dark;
@end
NS_ASSUME_NONNULL_END
