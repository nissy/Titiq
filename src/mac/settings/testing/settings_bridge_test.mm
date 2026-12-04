// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "mac/settings/SettingsBridge.h"
#import "mac/settings/testing/SettingsSession.h"
#include "config/config_handler.h"
#include <fstream>
#include <string>
#include "google/protobuf/util/message_differencer.h"
#include "protocol/config.pb.h"
#include "protocol/user_dictionary_storage.pb.h"
#include "testing/gunit.h"

namespace {
using mozc::config::Config;

bool ReadSettings(NSString* path, Config* config) {
  std::ifstream file(path.fileSystemRepresentation, std::ios::binary);
  return file.is_open() && file.peek() != std::ifstream::traits_type::eof() &&
         config->ParseFromIstream(&file);
}

void ExpectSavedSettings(NSString* path, const Config& expected) {
  Config actual;
  ASSERT_TRUE(ReadSettings(path, &actual));
  google::protobuf::util::MessageDifferencer comparison;
  comparison.IgnoreField(mozc::config::GeneralConfig::descriptor()->FindFieldByName("last_modified_time"));
  std::string differences;
  comparison.ReportDifferencesToString(&differences);
  EXPECT_TRUE(comparison.Compare(expected, actual)) << differences;
}

void AddUnknown(google::protobuf::Message* row, int number, int value) {
  row->GetReflection()->MutableUnknownFields(row)->AddVarint(number, value);
}

int UnknownValue(const google::protobuf::Message& row, int number) {
  const auto& fields = row.GetReflection()->GetUnknownFields(row);
  for (int i = 0; i < fields.field_count(); ++i) {
    const auto& field = fields.field(i);
    if (field.number() == number) return field.varint();
  }
  return -1;
}

void CheckRepeatedSettings(NSString* path, MKSettingsClient* editor) {
  // Model entries written by a version that knows an additional setting.
  constexpr int kExtra = 17000;
  Config profile = mozc::config::ConfigHandler::GetCopiedConfig();
  profile.clear_english_input_exceptions();
  const auto& managed = mozc::config::ConfigHandler::RecommendedEnglishInputExceptions().front();
  *profile.add_english_input_exceptions() = managed;
  AddUnknown(profile.mutable_english_input_exceptions(0), kExtra, 7);
  auto* english = profile.add_english_input_exceptions();
  english->set_input("roundtrip");
  english->set_preferred("RoundTrip");
  AddUnknown(english, kExtra, 8);
  profile.clear_character_form_rules();
  auto* form = profile.add_character_form_rules();
  form->set_group("A");
  AddUnknown(form, kExtra, 9);
  profile.add_character_form_rules()->set_group("0");
  auto* preset = profile.add_user_roman_table_presets();
  preset->set_id("roundtrip");
  preset->set_name("Before");
  preset->set_table("aa\tあ\n");
  AddUnknown(preset, kExtra, 10);
  profile.clear_external_dictionary_source_options();
  profile.clear_external_dictionary_paths();
  profile.set_external_dictionary_path("/first.tsv");
  for (const char* name : {"/first.tsv", "/second.tsv"}) {
    profile.add_external_dictionary_paths(name);
    profile.add_external_dictionary_source_options()->set_path(name);
  }
  AddUnknown(profile.mutable_external_dictionary_source_options(0), kExtra, 11);
  AddUnknown(profile.mutable_external_dictionary_source_options(1), kExtra, 12);
  constexpr int kMode = Config::ExternalDictionarySourceOptions::kMatchModeFieldNumber;
  AddUnknown(profile.mutable_external_dictionary_source_options(0), kMode, 91);
  AddUnknown(profile.mutable_external_dictionary_source_options(1), kMode, 92);
  constexpr int kWindow = Config::kAppearanceEditorWindowFieldNumber;
  constexpr int kShape = Config::ConversionStatusIndicatorStyle::kShapeFieldNumber;
  profile.clear_appearance_editor_window();
  AddUnknown(&profile, kWindow, 93);
  profile.mutable_conversion_status_indicator_style()->clear_shape();
  AddUnknown(profile.mutable_conversion_status_indicator_style(), kShape, 94);
  mozc::config::ConfigHandler::SetConfig(profile);

  NSDictionary* values = [editor load];
  ASSERT_NE(values, nil);
  NSMutableArray* rules = [values[@"character_form_rules"] mutableCopy];
  id first = rules.firstObject;
  [rules removeObjectAtIndex:0];
  [rules addObject:first];
  NSMutableArray* englishRows = [values[@"english_input_exceptions"] mutableCopy];
  for (NSUInteger i = 0; i < englishRows.count; ++i) {
    if ([englishRows[i][@"input"] isEqual:@"roundtrip"]) {
      NSMutableDictionary* row = [englishRows[i] mutableCopy];
      row[@"preferred"] = @"ROUNDTRIP";
      englishRows[i] = row;
    }
  }
  NSMutableDictionary* renamed = [[values[@"user_roman_table_presets"] lastObject] mutableCopy];
  renamed[@"name"] = @"After";
  NSArray* sources = @[@{@"path": @"/second.tsv", @"match_mode": @1},
                       @{@"path": @"/new.tsv"},
                       @{@"path": @"/first.tsv", @"display_name": @"First", @"match_mode": @0}];
  NSDictionary* changes = @{@"character_form_rules": rules, @"english_input_exceptions": englishRows,
                            @"user_roman_table_presets": @[renamed], @"external_dictionary_source_options": sources};
  ASSERT_EQ([editor save:changes reset:NO], nil);
  Config saved;
  ASSERT_TRUE(ReadSettings(path, &saved));
  EXPECT_EQ(UnknownValue(saved.character_form_rules(saved.character_form_rules_size() - 1), kExtra), 9);
  ASSERT_EQ(saved.user_roman_table_presets_size(), 1);
  EXPECT_EQ(saved.user_roman_table_presets(0).name(), "After");
  EXPECT_EQ(UnknownValue(saved.user_roman_table_presets(0), kExtra), 10);
  ASSERT_EQ(saved.external_dictionary_source_options_size(), 3);
  const auto& reordered = saved.external_dictionary_source_options();
  EXPECT_EQ(UnknownValue(reordered[0], kExtra), 12);
  EXPECT_EQ(UnknownValue(reordered[0], kMode), -1);
  EXPECT_EQ(reordered[0].match_mode(), Config::ExternalDictionarySourceOptions::EXACT_AND_PREFIX);
  EXPECT_EQ(UnknownValue(reordered[1], kExtra), -1);
  EXPECT_EQ(UnknownValue(reordered[2], kExtra), 11);
  EXPECT_EQ(UnknownValue(reordered[2], kMode), 91);
  ASSERT_GE(saved.english_input_exceptions_size(), 2);
  EXPECT_EQ(saved.english_input_exceptions(0).input(), managed.input());
  EXPECT_EQ(UnknownValue(saved.english_input_exceptions(0), kExtra), 7);
  EXPECT_EQ(saved.english_input_exceptions(1).preferred(), "ROUNDTRIP");
  EXPECT_EQ(UnknownValue(saved.english_input_exceptions(1), kExtra), 8);
  EXPECT_EQ(UnknownValue(saved, kWindow), 93);
  EXPECT_EQ(UnknownValue(saved.conversion_status_indicator_style(), kShape), 94);
  mozc::config::ConfigHandler::Reload();
  ASSERT_NE([editor load], nil);
  ASSERT_EQ([editor save:@{@"appearance_editor_window": @2} reset:NO], nil);
  ASSERT_TRUE(ReadSettings(path, &saved));
  EXPECT_EQ(saved.appearance_editor_window(), 2);
  EXPECT_EQ(UnknownValue(saved, kWindow), -1);
  EXPECT_EQ(UnknownValue(saved.conversion_status_indicator_style(), kShape), 94);
  ASSERT_EQ([editor save:@{@"conversion_status_indicator_style.shape": @1} reset:NO], nil);
  ASSERT_TRUE(ReadSettings(path, &saved));
  EXPECT_EQ(saved.conversion_status_indicator_style().shape(), 1);
  EXPECT_EQ(UnknownValue(saved.conversion_status_indicator_style(), kShape), -1);
  EXPECT_EQ(UnknownValue(saved.external_dictionary_source_options(2), kMode), 91);
}
void CheckLegacyDictionaryRename(NSString* configPath, MKSettingsClient* editor) {
  // Only the legacy path is authoritative in this profile. Renaming its
  // dictionary must not change other metadata or create a second path list.
  Config dictionaries = mozc::config::ConfigHandler::GetCopiedConfig();
  dictionaries.set_external_dictionary_path("/old.tsv");
  dictionaries.clear_external_dictionary_paths();
  dictionaries.clear_external_dictionary_source_options();
  auto* inactive = dictionaries.add_external_dictionary_source_options();
  inactive->set_path("/inactive.tsv");
  AddUnknown(inactive, 17000, 15);
  ASSERT_TRUE(mozc::config::ConfigHandler::SetConfig(dictionaries));
  ASSERT_NE([editor load], nil);
  NSDictionary* nameChange = @{@"external_dictionary_source_options":
      @[@{@"path": @"/old.tsv", @"display_name": @"新しい表示名"}]};
  ASSERT_EQ([editor save:nameChange reset:NO], nil);
  Config renamed;
  ASSERT_TRUE(ReadSettings(configPath, &renamed));
  EXPECT_TRUE(renamed.external_dictionary_paths().empty());
  ASSERT_EQ(renamed.external_dictionary_source_options_size(), 2);
  EXPECT_EQ(UnknownValue(renamed.external_dictionary_source_options(0), 17000), 15);
  EXPECT_EQ(renamed.external_dictionary_source_options(1).display_name(), "新しい表示名");
}

}  // namespace

