// Copyright 2026, Titiq authors.
// All rights reserved.

#ifndef MOZC_RENDERER_MAC_MAC_WINDOW_LEVELS_H_
#define MOZC_RENDERER_MAC_MAC_WINDOW_LEVELS_H_

#include <cstdint>
#include <optional>

namespace mozc {
namespace renderer {
namespace mac {

// The levels of every renderer panel, from one base: the candidate window.
// Shadows stay under every body, the information list under the candidates,
// and the cascading, correction and ruby windows above them.
//
// The levels are decided here, in the renderer, and nowhere else: the input
// side only reports the client's level (RendererCommand ApplicationInfo
// client_window_level). The Swift input cannot hold this rule, because the
// bridge that sends the command sits under it (#282).
struct WindowLevels {
  int64_t shadow;
  int64_t infolist;
  int64_t candidate;
  int64_t cascading;
  int64_t correction;
  int64_t ruby;

  bool operator==(const WindowLevels &) const = default;
};

// The levels used when the client's level is unknown or low: the candidate
// window at NSPopUpMenuWindowLevel.
WindowLevels UsualLevels();

// The levels for a client window at `client_level` (IMKTextInput windowLevel;
// nullopt when unknown).
WindowLevels LevelsForClient(std::optional<int32_t> client_level);

// The rule of LevelsForClient, with the system levels given:
// - The candidate window stays at `popup` while the whole stack, shadows
//   included, is above the client (a client below popup - 2), so the menu
//   bar and the Dock never cover the candidates.
// - For a client at popup - 2 or higher, the whole stack goes just above it: the lowest shadow at the client's level + 1, as the SDK
//   advises (IMKInputSession.h windowLevel).
// - If the top panel would reach `ceiling`, `popup` is used: the candidates
//   never cover a screen saver or a display capture.
int64_t CandidateBaseLevel(std::optional<int32_t> client_level, int64_t popup,
                           int64_t ceiling);

}  // namespace mac
}  // namespace renderer
}  // namespace mozc

#endif  // MOZC_RENDERER_MAC_MAC_WINDOW_LEVELS_H_
