// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SWIFT_INPUT_TOOL_ACTIONS_H_
#define MOZC_MAC_SWIFT_INPUT_TOOL_ACTIONS_H_

#import <Foundation/Foundation.h>

#import "mac/swift_input/BridgeTypes.h"

NS_ASSUME_NONNULL_BEGIN

// Both the input menu and a server response use the same launch policy.
@interface TitiqToolActions : NSObject
+ (BOOL)launch:(TitiqTool)tool selection:(nullable NSString *)selection
    NS_SWIFT_NAME(launch(_:selection:));
+ (BOOL)open:(NSString *)address from:(nullable NSString *)bundleID NS_SWIFT_NAME(open(_:from:));
@end

NS_ASSUME_NONNULL_END

#endif  // MOZC_MAC_SWIFT_INPUT_TOOL_ACTIONS_H_
