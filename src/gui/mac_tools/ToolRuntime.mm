// SPDX-License-Identifier: BSD-3-Clause
#import "gui/mac_tools/ToolRuntime.h"
#include <crt_externs.h>
#include "base/init_mozc.h"
#include "base/run_level.h"
#include "base/version.h"
BOOL MKMayRunTool() { return mozc::RunLevel::IsValidClientRunLevel(); }
BOOL MKStartTool() {
  mozc::InitMozc((*_NSGetArgv())[0], _NSGetArgc(), _NSGetArgv());
  return mozc::RunLevel::IsValidClientRunLevel();
}
NSString *MKToolVersion() {
  return [NSString stringWithUTF8String:mozc::Version::GetMozcotReleaseVersion().c_str()];
}
