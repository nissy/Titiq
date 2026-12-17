// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "mac/swift_input/RendererLayout.h"

namespace titiq {

void FollowEdit(LayoutMemory &memory, std::optional<uint64_t> edit) {
  if (edit && memory.edit == edit) return;
  memory.edit = edit;
  memory.vertical.reset();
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
    if (line.vertical) memory.vertical = line.vertical;
    if (reading && measures.ruby) {
      *command.mutable_ruby_preedit_rectangle() = measures.ruby->box;
      if (measures.ruby->vertical) memory.vertical = measures.ruby->vertical;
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
