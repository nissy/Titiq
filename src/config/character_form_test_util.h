// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_CONFIG_CHARACTER_FORM_TEST_UTIL_H_
#define MOZC_CONFIG_CHARACTER_FORM_TEST_UTIL_H_

#include "config/character_form_manager.h"
#include "protocol/config.pb.h"

namespace mozc {
namespace config {

// The default types alphabet and digits half-width. Upstream Mozc's default
// typed them full-width while composing and kept the last form chosen in
// conversion. Tests of the width machinery itself (width conversion, the
// last form, variants) were written against that default; these helpers put
// it back for them.

// Sets the alphabet ("A") and digit ("0") groups of `config` to full width
// while composing and the last form in conversion.
void SetFullWidthAlphanumericRules(Config* config);

// The same for the rules `manager` holds now, for example right after
// SetDefaultRule().
void SetFullWidthAlphanumericRules(CharacterFormManager* manager);

// Sets the shared CharacterFormManager to the default rules with full-width
// alphabet and digits for its lifetime, and back to the default rules after.
class ScopedFullWidthAlphanumericRules {
 public:
  ScopedFullWidthAlphanumericRules();
  ScopedFullWidthAlphanumericRules(const ScopedFullWidthAlphanumericRules&) =
      delete;
  ScopedFullWidthAlphanumericRules& operator=(
      const ScopedFullWidthAlphanumericRules&) = delete;
  ~ScopedFullWidthAlphanumericRules();
};

}  // namespace config
}  // namespace mozc

#endif  // MOZC_CONFIG_CHARACTER_FORM_TEST_UTIL_H_
