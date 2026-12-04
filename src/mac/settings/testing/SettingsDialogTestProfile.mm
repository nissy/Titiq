// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "mac/settings/testing/SettingsDialogTestProfile.h"

#include <algorithm>
#include <string>

#include "config/config_handler.h"

namespace {
using mozc::config::Config;
using mozc::config::ConfigHandler;

constexpr char kBackup[] = "status\tkey\tcommand\nComposition\tF1\tCancel";

Config Profile(NSInteger number, NSInteger keymap = 0) {
  Config profile;
  if (number == 16 || number == 20 || number == 21) {
    profile = ConfigHandler::GetProductDefaultConfig();
  }
  auto add_preset = [&](const char *id, const char *name, const char *table) {
    auto *preset = profile.add_user_roman_table_presets();
    preset->set_id(id);
    preset->set_name(name);
    preset->set_table(table);
  };
  switch (number) {
    case 4: profile.set_appearance_editor_window(Config::APPEARANCE_EDITOR_SUGGESTION); break;
    case 17:
      profile.set_session_keymap(static_cast<Config::SessionKeymap>(keymap));
      profile.set_custom_keymap_table(kBackup);
      break;
    case 18: add_preset("bad", "Invalid", "ka\t\tka\n"); break;
    case 19:
      add_preset("mine", "Original", "# memo\r\nqa\t旧\r\n");
      add_preset("voiced", "が", "a\tあ");
      add_preset("legacy", "  予備  ", "a\tあ");
      break;
    case 20: {
      auto *row = profile.add_english_input_exceptions();
      row->set_input("sample");
      row->set_preferred("Sample");
      row->GetReflection()->MutableUnknownFields(row)->AddVarint(19000, 42);
      break;
    }
    case 24: {
      profile.set_candidate_ruby_font_name("Inherited");
      auto *style = profile.mutable_conversion_status_indicator_style();
      style->set_width(999);
      style->GetReflection()->MutableUnknownFields(style)->AddVarint(19000, 42);
      break;
    }
    case 27: {
      profile.set_external_dictionary_path("/legacy.tsv");
      auto *source = profile.add_external_dictionary_source_options();
      source->set_path("/legacy.tsv");
      source->GetReflection()->MutableUnknownFields(source)->AddVarint(source->kMatchModeFieldNumber, 42);
      break;
    }
  }
  return profile;
}

bool Read(NSData *data, Config *config) {
  return config->ParseFromArray(data.bytes, static_cast<int>(data.length));
}

NSString *String(const std::string &value) {
  return [[NSString alloc] initWithBytes:value.data() length:value.size() encoding:NSUTF8StringEncoding];
}
}  // namespace

BOOL MKInstallDialogProfile(NSInteger number, NSInteger keymap) {
  return ConfigHandler::SetConfig(Profile(number, keymap));
}

NSInteger MKDialogSettingsCategory(NSData *data) {
  Config profile;
  return Read(data, &profile) ? static_cast<NSInteger>(profile.settings_dialog_category()) : -1;
}

NSInteger MKDialogAppearanceWindow(NSData *data) {
  Config profile;
  return Read(data, &profile) ? static_cast<NSInteger>(profile.appearance_editor_window()) : -1;
}

NSDictionary<NSString *, id> *MKDialogRoman(NSData *data) {
  Config profile;
  if (!Read(data, &profile)) return @{};
  NSMutableArray *rows = [NSMutableArray array];
  for (const auto &preset : profile.user_roman_table_presets()) {
    [rows addObject:@{@"id": String(preset.id()), @"name": String(preset.name()), @"table": String(preset.table())}];
  }
  return @{@"id": String(profile.roman_table_preset_id()), @"table": String(profile.custom_roman_table()), @"presets": rows};
}

BOOL MKDialogMatchesKeymap(NSData *data, NSInteger preset) {
  Config profile;
  return Read(data, &profile) && profile.session_keymap() == preset && profile.custom_keymap_table() == kBackup;
}

BOOL MKDialogMatchesEnglishEdit(NSData *data) {
  Config profile;
  if (!Read(data, &profile)) return NO;
  auto expected = Profile(20);
  auto *row = expected.mutable_english_input_exceptions(expected.english_input_exceptions_size() - 1);
  row->set_preferred("SAMPLE");
  for (const auto &candidate : profile.english_input_exceptions()) {
    if (candidate.input() == "sample") return candidate.SerializeAsString() == row->SerializeAsString();
  }
  return NO;
}

BOOL MKDialogSuppressesEnglishInput(NSData *data, NSString *input) {
  Config profile;
  if (!Read(data, &profile)) return NO;
  const auto &ids = profile.suppressed_english_preset_ids();
  if (std::find(ids.begin(), ids.end(), input.UTF8String) == ids.end()) return NO;
  for (const auto &row : profile.english_input_exceptions()) if (row.input() == input.UTF8String) return NO;
  return YES;
}

BOOL MKDialogMatchesFontEdit(NSData *data, BOOL editedHeight) {
  Config profile;
  if (!Read(data, &profile) || profile.has_candidate_ruby_font_name() ||
      !profile.has_candidate_window_font_name() || !profile.candidate_window_font_name().empty() ||
      !profile.has_suggest_window_font_name() || profile.suggest_window_font_name() != "Inherited" ||
      !profile.has_ruby_window_font_name() || profile.ruby_window_font_name() != "Inherited") return NO;
  auto expected = Profile(24);
  if (editedHeight) expected.mutable_conversion_status_indicator_style()->set_height(13);
  return profile.conversion_status_indicator_style().SerializeAsString() ==
         expected.conversion_status_indicator_style().SerializeAsString();
}

BOOL MKDialogExplicitIndicator(NSData *data) {
  Config profile;
  return Read(data, &profile) && profile.indicator_preset_explicitly_custom();
}

BOOL MKDialogMatchesSourceRename(NSData *data) {
  Config profile;
  if (!Read(data, &profile) || profile.external_dictionary_source_options_size() != 1) return NO;
  auto expected = Profile(27);
  expected.mutable_external_dictionary_source_options(0)->set_display_name("New name");
  return profile.external_dictionary_source_options(0).SerializeAsString() ==
         expected.external_dictionary_source_options(0).SerializeAsString();
}
