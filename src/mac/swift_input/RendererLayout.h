// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SWIFT_INPUT_RENDERER_LAYOUT_H_
#define MOZC_MAC_SWIFT_INPUT_RENDERER_LAYOUT_H_

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string_view>

#include "protocol/renderer_command.pb.h"

namespace titiq {

using Rectangle = mozc::commands::RendererCommand::Rectangle;

// One line rectangle the application reported, and its writing direction
// when the application stated one (#259).
struct LineMeasure {
  Rectangle box;
  std::optional<bool> vertical;
};

// What the application answered for one display. Each query is optional.
// The caller measures the ruby, the word bounds and the correction only
// after the line itself was measured.
struct LayoutMeasures {
  std::optional<LineMeasure> line;
  std::optional<LineMeasure> ruby;
  std::optional<Rectangle> span;
  std::optional<Rectangle> correction;
};

// What the renderer bridge keeps between displays.
struct LayoutMemory {
  // The last measured line while the window is shown (#260).
  std::optional<Rectangle> anchor;
  std::optional<int32_t> readingLeft;
  // A stated direction belongs to one edit. No edit is never the same edit.
  std::optional<uint64_t> edit;
  std::optional<bool> vertical;
  // Units of the mark ahead of the preedit (#211). The reading starts
  // after them, so a change forgets the reading's left edge.
  uint32_t held = 0;
};

// A display or a hide for an edit, or for no edit. A different edit, or
// none, forgets the direction and the reading's left edge of the previous one.
// `held` is given by a display; a hide leaves it as it was.
void FollowEdit(LayoutMemory &memory, std::optional<uint64_t> edit,
                std::optional<uint32_t> held = std::nullopt);

// The converter counts a candidate position in code points (Util::CharsLen
// in engine_converter.cc); the client counts UTF-16 units. Returns the
// UTF-16 offset of `points` code points into `text`, at most its length.
size_t UTF16Offset(std::u16string_view text, uint32_t points);

// Whether the range an application answered for a rectangle
// (firstRectForCharacterRange:actualRange:) holds the character at `target`
// (#282). An application may widen it, e.g. to a composed character
// (NSTextInputClient.h). A location of `not_found` (NSNotFound) is no answer,
// as for reading text (HostCalls.mm), and a rectangle without one is not used.
bool RangeCovers(uint64_t target, uint64_t location, uint64_t length, uint64_t not_found);

// The direction to send with a request for this edit.
bool IsVertical(const LayoutMemory &memory, std::optional<uint64_t> edit);

// The window is no longer shown. Its position is not carried to the next
// display, but the edit keeps its direction.
void Withdraw(LayoutMemory &memory);

// Fill the command's geometry from the measures. When the line could not be
// measured, a shown window stays at its last line, without the word bounds,
// the ruby or the correction measured for an earlier spelling. Returns false
// when nothing can be shown. The direction is written only when known;
// otherwise the renderer infers it from the shape.
bool ComposeLayout(const LayoutMeasures &measures, bool reading,
                   mozc::commands::RendererCommand &command, LayoutMemory &memory);

}  // namespace titiq

#endif  // MOZC_MAC_SWIFT_INPUT_RENDERER_LAYOUT_H_