TEST(NativeSettings, PreservesProfileAndUpdatesRunningIme) {
  NSString* path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
  ASSERT_TRUE([[NSFileManager defaultManager] createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil]);
  mozc::user_dictionary::UserDictionaryStorage storage;
  auto* dictionary = storage.add_dictionaries();
  dictionary->set_id(1);
  dictionary->set_name("移行前のユーザー辞書");
  auto* entry = dictionary->add_entries();
  entry->set_key("じしょかくにん");
  entry->set_value("辞書確認");
  const std::string serialized = storage.SerializeAsString();
  NSData* originalDictionary = [NSData dataWithBytes:serialized.data() length:serialized.size()];
  NSString* dictionaryPath = [path stringByAppendingPathComponent:@"user_dictionary.db"];
  ASSERT_TRUE([originalDictionary writeToFile:dictionaryPath atomically:YES]);
  MKTestSession* session = [[MKTestSession alloc] initWithDirectory:path];
  ASSERT_NE(session, nil);
  MKSettingsClient* editor = [[MKSettingsClient alloc] init];
  MKSettingsClient* stale = [[MKSettingsClient alloc] init];
  EXPECT_TRUE([session verifyOriginalSettings]);
  EXPECT_NE([editor load], nil);
  EXPECT_NE([stale load], nil);
  EXPECT_TRUE([[editor keymap:3] containsString:@"Composition\tF6\tDisplayAsHiragana"]);
  EXPECT_GT([editor romanTable:@""].length, 0u);
  EXPECT_GT([editor recommendedEnglish].count, 0u);
  NSString* configPath = [path stringByAppendingPathComponent:@"config1.db"];
  Config expected;
  ASSERT_TRUE(ReadSettings(configPath, &expected));
  EXPECT_FALSE(expected.learn_typing_corrections());
  EXPECT_FALSE(expected.use_live_conversion());
  EXPECT_EQ([editor save:@{@"learn_typing_corrections": @YES} reset:NO], nil);
  expected.set_learn_typing_corrections(true);
  ExpectSavedSettings(configPath, expected);
  EXPECT_TRUE([session verifyTypingCorrection]);
  EXPECT_EQ([editor save:@{@"use_live_conversion": @YES} reset:NO], nil);
  expected.set_use_live_conversion(true);
  ExpectSavedSettings(configPath, expected);
  EXPECT_TRUE([session verifyLiveConversion]);
  EXPECT_TRUE([[stale save:@{@"learn_typing_corrections": @NO} reset:NO] containsString:@"ほかで設定が変更"]);
  ExpectSavedSettings(configPath, expected);
  EXPECT_TRUE([session verifyPersistedSettings]);
  NSDictionary* reopened = [stale load];
  EXPECT_TRUE([reopened[@"learn_typing_corrections"] boolValue]);
  EXPECT_TRUE([reopened[@"use_live_conversion"] boolValue]);
  NSString* keymap = [[editor keymap:3] stringByAppendingString:
      @"Composition\tCtrl F12\tConvertToHiragana|Commit\n"];
  NSString* encoded = [[keymap dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
  NSDictionary* nested = @{
    @"use_live_conversion": @NO, @"session_keymap": @0, @"custom_keymap_table": encoded,
    @"candidate_window_color_theme": @1, @"candidate_window_font_name": @"Menlo",
    @"conversion_status_indicator_style.offset_x": @-18,
    @"english_input_exceptions": @[@{@"input": @"swiftui", @"preferred": @"SwiftUI", @"behavior": @0, @"enabled": @YES}],
    @"external_dictionary_source_options": @[@{@"path": [path stringByAppendingPathComponent:@"dictionary.tsv"], @"match_mode": @1}],
    @"roman_table_preset_id": @"seoto", @"custom_roman_table": [[[editor romanTable:@"seoto"]
        dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0]
  };
  EXPECT_EQ([editor save:nested reset:NO], nil);
  NSDictionary* roundtrip = [stale load];
  for (NSString* field in nested) {
    if ([field isEqual:@"english_input_exceptions"]) {
      // Managed catalog entries may be added at load.
      EXPECT_TRUE([roundtrip[field] containsObject:[nested[field] firstObject]]);
    } else {
      EXPECT_TRUE([roundtrip[field] isEqual:nested[field]]) << field.UTF8String;
    }
  }
  EXPECT_TRUE([roundtrip[@"use_dark_mode_candidate_window"] boolValue]);
  EXPECT_TRUE([roundtrip[@"candidate_ruby_font_name"] isEqual:@"Menlo"]);
  EXPECT_TRUE([session verifyHiraganaCommitWithKey:@"Ctrl F12"]);
  CheckLegacyDictionaryRename(configPath, editor);
  // Older profiles can contain values the current editor no longer offers.
  // An unrelated edit must preserve them until their own setting is corrected.
  Config legacy = mozc::config::ConfigHandler::GetCopiedConfig();
  legacy.set_zenz_deferred_presentation_timeout_msec(10);
  legacy.set_session_keymap(Config::CUSTOM);
  legacy.clear_custom_keymap_table();
  legacy.clear_roman_table_preset_id();
  legacy.set_custom_roman_table("a\t\tb\nb\t\ta\n");
  legacy.set_enable_external_dictionary(true);
  legacy.clear_external_dictionary_path();
  legacy.clear_external_dictionary_paths();
  legacy.clear_external_dictionary_source_options();
  mozc::config::ConfigHandler::SetConfig(legacy);
  NSDictionary* oldValues = [editor load];
  ASSERT_NE(oldValues, nil);
  EXPECT_EQ([editor save:@{@"appearance_editor_window": @2} reset:NO], nil);
  mozc::config::ConfigHandler::Reload();
  NSDictionary* saved = [stale load];
  EXPECT_EQ([saved[@"appearance_editor_window"] intValue], 2);
  EXPECT_EQ([saved[@"zenz_deferred_presentation_timeout_msec"] intValue], 10);
  EXPECT_EQ([saved[@"session_keymap"] intValue], Config::CUSTOM);
  EXPECT_TRUE([saved[@"custom_roman_table"] isEqual:oldValues[@"custom_roman_table"]]);
  EXPECT_TRUE([saved[@"enable_external_dictionary"] boolValue]);
  EXPECT_NE([stale save:@{@"zenz_deferred_presentation_timeout_msec": @49} reset:NO], nil);
  NSDictionary* repaired = @{@"zenz_deferred_presentation_timeout_msec": @50,
                             @"session_keymap": @3, @"enable_external_dictionary": @NO};
  EXPECT_EQ([stale save:repaired reset:NO], nil);
  CheckRepeatedSettings(configPath, editor);
  [session shutdown];
  EXPECT_TRUE([[NSData dataWithContentsOfFile:dictionaryPath] isEqualToData:originalDictionary]);
  EXPECT_TRUE([[NSFileManager defaultManager] removeItemAtPath:path error:nil]);
}
