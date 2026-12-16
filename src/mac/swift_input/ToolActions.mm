// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/ToolActions.h"

#import <AppKit/AppKit.h>

#include "base/mac/mac_process.h"
#import "mac/word_register_initial-Swift.h"
#include "protocol/commands.pb.h"

@implementation TitiqToolActions

+ (BOOL)launch:(int32_t)mode selection:(NSString *)selection {
  using mozc::commands::Output;
  switch (mode) {
    case Output::CONFIG_DIALOG:
      return mozc::MacProcess::LaunchMozcTool("config_dialog");
    case Output::DICTIONARY_TOOL:
      return mozc::MacProcess::LaunchMozcTool("dictionary_tool");
    case Output::WORD_REGISTER_DIALOG:
      // Give the child its own initial value even when the selection is empty.
      return mozc::LaunchWordRegisterDialog([TQWordRegisterInitial environmentForSelection:selection]);
    default:
      return NO;
  }
}

+ (BOOL)open:(NSString *)address from:(NSString *)bundleID {
  // CanOpenLink in the integrated controller excludes the lock screen.
  if (!bundleID || [bundleID isEqualToString:@"com.apple.securityagent"]) return NO;
  NSURL *url = [NSURL URLWithString:address];
  return url && [[NSWorkspace sharedWorkspace] openURL:url];
}

@end
