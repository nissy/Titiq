// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "mac/settings/SettingsBridge.h"
#import "mac/settings/testing/SettingsSession.h"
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
  EXPECT_TRUE([session verifyHiraganaCommit]);
  [session shutdown];
  EXPECT_TRUE([[NSData dataWithContentsOfFile:dictionaryPath] isEqualToData:originalDictionary]);
  EXPECT_TRUE([[NSFileManager defaultManager] removeItemAtPath:path error:nil]);
}
