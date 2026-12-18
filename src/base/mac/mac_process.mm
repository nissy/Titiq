// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#import "base/mac/mac_process.h"

#import <Cocoa/Cocoa.h>

#include <string>

#include "absl/log/log.h"
#include "absl/strings/string_view.h"
#include "base/const.h"
#include "base/mac/mac_util.h"

namespace mozc {
namespace {
const char kFileSchema[] = "file://";
}  // namespace

bool MacProcess::OpenBrowserForMac(const absl::string_view url) {
  bool success = false;
  NSURL *nsURL = nil;
  if (url.starts_with(kFileSchema)) {
    // for making URL from "file://...", use fileURLWithPath
    const std::string filepath(url.substr(strlen(kFileSchema)));
    NSString *nsStr = [[NSString alloc] initWithBytes:filepath.data()
                                               length:filepath.size()
                                             encoding:NSUTF8StringEncoding];
    nsURL = [NSURL fileURLWithPath:nsStr];
  } else {
    NSString *nsStr = [[NSString alloc] initWithBytes:url.data()
                                               length:url.size()
                                             encoding:NSUTF8StringEncoding];
    nsURL = [NSURL URLWithString:nsStr];
  }
  if (nsURL) {
    success = [[NSWorkspace sharedWorkspace] openURL:nsURL];
  } else {
    DLOG(ERROR) << "NSURL is not initialized";
  }
  return success;
}

namespace {
// Asks NSWorkspace to open the application and returns without waiting: its
// completion can wait for the user, e.g. for an authorization dialog. A
// missing application is one of the failures NSWorkspace reports there. Only
// the application's name is logged, never the environment.
bool RequestApplicationLaunch(NSURL *url, NSDictionary *environment, bool bundled) {
  if (!url.fileURL) return false;
  NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
  configuration.environment = environment ?: @{};
  // A Titiq tool opens from the bundle that holds this server, not another
  // copy with the same identifier.
  if (bundled) configuration.allowsRunningApplicationSubstitution = NO;
  NSString *name = url.lastPathComponent;
  [[NSWorkspace sharedWorkspace]
      openApplicationAtURL:url
             configuration:configuration
         completionHandler:^(NSRunningApplication *app, NSError *error) {
           if (!app) LOG(ERROR) << "Cannot open " << name.UTF8String << ": " << error.code;
         }];
  return true;
}
}  // namespace

bool MacProcess::OpenApplication(const absl::string_view path) {
  NSString *nsStr = [[NSString alloc] initWithBytes:path.data()
                                             length:path.size()
                                           encoding:NSUTF8StringEncoding];
  if (nsStr.length == 0) return false;
  return RequestApplicationLaunch([NSURL fileURLWithPath:nsStr isDirectory:YES], @{}, false);
}

MacToolLaunch MacToolLaunchFor(absl::string_view tool_name, NSDictionary *environment) {
  // If normal expected tool_name is specified, we invoke specific application.
  NSString *appName = nil;
  if (tool_name == "about_dialog") {
    appName = @"AboutDialog.app";
  } else if (tool_name == "character_palette") {
    appName = @"CharacterPalette.app";
  } else if (tool_name == "config_dialog") {
    appName = @"ConfigDialog.app";
  } else if (tool_name == "dictionary_cost_inspector") {
    appName = @"DictionaryCostInspector.app";
  } else if (tool_name == "dictionary_tool") {
    appName = @"DictionaryTool.app";
  } else if (tool_name == "error_message_dialog") {
    appName = @"ErrorMessageDialog.app";
  } else if (tool_name == "hand_writing") {
    appName = @"HandWriting.app";
  } else if (tool_name == "word_register_dialog") {
    appName = @"WordRegisterDialog.app";
  }

  // The Mozc Tool apps reside in the same directory where the mozc server does.
  NSString *toolAppPath = [NSString stringWithUTF8String:MacUtil::GetServerDirectory().c_str()];

  if (appName != nil) {
    toolAppPath = [toolAppPath stringByAppendingPathComponent:appName];
  } else {
    environment = @{@"FLAGS_mode" : @(std::string(tool_name).c_str())};
    toolAppPath = [toolAppPath stringByAppendingPathComponent:@kProductPrefix "Tool.app"];
  }
  return {[NSURL fileURLWithPath:toolAppPath isDirectory:YES], environment ?: @{}};
}

namespace {
bool LaunchMozcToolInternal(absl::string_view tool_name, NSDictionary *environment) {
  const MacToolLaunch launch = MacToolLaunchFor(tool_name, environment);
  return RequestApplicationLaunch(launch.url, launch.environment, true);
}
}  // namespace

bool MacProcess::LaunchMozcTool(absl::string_view tool_name) {
  return LaunchMozcToolInternal(tool_name, @{});
}

bool MacProcess::LaunchErrorMessageDialog(absl::string_view error_type) {
  return LaunchMozcToolInternal("error_message_dialog",
                                @{@"FLAGS_error_type" : @(std::string(error_type).c_str())});
}

bool LaunchWordRegisterDialog(NSDictionary *environment) {
  return LaunchMozcToolInternal("word_register_dialog", environment);
}

}  // namespace mozc
