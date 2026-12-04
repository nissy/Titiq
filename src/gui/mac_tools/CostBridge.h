// SPDX-License-Identifier: BSD-3-Clause
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT BOOL MKValidCostReading(NSString * _Nonnull reading, NSInteger limit);
FOUNDATION_EXPORT NSDictionary<NSString *, id> *MKLookupCosts(NSString *reading, NSInteger limit);
NS_ASSUME_NONNULL_END
