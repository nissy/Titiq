// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "config/character_form_test_util.h"

#include "config/character_form_manager.h"
#include "protocol/config.pb.h"

namespace mozc {
namespace config {

void SetFullWidthAlphanumericRules(Config* config) {
  for (Config::CharacterFormRule& rule :
       *config->mutable_character_form_rules()) {
    if (rule.group() == "A" || rule.group() == "0") {
      rule.set_preedit_character_form(Config::FULL_WIDTH);
      rule.set_conversion_character_form(Config::LAST_FORM);
    }
  }
}

void SetFullWidthAlphanumericRules(CharacterFormManager* manager) {
  for (const char* group : {"A", "0"}) {
    manager->AddPreeditRule(group, Config::FULL_WIDTH);
    manager->AddConversionRule(group, Config::LAST_FORM);
  }
}

ScopedFullWidthAlphanumericRules::ScopedFullWidthAlphanumericRules() {
  CharacterFormManager* manager =
      CharacterFormManager::GetCharacterFormManager();
  manager->SetDefaultRule();
  SetFullWidthAlphanumericRules(manager);
}

ScopedFullWidthAlphanumericRules::~ScopedFullWidthAlphanumericRules() {
  CharacterFormManager::GetCharacterFormManager()->SetDefaultRule();
}

}  // namespace config
}  // namespace mozc
