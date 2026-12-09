#include "session/zenz_output_validator.h"

#include <algorithm>
#include <cstddef>
#include <string>
#include <vector>

#include "absl/strings/match.h"
#include "absl/strings/string_view.h"

namespace mozc {
namespace session {
namespace {

bool DecodeOneUtf8(absl::string_view input, size_t* index, char32_t* cp) {
  if (*index >= input.size()) {
    return false;
  }

  const unsigned char c0 = static_cast<unsigned char>(input[*index]);

  if (c0 < 0x80) {
    *cp = c0;
    ++(*index);
    return true;
  }

  if ((c0 & 0xE0) == 0xC0) {
    if (*index + 1 >= input.size()) return false;
    const unsigned char c1 = static_cast<unsigned char>(input[*index + 1]);
    if ((c1 & 0xC0) != 0x80) return false;
    *cp = ((c0 & 0x1F) << 6) | (c1 & 0x3F);
    *index += 2;
    return true;
  }

  if ((c0 & 0xF0) == 0xE0) {
    if (*index + 2 >= input.size()) return false;
    const unsigned char c1 = static_cast<unsigned char>(input[*index + 1]);
    const unsigned char c2 = static_cast<unsigned char>(input[*index + 2]);
    if ((c1 & 0xC0) != 0x80 || (c2 & 0xC0) != 0x80) return false;
    *cp = ((c0 & 0x0F) << 12) |
          ((c1 & 0x3F) << 6) |
          (c2 & 0x3F);
    *index += 3;
    return true;
  }

  if ((c0 & 0xF8) == 0xF0) {
    if (*index + 3 >= input.size()) return false;
    const unsigned char c1 = static_cast<unsigned char>(input[*index + 1]);
    const unsigned char c2 = static_cast<unsigned char>(input[*index + 2]);
    const unsigned char c3 = static_cast<unsigned char>(input[*index + 3]);
    if ((c1 & 0xC0) != 0x80 ||
        (c2 & 0xC0) != 0x80 ||
        (c3 & 0xC0) != 0x80) {
      return false;
    }
    *cp = ((c0 & 0x07) << 18) |
          ((c1 & 0x3F) << 12) |
          ((c2 & 0x3F) << 6) |
          (c3 & 0x3F);
    *index += 4;
    return true;
  }

  return false;
}

struct Utf8CharForSymbolRestore {
  char32_t cp = 0;
  std::string bytes;
};

std::vector<Utf8CharForSymbolRestore> SplitUtf8ForSymbolRestore(
    absl::string_view text) {
  std::vector<Utf8CharForSymbolRestore> chars;
  size_t index = 0;
  while (index < text.size()) {
    const size_t begin = index;
    char32_t cp = 0;
    if (!DecodeOneUtf8(text, &index, &cp)) {
      return {};
    }
    chars.push_back({cp, std::string(text.substr(begin, index - begin))});
  }
  return chars;
}

int FindSymbolStyleVariantIndex(char32_t cp,
                                const std::vector<char32_t>& variants) {
  for (size_t i = 0; i < variants.size(); ++i) {
    if (variants[i] == cp) {
      return static_cast<int>(i);
    }
  }
  return -1;
}

bool IsAsciiTokenCharForSymbolRestore(char32_t cp) {
  if (cp > 0x7F) {
    return false;
  }

  return (U'0' <= cp && cp <= U'9') ||
         (U'A' <= cp && cp <= U'Z') ||
         (U'a' <= cp && cp <= U'z') ||
         cp == U'_' || cp == U'-' || cp == U'.' || cp == U'+' ||
         cp == U'#' || cp == U'/' || cp == U'\\';
}

bool HasAsciiTokenNeighborForSymbolRestore(
    const std::vector<Utf8CharForSymbolRestore>& chars, size_t index) {
  if (index > 0 && IsAsciiTokenCharForSymbolRestore(chars[index - 1].cp)) {
    return true;
  }
  if (index + 1 < chars.size() &&
      IsAsciiTokenCharForSymbolRestore(chars[index + 1].cp)) {
    return true;
  }
  return false;
}

std::string FirstSymbolVariantBytes(
    const std::vector<Utf8CharForSymbolRestore>& chars, char32_t target) {
  for (const Utf8CharForSymbolRestore& ch : chars) {
    if (ch.cp == target) {
      return ch.bytes;
    }
  }
  return {};
}

bool ContainsAnySymbolStyleVariant(absl::string_view text,
                                   const std::vector<char32_t>& variants) {
  size_t index = 0;
  while (index < text.size()) {
    char32_t cp = 0;
    if (!DecodeOneUtf8(text, &index, &cp)) {
      return false;
    }
    if (FindSymbolStyleVariantIndex(cp, variants) >= 0) {
      return true;
    }
  }
  return false;
}

std::string RestoreSymbolGroupStyle(
    absl::string_view style_source,
    absl::string_view zenz_value,
    const std::vector<char32_t>& variants,
    bool avoid_ascii_token_fallback_when_widening) {
  if (style_source.empty() || zenz_value.empty() || variants.empty()) {
    return std::string(zenz_value);
  }

  const std::vector<Utf8CharForSymbolRestore> source_chars =
      SplitUtf8ForSymbolRestore(style_source);
  const std::vector<Utf8CharForSymbolRestore> zenz_chars =
      SplitUtf8ForSymbolRestore(zenz_value);
  if (source_chars.empty() || zenz_chars.empty()) {
    return std::string(zenz_value);
  }

  std::vector<int> source_counts(variants.size(), 0);
  std::vector<int> zenz_counts(variants.size(), 0);

  for (const Utf8CharForSymbolRestore& ch : source_chars) {
    const int index = FindSymbolStyleVariantIndex(ch.cp, variants);
    if (index >= 0) {
      ++source_counts[index];
    }
  }
  for (const Utf8CharForSymbolRestore& ch : zenz_chars) {
    const int index = FindSymbolStyleVariantIndex(ch.cp, variants);
    if (index >= 0) {
      ++zenz_counts[index];
    }
  }

  int active_source_variant_count = 0;
  for (const int count : source_counts) {
    if (count > 0) {
      ++active_source_variant_count;
    }
  }
  if (active_source_variant_count == 0) {
    return std::string(zenz_value);
  }

  std::vector<int> missing_counts(variants.size(), 0);
  std::vector<int> excess_counts(variants.size(), 0);
  bool needs_restore = false;
  for (size_t i = 0; i < variants.size(); ++i) {
    missing_counts[i] = std::max(0, source_counts[i] - zenz_counts[i]);
    excess_counts[i] = std::max(0, zenz_counts[i] - source_counts[i]);
    needs_restore = needs_restore || missing_counts[i] > 0;
  }
  if (!needs_restore) {
    return std::string(zenz_value);
  }

  std::vector<std::string> default_replacements(variants.size());
  for (size_t i = 0; i < variants.size(); ++i) {
    if (missing_counts[i] > 0) {
      default_replacements[i] =
          FirstSymbolVariantBytes(source_chars, variants[i]);
      if (default_replacements[i].empty()) {
        missing_counts[i] = 0;
      }
    }
  }

  std::string restored;
  restored.reserve(zenz_value.size());
  for (size_t i = 0; i < zenz_chars.size(); ++i) {
    const Utf8CharForSymbolRestore& ch = zenz_chars[i];
    const int current_index =
        FindSymbolStyleVariantIndex(ch.cp, variants);

    int target_index = -1;
    bool positional_restore = false;
    if (current_index >= 0 && i < source_chars.size()) {
      const int source_index =
          FindSymbolStyleVariantIndex(source_chars[i].cp, variants);
      if (source_index >= 0 && source_index != current_index &&
          missing_counts[source_index] > 0) {
        target_index = source_index;
        positional_restore = true;
      }
    }

    if (target_index < 0 && current_index >= 0 &&
        excess_counts[current_index] > 0 && active_source_variant_count == 1) {
      for (size_t j = 0; j < variants.size(); ++j) {
        if (missing_counts[j] <= 0) {
          continue;
        }

        const bool widening_from_ascii =
            ch.cp <= 0x7F && variants[j] > 0x7F;
        if (avoid_ascii_token_fallback_when_widening && widening_from_ascii &&
            HasAsciiTokenNeighborForSymbolRestore(zenz_chars, i)) {
          continue;
        }

        target_index = static_cast<int>(j);
        break;
      }
    }

    if (target_index >= 0) {
      if (positional_restore) {
        restored.append(source_chars[i].bytes);
      } else {
        restored.append(default_replacements[target_index]);
      }
      --missing_counts[target_index];
      if (current_index >= 0 && excess_counts[current_index] > 0) {
        --excess_counts[current_index];
      }
      continue;
    }

    restored.append(ch.bytes);
  }

  return restored;
}

std::string RestoreSymbolGroupStyleFromKeyOrMozc(
    absl::string_view key,
    absl::string_view mozc_value,
    absl::string_view zenz_value,
    const std::vector<char32_t>& variants,
    bool avoid_ascii_token_fallback_when_widening) {
  absl::string_view style_source;
  if (ContainsAnySymbolStyleVariant(key, variants)) {
    style_source = key;
  } else if (ContainsAnySymbolStyleVariant(mozc_value, variants)) {
    style_source = mozc_value;
  } else {
    return std::string(zenz_value);
  }

  return RestoreSymbolGroupStyle(style_source, zenz_value, variants,
                                 avoid_ascii_token_fallback_when_widening);
}

}  // namespace

std::string ZenzOutputValidator::RestoreUserVisibleSymbolStyle(
    absl::string_view key,
    absl::string_view mozc_value,
    absl::string_view zenz_value) {
  std::string restored(zenz_value);

  // Preserve the user's visible orthographic choice.  This is not fullwidth
  // normalization: if the source text used ASCII punctuation, a fullwidth Zenz
  // response is repaired back to ASCII; if the source text used Japanese-width
  // punctuation, an ASCII-normalized Zenz response is repaired back to that
  // source style.
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U'~', U'～', U'〜'},
      /*avoid_ascii_token_fallback_when_widening=*/false);
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U'(', U'（'},
      /*avoid_ascii_token_fallback_when_widening=*/true);
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U')', U'）'},
      /*avoid_ascii_token_fallback_when_widening=*/true);
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U'[', U'［'},
      /*avoid_ascii_token_fallback_when_widening=*/true);
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U']', U'］'},
      /*avoid_ascii_token_fallback_when_widening=*/true);
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U'{', U'｛'},
      /*avoid_ascii_token_fallback_when_widening=*/true);
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U'}', U'｝'},
      /*avoid_ascii_token_fallback_when_widening=*/true);
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U'!', U'！'},
      /*avoid_ascii_token_fallback_when_widening=*/false);
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U'?', U'？'},
      /*avoid_ascii_token_fallback_when_widening=*/false);
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U':', U'：'},
      /*avoid_ascii_token_fallback_when_widening=*/true);
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U';', U'；'},
      /*avoid_ascii_token_fallback_when_widening=*/true);
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U',', U'，'},
      /*avoid_ascii_token_fallback_when_widening=*/true);
  restored = RestoreSymbolGroupStyleFromKeyOrMozc(
      key, mozc_value, restored, {U'.', U'．'},
      /*avoid_ascii_token_fallback_when_widening=*/true);

  return restored;
}

bool ZenzOutputValidator::IsObviousSurfaceTruncation(
    absl::string_view mozc_value, absl::string_view candidate_value) {
  return !mozc_value.empty() && !candidate_value.empty() &&
         candidate_value.size() < mozc_value.size() &&
         (absl::StartsWith(mozc_value, candidate_value) ||
          absl::EndsWith(mozc_value, candidate_value));
}

}  // namespace session
}  // namespace mozc
