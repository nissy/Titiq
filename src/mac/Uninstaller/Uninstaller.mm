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

#import "Uninstaller.h"

#include <Security/Security.h>
#include <stdio.h>

#include <optional>
#include <vector>

#import "DialogsController.h"
#import "mac/uninstall-Swift.h"

#include "base/const.h"
#include "base/mac/mac_util.h"

// Only what Swift cannot do stays here (#311): AuthorizationExecuteWithPrivileges
// is not available from Swift. What to remove, in which order, and whether it
// worked are decided in Uninstall.swift. This goes when the rights are taken
// another way (SMJobSubmit or a helper; see the follow-up issue of #311).
@interface TQRootSystem : NSObject <TQUninstallSystem>
@end

@implementation TQRootSystem {
  AuthorizationRef _auth;
}

- (void)dealloc {
  if (_auth) AuthorizationFree(_auth, kAuthorizationFlagDefaults);
}

- (BOOL)authorize {
  if (AuthorizationCreate(nullptr, kAuthorizationEmptyEnvironment, kAuthorizationFlagDefaults,
                          &_auth) != errAuthorizationSuccess) {
    _auth = nullptr;
    return NO;
  }
  AuthorizationItem item = {kAuthorizationRightExecute, 0, nullptr, 0};
  AuthorizationRights rights = {1, &item};
  const AuthorizationFlags flags = kAuthorizationFlagDefaults |
                                   kAuthorizationFlagInteractionAllowed |
                                   kAuthorizationFlagPreAuthorize | kAuthorizationFlagExtendRights;
  return AuthorizationCopyRights(_auth, &rights, nullptr, flags, nullptr) ==
         errAuthorizationSuccess;
}

- (NSNumber *)loginItemRegistered {
  const std::optional<bool> registered = mozc::MacUtil::IsPrelauncherLoginItemRegistered();
  return registered ? @(*registered) : nil;
}

- (void)removeLoginItem {
  mozc::MacUtil::RemovePrelauncherLoginItem();
}

- (BOOL)runAsRoot:(NSString *)tool arguments:(NSArray<NSString *> *)arguments {
  std::vector<char *> argv;
  for (NSString *argument in arguments) argv.push_back(const_cast<char *>(argument.UTF8String));
  argv.push_back(nullptr);
  FILE *pipe = nullptr;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  const OSStatus status = AuthorizationExecuteWithPrivileges(
      _auth, tool.UTF8String, kAuthorizationFlagDefaults, argv.data(), &pipe);
#pragma clang diagnostic pop
  if (status != errAuthorizationSuccess || pipe == nullptr) return NO;
  // The tool's output ends when it does: read to the end before the files
  // are looked at.
  char buffer[256];
  while (fread(buffer, 1, sizeof(buffer), pipe) > 0) {
  }
  const bool read = !ferror(pipe);
  return fclose(pipe) == 0 && read;
}

@end

@implementation Uninstaller

// The .localized strings the package installs, from the same files
// (mac/installer/Resources), which this app carries as InstalledStrings_*.
// A language whose file cannot be read is left out, so the item stays
// unknown and nothing is removed.
NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *InstalledStrings() {
  NSMutableDictionary *strings = [NSMutableDictionary dictionary];
  for (NSString *language in @[ @"en", @"ja" ]) {
    NSString *path =
        [NSBundle.mainBundle pathForResource:[@"InstalledStrings_" stringByAppendingString:language]
                                      ofType:@"strings"];
    NSDictionary *entries = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    if (entries) strings[language] = entries;
  }
  return strings;
}

+ (void)doUninstall:(DialogsController *)dialogs {
  TQRootSystem *system = [[TQRootSystem alloc] init];
  switch ([TQUninstall runWithProduct:@TITIQ_MAC_PRODUCT_NAME
                             idPrefix:@TITIQ_MAC_BUNDLE_ID_PREFIX
                              strings:InstalledStrings()
                               system:system]) {
    case TQUninstallResultSucceeded:
      if ([dialogs reportUninstallSuccess]) {
        [system runAsRoot:@"/sbin/reboot" arguments:@[]];
      }
      break;
    case TQUninstallResultNotAuthorized:
      [dialogs reportAuthError];
      break;
    case TQUninstallResultRefused:
    case TQUninstallResultFailed:
      [dialogs reportUninstallError];
      break;
  }
}

@end
