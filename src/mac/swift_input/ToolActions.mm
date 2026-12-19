// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/ToolActions.h"

#import <AppKit/AppKit.h>

#include "base/mac/mac_process.h"
#import "mac/word_register_initial-Swift.h"

@implementation TitiqToolActions

+ (BOOL)launch:(TitiqTool)tool selection:(NSString *)selection {
  switch (tool) {
    case TitiqToolConfig:
      return mozc::MacProcess::LaunchMozcTool("config_dialog");
    case TitiqToolDictionary:
      return mozc::MacProcess::LaunchMozcTool("dictionary_tool");
    case TitiqToolWordRegister:
      // Give the child its own initial value even when the selection is empty.
      return mozc::LaunchWordRegisterDialog([TQWordRegisterInitial environmentForSelection:selection]);
  }
  return NO;
}

+ (BOOL)open:(NSString *)address from:(NSString *)bundleID {
  // CanOpenLink in the integrated controller excludes the lock screen.
  if (!bundleID || [bundleID isEqualToString:@"com.apple.securityagent"]) return NO;
  NSURL *url = [NSURL URLWithString:address];
  return mozc::MacProcess::OpenURL(url);
}

@end
