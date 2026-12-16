// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#import <AppKit/AppKit.h>
#import "mac/swift_input_candidate/ControllerSDK.h"

namespace mozc::mac_candidate::sdk_internal {

// Only the existing editing bridge supplies this table, with static lifetime.
// These callbacks use the single concrete port kept alive by the SDK shell.
struct InputCallbacks {
  void (*activate)(id port, id sender);
  void (*deactivate)(id port, id sender);
  NSUInteger (*recognized_events)(id port);
  BOOL (*handle_event)(id port, NSEvent* event, id sender);
  void (*set_mode)(id port, id value, id sender);
  void (*select_fixture_candidate)(id port, int32_t row, uint64_t ticket, id sender);
};

// Binds only a newly constructed, unpublished isolated controller. No SDK
// selector can obtain, attach or replace the editing port.
__attribute__((visibility("hidden"))) TQSwiftInputController* MakeBoundController(
    id port, const InputCallbacks& callbacks);
__attribute__((visibility("hidden"))) void SelectBoundFixtureCandidate(
    TQSwiftInputController* controller, int32_t row, uint64_t ticket, id sender);

}  // namespace mozc::mac_candidate::sdk_internal
