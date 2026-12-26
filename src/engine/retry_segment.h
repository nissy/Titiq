// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// What the retry key (another text of the same reading) needs to know of a
// conversion.

#ifndef MOZC_ENGINE_RETRY_SEGMENT_H_
#define MOZC_ENGINE_RETRY_SEGMENT_H_

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace mozc {
namespace engine {

// Another word with the reading of the word shown.
struct RetryAlternative {
  std::string value;
  int32_t cost = 0;
  // The number of raw segments it covers.
  size_t span = 1;
  // From the user's dictionary, or first for what the user chose before.
  bool own = false;

  bool operator==(const RetryAlternative&) const = default;
};

// One raw segment of the conversion. A word that covers several is told by
// the first of them; the others hold what they show without that word.
struct RetrySegment {
  std::string key;
  std::string value;
  // 0 where the word brought none.
  int32_t cost = 0;
  size_t span = 1;
  // The user chose the word (from the list, or its kind of characters), or
  // the width of its digits follows such a choice: it is not replaced.
  bool fixed = false;
  bool focused = false;
  // What the word is read as: the corrected reading, where it corrects one.
  // Empty in the segments under a word that covers several.
  std::string reading;
  std::vector<RetryAlternative> alternatives;

  bool operator==(const RetrySegment&) const = default;
};

struct RetryReplacement {
  size_t segment = 0;
  std::string value;
  size_t span = 1;

  bool operator==(const RetryReplacement&) const = default;
};

// The text of another reading, or with another particle, in the place of some
// raw segments.
struct RetryReadingChange {
  size_t segment = 0;
  size_t span = 1;
  // The reading typed, and the one meant.
  std::string source;
  std::string reading;
  std::string value;
  // Only a particle is another: the list does not call it a typing error.
  bool particle = false;

  bool operator==(const RetryReadingChange&) const = default;
};

}  // namespace engine
}  // namespace mozc

#endif  // MOZC_ENGINE_RETRY_SEGMENT_H_
