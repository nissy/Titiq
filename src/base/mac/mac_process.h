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

#ifndef MOZC_BASE_MAC_MAC_PROCESS_H_
#define MOZC_BASE_MAC_MAC_PROCESS_H_

#include <string>

#include "absl/strings/string_view.h"

#ifdef __APPLE__
#ifdef __OBJC__
@class NSDictionary;
@class NSURL;
@class NSWorkspaceOpenConfiguration;
#endif

namespace mozc {
#ifdef __OBJC__
// Everything this process opens outside itself, an application or a URL,
// goes through one launcher (#282). Only it calls NSWorkspace. A process
// opens nothing until its entry point calls EnableMacLaunching (the IME, the
// settings app and the tool apps). Elsewhere, tests and the LiveEditor included, a request
// is refused and counted, so that a forgotten fake never opens the real thing.
class MacLauncher {
 public:
  virtual ~MacLauncher() = default;
  virtual void OpenApplication(NSURL *url, NSWorkspaceOpenConfiguration *configuration) = 0;
  virtual bool OpenURL(NSURL *url) = 0;
};
void EnableMacLaunching();
// Tests: the launcher to use instead, or nullptr. Returns the one it
// replaces, to put back. Not owned.
MacLauncher *SetMacLauncherForTesting(MacLauncher *launcher);
// Requests refused because launching was not enabled, and the kind of the
// last one: "application <file name>" for a Titiq tool, "application" for any
// other, or "url <scheme>".
int RefusedMacLaunches();
std::string LastRefusedMacLaunch();

// Launch Services receives the initial selection only for this invocation.
bool LaunchWordRegisterDialog(NSDictionary *environment);

// The application that opens `tool_name` and the environment of that launch
// only. Exposed for tests; launching goes through MacProcess.
struct MacToolLaunch {
  NSURL *url;
  NSDictionary *environment;
};
MacToolLaunch MacToolLaunchFor(absl::string_view tool_name, NSDictionary *environment);
#endif

// The launches below ask NSWorkspace to open an application and return
// without waiting for it (#282). True means the launcher took the request.
// Any failure to open, a missing application included, is logged when
// NSWorkspace reports it; it never reaches the caller.
class MacProcess {
 public:
  // Open a browser in mac way using NSFoundation framework.
  static bool OpenBrowserForMac(absl::string_view url);

  // Ask NSWorkspace to open the application at `path`.
  static bool OpenApplication(absl::string_view path);

#ifdef __OBJC__
  // Ask NSWorkspace to open `url` in the application that claims it. The
  // caller decides whether this client may open links at all.
  static bool OpenURL(NSURL *url);
#endif

  // Ask NSWorkspace to open the Titiq tool for `tool_name`.
  static bool LaunchMozcTool(absl::string_view tool_name);

  // Ask NSWorkspace to open the error message dialog.
  static bool LaunchErrorMessageDialog(absl::string_view error_type);
};
}  // namespace mozc
#endif  // __APPLE__
#endif  // MOZC_BASE_MAC_MAC_PROCESS_H_
