// Copyright 2026
// Licensed under the same terms as Mozc.

#ifndef MOZC_MAC_ZENZ_CONTEXT_ACQUISITION_H_
#define MOZC_MAC_ZENZ_CONTEXT_ACQUISITION_H_

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>

namespace mozc::mac {

// A range expressed in the native UTF-16 code-unit coordinate system used by
// NSString and IMKTextInput.
struct ZenzContextNativeRange {
  size_t location = 0;
  size_t length = 0;
};

// Converts the semantic Unicode-character budget from the server into a
// bounded UTF-16 native range before the current selection.
//
// The selected text itself is intentionally excluded: the range ends at
// selection_location. A zero-length range is valid at a document boundary or
// for a zero request. Invalid selection coordinates return std::nullopt.
std::optional<ZenzContextNativeRange> GetZenzPrecedingNativeRange(
    size_t document_length, size_t selection_location, size_t selection_length,
    uint32_t preceding_length);

// Trims UTF-8 text by Unicode character count without splitting a character,
// keeping the end.
std::string TakeTrailingZenzContextCharacters(std::string_view text,
                                              size_t max_characters);

}  // namespace mozc::mac

#endif  // MOZC_MAC_ZENZ_CONTEXT_ACQUISITION_H_
