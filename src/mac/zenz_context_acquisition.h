// Copyright 2026
// Licensed under the same terms as Mozc.

#ifndef MOZC_MAC_ZENZ_CONTEXT_ACQUISITION_H_
#define MOZC_MAC_ZENZ_CONTEXT_ACQUISITION_H_

#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace mozc::mac {

// A range expressed in the native UTF-16 code-unit coordinate system used by
// NSString and IMKTextInput.
struct ZenzContextNativeRange {
  size_t location = 0;
  size_t length = 0;
};

// The text before the cursor is read once when a composition starts, for
// Mozc's own conversion and for Zenz. Applications are not asked how long
// the document is: web views (Safari, Chrome, Electron apps such as VS Code)
// always answer 0 there, although they answer the cursor position and give
// the text. Only the cursor position and the text actually read are used.

// Mozc's own conversion reads this many UTF-16 units before the cursor.
inline constexpr size_t kMozcPrecedingUtf16Units = 20;

// Chromium keeps only this many UTF-16 units around the selection, and gives
// nothing at all for a longer range (kExtraCharsBeforeAndAfterSelection).
inline constexpr size_t kWebViewPrecedingUtf16Units = 100;

// How many UTF-16 units to read before the cursor: Mozc's own units, or what
// |zenz_characters| Unicode characters can take, whichever is more. The Zenz
// request is clamped to 128 characters.
size_t GetPrecedingReadUtf16Units(uint32_t zenz_characters);

// The ranges to read before a cursor at |selection_location|, in order, until
// one of them gives text: |units| before the cursor (fewer at the start of
// the text), then, when that is longer, kWebViewPrecedingUtf16Units. Empty
// when the cursor is at position 0: the application says there is nothing
// before it.
std::vector<ZenzContextNativeRange> PlanPrecedingReads(
    size_t selection_location, size_t units);

// Trims UTF-8 text by Unicode character count without splitting a character,
// keeping the end.
std::string TakeTrailingZenzContextCharacters(std::string_view text,
                                              size_t max_characters);

}  // namespace mozc::mac

#endif  // MOZC_MAC_ZENZ_CONTEXT_ACQUISITION_H_
