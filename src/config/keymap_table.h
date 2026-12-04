// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_CONFIG_KEYMAP_TABLE_H_
#define MOZC_CONFIG_KEYMAP_TABLE_H_

#include <istream>
#include <string>

#include "base/util.h"

namespace mozc::config {

// Old custom tables may start directly with a binding or a comment.
class KeymapTableReader {
 public:
  explicit KeymapTableReader(std::istream& input) : input_(input) {}

  bool Read(std::string& line) {
    while (std::getline(input_, line)) {
      Util::ChopReturns(&line);
      if (first_line_) {
        first_line_ = false;
        line = Util::StripUtf8Bom(line);
        if (line == "status\tkey\tcommand") continue;
      }
      if (!line.empty() && line.front() != '#') return true;
    }
    return false;
  }

 private:
  std::istream& input_;
  bool first_line_ = true;
};

}  // namespace mozc::config
#endif  // MOZC_CONFIG_KEYMAP_TABLE_H_
