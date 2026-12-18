// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "mac/swift_input/RendererLayout.h"

namespace titiq {

void FollowEdit(LayoutMemory &memory, std::optional<uint64_t> edit,
                std::optional<uint32_t> held) {
  if (edit && memory.edit == edit) {
    if (held && memory.held != *held) {
      memory.readingLeft.reset();
      memory.held = *held;
    }
    return;
  }
  memory.edit = edit;
  memory.held = held.value_or(0);
  memory.vertical.reset();
  // A reading's left edge belongs to its edit too.
  memory.readingLeft.reset();
}

size_t UTF16Offset(std::u16string_view text, uint32_t points) {
  size_t index = 0;
  for (uint32_t n = 0; n < points && index < text.size(); ++n) {
    const char16_t unit = text[index];
    index += unit >= 0xD800 && unit <= 0xDBFF && index + 1 < text.size() ? 2 : 1;
  }
  return index;
}

bool RangeCovers(uint64_t target, uint64_t location, uint64_t length, uint64_t not_found) {
  return location != not_found && location <= target && target - location < length;
}

bool IsVertical(const LayoutMemory &memory, std::optional<uint64_t> edit) {
  return edit && memory.edit == edit && memory.vertical == true;
}

void Withdraw(LayoutMemory &memory) {
  memory.anchor.reset();
  memory.readingLeft.reset();
}

bool ComposeLayout(const LayoutMeasures &measures, bool reading,
                   mozc::commands::RendererCommand &command, LayoutMemory &memory) {
  if (measures.line) {
    const LineMeasure &line = *measures.line;
    *command.mutable_preedit_rectangle() = line.box;
    memory.anchor = line.box;
    // The line at the candidate position states the direction. The ruby's
    // line is used only when that line states none.
    const std::optional<bool> stated =
        line.vertical ? line.vertical : (reading && measures.ruby ? measures.ruby->vertical : std::nullopt);
    if (stated) memory.vertical = stated;
    if (reading && measures.ruby) {
      *command.mutable_ruby_preedit_rectangle() = measures.ruby->box;
    }
    if (measures.span) *command.mutable_conversion_status_preedit_bounds() = *measures.span;
    if (measures.correction) *command.mutable_correction_rectangle() = *measures.correction;
    if (reading) {
      memory.readingLeft = line.box.left();
    } else {
      memory.readingLeft.reset();
    }
  } else if (memory.anchor) {
    *command.mutable_preedit_rectangle() = *memory.anchor;
    if (!reading) memory.readingLeft.reset();
  } else {
    return false;
  }
  if (memory.vertical) {
    command.mutable_application_info()->mutable_composition_target()->set_vertical_writing(
        *memory.vertical);
  }
  return true;
}

}  // namespace titiq
