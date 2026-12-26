// Copyright 2026
// Licensed under the same terms as Mozc.

#include "mac/zenz_context_acquisition.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <vector>

namespace mozc::mac {
namespace {

constexpr uint32_t kMaxZenzContextRequestLength = 128;
constexpr size_t kMaxUtf16CodeUnitsPerUnicodeCharacter = 2;
constexpr size_t kNativeAcquisitionPadding = 1;

size_t GetNativeUtf16Budget(uint32_t requested_characters) {
  const uint32_t clamped =
      std::min(requested_characters, kMaxZenzContextRequestLength);
  return static_cast<size_t>(clamped) *
             kMaxUtf16CodeUnitsPerUnicodeCharacter +
         kNativeAcquisitionPadding;
}

}  // namespace

size_t GetPrecedingReadUtf16Units(const uint32_t zenz_characters) {
  if (zenz_characters == 0) {
    return kMozcPrecedingUtf16Units;
  }
  return std::max(kMozcPrecedingUtf16Units,
                  GetNativeUtf16Budget(zenz_characters));
}

std::vector<ZenzContextNativeRange> PlanPrecedingReads(
    const size_t selection_location, const size_t units) {
  std::vector<ZenzContextNativeRange> reads;
  if (selection_location == 0 || units == 0) {
    return reads;
  }
  const size_t first = std::min(selection_location, units);
  reads.push_back({.location = selection_location - first, .length = first});
  if (first > kWebViewPrecedingUtf16Units) {
    reads.push_back(
        {.location = selection_location - kWebViewPrecedingUtf16Units,
         .length = kWebViewPrecedingUtf16Units});
  }
  return reads;
}

}  // namespace mozc::mac
