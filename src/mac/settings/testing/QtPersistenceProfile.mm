// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "mac/settings/testing/QtPersistenceProfile.h"

#include <memory>
#include <string>

#include "base/system_util.h"
#include "client/client.h"
#include "config/config_handler.h"

namespace {
using mozc::config::Config;
using mozc::config::ConfigHandler;

Config::CharacterFormRule LegacyForm() {
  Config::CharacterFormRule rule;
  rule.set_group("Numbers");
  rule.set_preedit_character_form(Config::NO_CONVERSION);
  rule.GetReflection()->MutableUnknownFields(&rule)->AddVarint(19000, 41);
  return rule;
}
}  // namespace

BOOL MKInstallQtLegacyProfile() {
  Config profile;
  profile.set_settings_dialog_category(Config::SETTINGS_SUGGESTIONS);
  profile.set_suggestions_size(16);
  profile.set_zenz_live_correction_profile(std::string(135, 'a'));
  profile.set_candidate_ruby_font_name("Legacy font");
  profile.set_enable_external_dictionary(true);
  *profile.add_character_form_rules() = LegacyForm();
  return ConfigHandler::SetConfig(profile);
}

BOOL MKQtCharacterFormMatches(NSData *data, BOOL converted) {
  Config profile;
  if (!profile.ParseFromArray(data.bytes, static_cast<int>(data.length)) ||
      profile.character_form_rules_size() != 1) return NO;
  auto expected = LegacyForm();
  if (converted) expected.set_conversion_character_form(Config::HALF_WIDTH);
  return profile.character_form_rules(0).SerializeAsString() == expected.SerializeAsString();
}

BOOL MKAddQtLegacySourceName(NSString *name) {
  Config profile = ConfigHandler::GetCopiedConfig();
  if (profile.external_dictionary_path().empty() || !profile.external_dictionary_paths().empty() ||
      !profile.external_dictionary_source_options().empty()) return NO;
  auto *source = profile.add_external_dictionary_source_options();
  source->set_path(profile.external_dictionary_path());
  source->set_display_name(name.UTF8String);
  return ConfigHandler::SetConfig(profile);
}


namespace {

NSData *Bytes(const Config &config) {
  const std::string bytes = config.SerializeAsString();
  return [NSData dataWithBytes:bytes.data() length:bytes.size()];
}
class QtLocalClient final : public mozc::client::Client {
 public:
  bool CheckVersionOrRestartServer() override { return true; }
  bool GetConfig(Config *config) override {
    *config = ConfigHandler::GetCopiedConfig();
    return true;
  }
  mozc::commands::Output::ConfigUpdateResult CompareAndSetConfig(
      const Config &expected, const Config &requested, Config *saved) override {
    return CompareAndSetConfig(expected, requested, saved, false, false);
  }
  mozc::commands::Output::ConfigUpdateResult CompareAndSetConfig(
      const Config &expected, const Config &requested, Config *saved,
      bool migrate_history, bool recover_config) override {
    using Output = mozc::commands::Output;
    switch (ConfigHandler::CompareAndSetConfig(expected, requested, saved,
                                               migrate_history, recover_config)) {
      case ConfigHandler::UpdateResult::kSuccess: return Output::CONFIG_UPDATE_SUCCESS;
      case ConfigHandler::UpdateResult::kConflict: return Output::CONFIG_UPDATE_CONFLICT;
      default: return Output::CONFIG_UPDATE_FAILED;
    }
  }
};
class QtLocalFactory final : public mozc::client::ClientFactoryInterface {
 public:
  std::unique_ptr<mozc::client::ClientInterface> NewClient() override {
    return std::make_unique<QtLocalClient>();
  }
};
QtLocalFactory factory;
}  // namespace

