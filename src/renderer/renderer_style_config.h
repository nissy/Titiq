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

#ifndef MOZC_RENDERER_RENDERER_STYLE_CONFIG_H_
#define MOZC_RENDERER_RENDERER_STYLE_CONFIG_H_

#include <memory>
#include <optional>

#include "renderer/renderer_color_theme.h"
#include "renderer/renderer_style_handler.h"

namespace mozc {
namespace renderer {

struct RendererWindowStyles {
  RendererStyle candidate;
  RendererStyle suggestion;
  RendererStyleHandler::RubyWindowStyle ruby;
  uint32_t candidate_radius;
  uint32_t suggestion_radius;
  RendererStyleHandler::CandidateWindowEffectStyle candidate_effect;
  RendererStyleHandler::CandidateWindowEffectStyle suggestion_effect;
};

// Resolve a snapshot without reading or publishing process-wide settings.
RendererWindowStyles ResolveRendererWindowStyles(
    const config::Config& config, std::optional<SystemColorTheme> platform_theme);

// macOS draws every input display as one panel with one fixed design. Of the
// appearance settings only the color theme, the font (the candidate window's
// fields) and the font size (input_panel_font_size) remain: this returns
// |stored| with every other window given those, and every other
// appearance field put back to the design's value, so the renderer reads one
// consistent set whatever an older profile holds. A display follows its
// feature: the reading and the correction detail are always shown, and the
// conversion status is shown while Zenz live correction is on.
config::Config ApplyInputPanelDesign(const config::Config& stored);

// The font sizes, in points, the panel is offered in, and the one |points|
// stands for: the nearest, the larger one of two equally near.
inline constexpr uint32_t kInputPanelFontSizes[] = {11, 12, 13, 14, 16, 18, 20, 24};
uint32_t SnapInputPanelFontSize(uint32_t points);

// The shared config as the renderer of this platform reads it: on macOS
// through ApplyInputPanelDesign, elsewhere as stored.
std::shared_ptr<const config::Config> GetRendererConfig();

// Use the platform-supplied appearance when AUTO is selected.
void UpdateRendererStyleFromConfig(SystemColorTheme system_color_theme);
void UpdateRendererStyleFromConfig();

}  // namespace renderer
}  // namespace mozc

#endif  // MOZC_RENDERER_RENDERER_STYLE_CONFIG_H_
