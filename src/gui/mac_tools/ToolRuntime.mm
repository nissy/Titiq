// SPDX-License-Identifier: BSD-3-Clause
#import "gui/mac_tools/ToolRuntime.h"
#include <crt_externs.h>
#include "base/init_mozc.h"
#include "base/mac/mac_process.h"
#include "base/run_level.h"
#include "base/version.h"
BOOL MKMayRunTool() { return mozc::RunLevel::IsValidClientRunLevel(); }
BOOL MKStartTool() {
  mozc::InitMozc((*_NSGetArgv())[0], _NSGetArgc(), _NSGetArgv());
  if (!mozc::RunLevel::IsValidClientRunLevel()) return NO;
  // A tool opens the error dialog when the converter fails (#282).
  mozc::EnableMacLaunching();
  return YES;
}
NSString *MKToolVersion() {
  return [NSString stringWithUTF8String:mozc::Version::GetTitiqReleaseVersion().c_str()];
}
