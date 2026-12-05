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
  // UTF-16 offsets in the entire ruby: the mistyped kana, struck out, and the
  // corrected kana shown right after them.
  std::vector<NSRange> highlights;
  std::vector<NSRange> insertions;
};

LiveReading BuildLiveReading(const commands::Output& output);
}  // namespace mozc::renderer::mac
#endif  // MOZC_RENDERER_MAC_LIVE_READING_H_
