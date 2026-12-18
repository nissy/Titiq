// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_BASE_MAC_MAC_PROCESS_TESTING_H_
#define MOZC_BASE_MAC_MAC_PROCESS_TESTING_H_

#import <AppKit/AppKit.h>

#include <functional>

#include "base/mac/mac_process.h"

namespace mozc {

// Stands in for the launcher while it lives, and records what would open
// (#282). Every test that opens something uses this one; nothing swizzles
// NSWorkspace. Without it a test opens nothing: launching is not enabled.
class FakeMacLauncher final : public MacLauncher {
 public:
  FakeMacLauncher() : previous_(SetMacLauncherForTesting(this)) {}
  ~FakeMacLauncher() override { SetMacLauncherForTesting(previous_); }
  FakeMacLauncher(const FakeMacLauncher &) = delete;
  FakeMacLauncher &operator=(const FakeMacLauncher &) = delete;

  void OpenApplication(NSURL *url, NSWorkspaceOpenConfiguration *configuration) override {
    ++applications;
    this->url = url;
    this->configuration = [configuration copy];
    if (on_application) on_application();
  }
  bool OpenURL(NSURL *url) override {
    ++urls;
    this->url = url;
    return open_url_result;
  }

  int applications = 0;
  int urls = 0;
  NSURL *url = nil;
  NSWorkspaceOpenConfiguration *configuration = nil;
  bool open_url_result = true;
  // Runs inside the request, e.g. to look at the process at that moment.
  std::function<void()> on_application;

 private:
  MacLauncher *const previous_;
};

}  // namespace mozc

#endif  // MOZC_BASE_MAC_MAC_PROCESS_TESTING_H_
