// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_RENDERER_MAC_LIVE_READING_H_
#define MOZC_RENDERER_MAC_LIVE_READING_H_

#import <Foundation/Foundation.h>

#include <string>
#include <vector>

#include "protocol/commands.pb.h"

namespace mozc::renderer::mac {
struct LiveReading {
  std::string text;
  std::vector<NSRange> highlights;  // UTF-16 offsets in the entire ruby.
  NSString* detail = nil;
};

// Native live conversion is materialized with the caret at the end. An
// earlier corrected segment stays highlighted but no longer owns the popover.
const commands::Preedit::Segment* ActiveLiveCorrection(const commands::Output& output);
LiveReading BuildLiveReading(const commands::Output& output);
}  // namespace mozc::renderer::mac
#endif  // MOZC_RENDERER_MAC_LIVE_READING_H_