BOOL MKBeginQtCase(NSInteger number, NSString *directory) {
  mozc::SystemUtil::SetUserProfileDirectory(directory.fileSystemRepresentation);
  ConfigHandler::Reload();
  mozc::client::ClientFactory::SetClientFactory(&factory);
  Config profile;
  switch (number) {
    case 1:
      profile.set_suggestions_size(16);
      profile.set_zenz_live_correction_profile(std::string(135, 'a'));
      profile.set_external_dictionary_path("/legacy.tsv");
      profile.set_enable_external_dictionary(true);
      profile.set_candidate_ruby_font_name("Legacy font");
      break;
    case 2: break;
    case 158:
      profile.set_use_history_suggest(false);
      profile.set_settings_dialog_category(Config::SETTINGS_DICTIONARY);
      break;
    case 3: profile.set_external_dictionary_path("/legacy.tsv"); break;
    case 5: *profile.add_character_form_rules() = LegacyForm(); break;
    case 23: {
      auto *rule = profile.add_character_form_rules();
      rule->set_group("A");
      rule->set_preedit_character_form(Config::NO_CONVERSION);
      break;
    }
    case 26: {
      profile.set_suggestions_size(20);
      profile.set_appearance_editor_window(Config::APPEARANCE_EDITOR_RUBY);
      auto *personal = profile.add_user_roman_table_presets();
      personal->set_id("saved");
      personal->set_name("Saved");
      personal->set_table("ka\tか");
      break;
    }
    case 29: case 33: return YES;  // Qt's fixture only reloads the new profile.
    case 31: profile.set_enable_external_dictionary(true); break;
    case 32:
      profile = ConfigHandler::GetCopiedConfig();
      profile.set_use_auto_conversion(true);
      profile.set_auto_conversion_key((1u << 24) | Config::AUTO_CONVERSION_QUESTION_MARK);
      profile.set_direct_commit_key((1u << 24) | Config::DIRECT_COMMIT_MIDDLE_DOT);
      break;
    default: return NO;
  }
  return ConfigHandler::SetConfig(profile);
}
void MKEndQtCase() { mozc::client::ClientFactory::SetClientFactory(nullptr); }
NSData *MKQtConfig() { return Bytes(ConfigHandler::GetCopiedConfig()); }
void MKReloadQtConfig() { ConfigHandler::Reload(); }
BOOL MKStoreQtConfig(NSData *data) {
  Config config;
  return config.ParseFromArray(data.bytes, static_cast<int>(data.length)) && ConfigHandler::SetConfig(config);
}
BOOL MKQtHasField(NSData *data, NSString *field) {
  Config config;
  if (!config.ParseFromArray(data.bytes, static_cast<int>(data.length))) return NO;
  const auto *descriptor = Config::descriptor()->FindFieldByName(field.UTF8String);
  return descriptor && config.GetReflection()->HasField(config, descriptor);
}
NSDictionary<NSString *, id> *MKQtObservedFields(NSData *data) {
  Config config;
  if (!config.ParseFromArray(data.bytes, static_cast<int>(data.length))) return nil;
  return @{
    @"suggestions_size": @(config.suggestions_size()),
    @"zenz_live_correction_profile": @(config.zenz_live_correction_profile().c_str()),
    @"external_dictionary_path": @(config.external_dictionary_path().c_str()),
    @"external_dictionary_paths_size": @(config.external_dictionary_paths_size()),
    @"auto_history_suggest": @(config.auto_history_suggest()),
    @"use_auto_conversion": @(config.use_auto_conversion()),
    @"use_direct_commit": @(config.use_direct_commit()),
    @"auto_conversion_key": @(config.auto_conversion_key()),
    @"direct_commit_key": @(config.direct_commit_key()),
  };
}
NSData *MKQtWithHistoryDisplay(NSData *data, BOOL history) {
  Config config;
  if (!config.ParseFromArray(data.bytes, static_cast<int>(data.length))) return nil;
  config.set_auto_history_suggest(history);
  return Bytes(config);
}
BOOL MKQtSetSuggestionCount(int count) {
  auto config = ConfigHandler::GetCopiedConfig();
  config.set_suggestions_size(count);
  return ConfigHandler::SetConfig(config);
}
BOOL MKQtRenameFirstSource(NSString *name) {
  auto config = ConfigHandler::GetCopiedConfig();
  if (config.external_dictionary_source_options_size() != 1) return NO;
  config.mutable_external_dictionary_source_options(0)->set_display_name(name.UTF8String);
  return ConfigHandler::SetConfig(config);
}
BOOL MKQtSetExternalEnabled(BOOL enabled) {
  auto config = ConfigHandler::GetCopiedConfig();
  config.set_enable_external_dictionary(enabled);
  return ConfigHandler::SetConfig(config);
}
BOOL MKQtRemoveLegacySources() {
  auto config = ConfigHandler::GetCopiedConfig();
  config.clear_external_dictionary_path();
  config.clear_external_dictionary_source_options();
  return ConfigHandler::SetConfig(config);
}
