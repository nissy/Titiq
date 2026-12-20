// Copyright 2026, Titiq authors.
// All rights reserved.

#include "renderer/mac/mac_window_levels.h"

#include <CoreGraphics/CoreGraphics.h>

#include <algorithm>
#include <cstdint>
#include <optional>

namespace mozc {
namespace renderer {
namespace mac {
namespace {

// The stack around the base. Only LevelsFrom and CandidateBaseLevel use them.
constexpr int64_t kBelow = 2;  // The shadow.
constexpr int64_t kAbove = 2;  // The correction and ruby windows.

WindowLevels LevelsFrom(int64_t base) {
  return {.shadow = base - kBelow,
          .infolist = base - 1,
          .candidate = base,
          .cascading = base + 1,
          .correction = base + kAbove,
          .ruby = base + kAbove};
}

int64_t PopupLevel() { return CGWindowLevelForKey(kCGPopUpMenuWindowLevelKey); }

// Apple does not promise which of the two is lower, so both are kept.
int64_t Ceiling() {
  return std::min<int64_t>(CGShieldingWindowLevel(),
                           CGWindowLevelForKey(kCGScreenSaverWindowLevelKey));
}

}  // namespace

int64_t CandidateBaseLevel(std::optional<int32_t> client_level, int64_t popup,
                           int64_t ceiling) {
  if (!client_level) return popup;
  const int64_t base = std::max(popup, int64_t{*client_level} + 1 + kBelow);
  return base + kAbove < ceiling ? base : popup;
}

WindowLevels UsualLevels() { return LevelsFrom(PopupLevel()); }

WindowLevels LevelsForClient(std::optional<int32_t> client_level) {
  return LevelsFrom(CandidateBaseLevel(client_level, PopupLevel(), Ceiling()));
}

}  // namespace mac
}  // namespace renderer
}  // namespace mozc
