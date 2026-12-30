// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#include "config/config_handler.h"

#include <array>
#include <cstddef>
#include <fstream>
#include <iterator>
#include <memory>
#include <string>
#include <vector>

#include "absl/container/flat_hash_set.h"
#include "absl/random/random.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/notification.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "base/clock.h"
#include "base/clock_mock.h"
#include "base/file/temp_dir.h"
#include "base/file_util.h"
#include "base/hash.h"
#include "base/system_util.h"
#include "base/thread.h"
#include "config/external_dictionary_config.h"
#include "protocol/config.pb.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc {
namespace config {
namespace {

class ConfigHandlerTest : public testing::TestWithTempUserProfile {
 protected:
  ConfigHandlerTest()
      : default_config_filename_(ConfigHandler::GetConfigFileNameForTesting()) {
  }
  ~ConfigHandlerTest() override {
    ConfigHandler::SetConfigFileNameForTesting(default_config_filename_);
  }

 private:
  std::string default_config_filename_;
};

constexpr uint32_t kExpectedTitiqDirectCommitKey =
    Config::DIRECT_COMMIT_KUTEN |
    Config::DIRECT_COMMIT_TOUTEN |
    Config::DIRECT_COMMIT_QUESTION_MARK |
    Config::DIRECT_COMMIT_EXCLAMATION_MARK |
    Config::DIRECT_COMMIT_OPEN_BRACKET |
    Config::DIRECT_COMMIT_CLOSE_BRACKET;

void SetTitiqProductDefaultsForTesting(Config* config) {
  config->set_use_live_conversion(true);
  config->set_show_live_conversion_ruby_window(true);
  config->set_show_candidate_window_on_initial_conversion(true);
  config->set_use_direct_commit(false);
  config->set_direct_commit_key(kExpectedTitiqDirectCommitKey);
  config->set_use_zenz_live_correction(true);
  config->set_use_rinna_reranking(true);
  config->set_use_realtime_conversion(false);
  // English preset values are product defaults resolved by normalization.
  // Use the same source of truth when checking SetConfig() round-tripping.
  const Config english_defaults = ConfigHandler::GetProductDefaultConfig();
  config->set_enable_english_input_exceptions(
      english_defaults.enable_english_input_exceptions());
  config->set_auto_update_english_presets(
      english_defaults.auto_update_english_presets());
  config->mutable_english_input_exceptions()->CopyFrom(
      english_defaults.english_input_exceptions());
}

void ExpectTitiqProductDefaults(const Config& config) {
  EXPECT_TRUE(config.use_live_conversion());
  EXPECT_EQ(config.live_conversion_min_key_length(), 2);
  EXPECT_TRUE(config.show_live_conversion_ruby_window());
  EXPECT_TRUE(config.show_candidate_window_on_initial_conversion());

  EXPECT_TRUE(config.has_use_direct_commit());
  EXPECT_FALSE(config.use_direct_commit());
  EXPECT_EQ(config.direct_commit_key(), kExpectedTitiqDirectCommitKey);

  EXPECT_TRUE(config.use_zenz_live_correction());
  EXPECT_TRUE(config.use_rinna_reranking());
  EXPECT_EQ(config.zenz_live_correction_min_key_length(), 2);
  EXPECT_EQ(config.zenz_live_correction_left_context_length(), 24);

  EXPECT_EQ(config.history_learning_level(), Config::DEFAULT_HISTORY);
  EXPECT_FALSE(config.preserve_learning_on_commit_undo());
  EXPECT_TRUE(config.use_history_suggest());
  EXPECT_TRUE(config.use_dictionary_suggest());
  EXPECT_FALSE(config.use_realtime_conversion());
  EXPECT_EQ(config.suggestions_size(), 3);
}

TEST_F(ConfigHandlerTest, DisplayRefreshIgnoresOnlyGeneratedMetadata) {
  Config requested;
  requested.set_verbose_level(0);
  Config committed;
  auto* general = committed.mutable_general_config();
  general->set_config_version(1);
  general->set_last_modified_time(123);
  general->set_last_modified_product_version("1.1.0");
  general->set_platform("Windows");
  EXPECT_FALSE(ConfigHandler::RequiresDisplayRefresh(requested, committed));

  general->set_ui_locale("ja");
  EXPECT_TRUE(ConfigHandler::RequiresDisplayRefresh(requested, committed));
  general->clear_ui_locale();
  committed.set_verbose_level(1);
  EXPECT_TRUE(ConfigHandler::RequiresDisplayRefresh(requested, committed));
  committed.clear_verbose_level();
  committed.set_use_emoji_conversion(!requested.use_emoji_conversion());
  EXPECT_TRUE(ConfigHandler::RequiresDisplayRefresh(requested, committed));
  committed.clear_use_emoji_conversion();
  committed.set_custom_roman_table("a\tあ\n");
  EXPECT_TRUE(ConfigHandler::RequiresDisplayRefresh(requested, committed));
}

TEST_F(ConfigHandlerTest, PreserveLearningOnCommitUndoRoundTrip) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "preserve_commit_learning.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);
  ConfigHandler::Reload();

  Config config = ConfigHandler::GetCopiedConfig();
  EXPECT_FALSE(config.preserve_learning_on_commit_undo());
  config.set_preserve_learning_on_commit_undo(true);
  ConfigHandler::SetConfig(config);
  EXPECT_TRUE(ConfigHandler::GetCopiedConfig()
                  .preserve_learning_on_commit_undo());
  config.set_preserve_learning_on_commit_undo(false);
  ConfigHandler::SetConfig(config);
  EXPECT_FALSE(ConfigHandler::GetCopiedConfig()
                   .preserve_learning_on_commit_undo());
}

TEST_F(ConfigHandlerTest, ExternalDictionaryMultiplePathsRoundTrip) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "external_dictionary_multi.db");
  ConfigHandler::SetConfigFileNameForTesting(config_file);
  ConfigHandler::Reload();
  Config config = ConfigHandler::GetCopiedConfig();
  config.set_enable_external_dictionary(true);
  config.set_external_dictionary_path("/tmp/first.tsv");
  config.add_external_dictionary_paths("/tmp/first.tsv");
  config.add_external_dictionary_paths("/tmp/second.tsv");
  ConfigHandler::SetConfig(config);
  ConfigHandler::Reload();
  const Config persisted = ConfigHandler::GetCopiedConfig();
  ASSERT_EQ(persisted.external_dictionary_paths_size(), 2);
  EXPECT_EQ(persisted.external_dictionary_paths(0), "/tmp/first.tsv");
  EXPECT_EQ(persisted.external_dictionary_paths(1), "/tmp/second.tsv");
  EXPECT_EQ(persisted.external_dictionary_path(), "/tmp/first.tsv");
  EXPECT_TRUE(persisted.enable_external_dictionary());
}

TEST_F(ConfigHandlerTest, ExternalDictionarySettingsRoundTrip) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "external_dictionary_settings.db");
  ConfigHandler::SetConfigFileNameForTesting(config_file);
  ConfigHandler::Reload();

  Config config = ConfigHandler::GetCopiedConfig();
  EXPECT_FALSE(config.enable_external_dictionary());
  EXPECT_TRUE(config.external_dictionary_path().empty());
  config.set_enable_external_dictionary(true);
  config.set_external_dictionary_path("/tmp/社員名簿.tsv");
  ConfigHandler::SetConfig(config);
  ConfigHandler::Reload();
  const Config persisted = ConfigHandler::GetCopiedConfig();
  EXPECT_TRUE(persisted.enable_external_dictionary());
  EXPECT_EQ(persisted.external_dictionary_path(), "/tmp/社員名簿.tsv");
}

TEST_F(ConfigHandlerTest, ExternalDictionaryLegacySettingsDefaultToExact) {
  Config config;
  config.set_external_dictionary_path("legacy.tsv");
  auto sources = GetExternalDictionarySources(config);
  ASSERT_EQ(sources.size(), 1);
  EXPECT_EQ(sources[0].path(), "legacy.tsv");
  EXPECT_TRUE(sources[0].display_name().empty());
  EXPECT_EQ(sources[0].match_mode(), ExternalDictionarySourceOptions::EXACT);

  config.add_external_dictionary_paths("first.tsv");
  config.add_external_dictionary_paths("second.tsv");
  sources = GetExternalDictionarySources(config);
  ASSERT_EQ(sources.size(), 2);
  EXPECT_EQ(sources[0].path(), "first.tsv");
  EXPECT_EQ(sources[1].path(), "second.tsv");
  EXPECT_EQ(sources[1].match_mode(), ExternalDictionarySourceOptions::EXACT);
}

TEST_F(ConfigHandlerTest, ExternalDictionaryMetadataIsKeyedByRegisteredPath) {
  Config config;
  config.add_external_dictionary_paths("first.tsv");
  config.add_external_dictionary_paths("");
  config.add_external_dictionary_paths("second.tsv");
  config.add_external_dictionary_paths("first.tsv");
  auto* second = config.add_external_dictionary_source_options();
  second->set_path("second.tsv");
  second->set_display_name("製品一覧");
  second->set_match_mode(ExternalDictionarySourceOptions::EXACT_AND_PREFIX);
  auto* stale = config.add_external_dictionary_source_options();
  stale->set_path("removed.tsv");
  stale->set_match_mode(ExternalDictionarySourceOptions::EXACT_AND_PREFIX);
  auto* duplicate = config.add_external_dictionary_source_options();
  duplicate->set_path("second.tsv");
  duplicate->set_display_name("duplicate");

  const auto sources = GetExternalDictionarySources(config);
  ASSERT_EQ(sources.size(), 2);
  EXPECT_EQ(sources[0].path(), "first.tsv");
  EXPECT_TRUE(sources[0].display_name().empty());
  EXPECT_EQ(sources[0].match_mode(), ExternalDictionarySourceOptions::EXACT);
  EXPECT_EQ(sources[1].path(), "second.tsv");
  EXPECT_EQ(sources[1].display_name(), "製品一覧");
  EXPECT_EQ(sources[1].match_mode(),
            ExternalDictionarySourceOptions::EXACT_AND_PREFIX);
}

TEST_F(ConfigHandlerTest, ExternalDictionaryMetadataRoundTripAndRemoval) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "external_dictionary_options.db");
  ConfigHandler::SetConfigFileNameForTesting(config_file);
  ConfigHandler::Reload();
  Config config = ConfigHandler::GetCopiedConfig();
  config.set_enable_external_dictionary(false);
  std::vector<ExternalDictionarySourceOptions> sources(2);
  sources[0].set_path("/tmp/商品.tsv");
  sources[0].set_display_name("商品マスター");
  sources[0].set_match_mode(ExternalDictionarySourceOptions::EXACT_AND_PREFIX);
  sources[1].set_path("/tmp/customers.tsv");
  sources[1].set_display_name("顧客番号");
  SetExternalDictionarySources(sources, &config);
  ConfigHandler::SetConfig(config);
  ConfigHandler::Reload();
  config = ConfigHandler::GetCopiedConfig();
  EXPECT_FALSE(config.enable_external_dictionary());
  EXPECT_EQ(config.external_dictionary_path(), sources[0].path());
  auto persisted = GetExternalDictionarySources(config);
  ASSERT_EQ(persisted.size(), 2);
  EXPECT_EQ(persisted[0].display_name(), "商品マスター");
  EXPECT_EQ(persisted[0].match_mode(),
            ExternalDictionarySourceOptions::EXACT_AND_PREFIX);
  EXPECT_EQ(persisted[1].display_name(), "顧客番号");
  EXPECT_EQ(persisted[1].match_mode(), ExternalDictionarySourceOptions::EXACT);

  SetExternalDictionarySources({persisted[1], persisted[0]}, &config);
  ConfigHandler::SetConfig(config);
  ConfigHandler::Reload();
  config = ConfigHandler::GetCopiedConfig();
  persisted = GetExternalDictionarySources(config);
  ASSERT_EQ(persisted.size(), 2);
  EXPECT_EQ(config.external_dictionary_path(), "/tmp/customers.tsv");
  EXPECT_EQ(persisted[0].display_name(), "顧客番号");
  EXPECT_EQ(persisted[1].match_mode(),
            ExternalDictionarySourceOptions::EXACT_AND_PREFIX);

  SetExternalDictionarySources({persisted[0]}, &config);
  ConfigHandler::SetConfig(config);
  ConfigHandler::Reload();
  config = ConfigHandler::GetCopiedConfig();
  ASSERT_EQ(config.external_dictionary_source_options_size(), 1);
  ASSERT_EQ(config.external_dictionary_paths_size(), 1);
  EXPECT_EQ(config.external_dictionary_source_options(0).path(),
            "/tmp/customers.tsv");
  SetExternalDictionarySources({}, &config);
  EXPECT_TRUE(config.external_dictionary_path().empty());
  EXPECT_EQ(config.external_dictionary_paths_size(), 0);
  EXPECT_EQ(config.external_dictionary_source_options_size(), 0);
}

TEST_F(ConfigHandlerTest, ExternalDictionaryMetadataEditKeepsRegistration) {
  Config profile;
  profile.set_external_dictionary_path("legacy.tsv");
  auto* inactive = profile.add_external_dictionary_source_options();
  inactive->set_path("inactive.tsv");
  inactive->set_display_name("以前の登録情報");
  auto sources = GetExternalDictionarySources(profile);
  ASSERT_EQ(sources.size(), 1);
  const std::string original = profile.SerializeAsString();
  SetExternalDictionarySources(sources, &profile);
  EXPECT_EQ(profile.SerializeAsString(), original);
  sources.front().set_display_name("新しい表示名");
  SetExternalDictionarySources(sources, &profile);
  EXPECT_TRUE(profile.external_dictionary_paths().empty());
  EXPECT_EQ(profile.external_dictionary_path(), "legacy.tsv");
  ASSERT_EQ(profile.external_dictionary_source_options_size(), 2);
  EXPECT_EQ(profile.external_dictionary_source_options(0).display_name(), "以前の登録情報");
  EXPECT_EQ(GetExternalDictionarySources(profile)[0].display_name(), "新しい表示名");
  SetExternalDictionarySources({}, &profile);
  EXPECT_TRUE(profile.external_dictionary_source_options().empty());
  EXPECT_FALSE(profile.has_external_dictionary_path());
}

TEST_F(ConfigHandlerTest, ExternalDictionarySourceCountIsBounded) {
  Config config;
  std::vector<ExternalDictionarySourceOptions> sources;
  for (int i = 0; i < 33; ++i) {
    const std::string path = absl::StrCat(i, ".tsv");
    sources.emplace_back().set_path(path);
    config.add_external_dictionary_paths(path);
  }
  EXPECT_EQ(GetExternalDictionarySources(config).size(), 32);
  SetExternalDictionarySources(sources, &config);
  EXPECT_EQ(config.external_dictionary_paths_size(), 32);
  EXPECT_EQ(config.external_dictionary_source_options_size(), 32);
}

TEST_F(ConfigHandlerTest, SetConfig) {
  Config input;
  Config output;

  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "mozc_config_test_tmp");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);
  EXPECT_EQ(ConfigHandler::GetConfigFileNameForTesting(), config_file);
  ConfigHandler::Reload();

  ConfigHandler::GetDefaultConfig(&input);
  input.set_incognito_mode(true);
#ifndef NDEBUG
  input.set_verbose_level(2);
#endif  // NDEBUG
  Config expected = input;
  SetTitiqProductDefaultsForTesting(&expected);

  ConfigHandler::SetConfig(input);
  output = ConfigHandler::GetCopiedConfig();
  config::Config output2 = ConfigHandler::GetCopiedConfig();
  expected.clear_general_config();
  output.clear_general_config();
  output2.clear_general_config();
  EXPECT_EQ(absl::StrCat(output), absl::StrCat(expected));
  EXPECT_EQ(absl::StrCat(output2), absl::StrCat(expected));

  ConfigHandler::GetDefaultConfig(&input);
  input.set_incognito_mode(false);
#ifndef NDEBUG
  input.set_verbose_level(0);
#endif  // NDEBUG
  expected = input;
  SetTitiqProductDefaultsForTesting(&expected);

  ConfigHandler::SetConfig(input);
  output = ConfigHandler::GetCopiedConfig();
  output2 = ConfigHandler::GetCopiedConfig();

  expected.clear_general_config();
  output.clear_general_config();
  output2.clear_general_config();
  EXPECT_EQ(absl::StrCat(output), absl::StrCat(expected));
  EXPECT_EQ(absl::StrCat(output2), absl::StrCat(expected));
}

// What version 3 of the migration adds, at the end, where Ctrl+Z is free.
constexpr absl::string_view kRetryRows =
    "Composition\tCtrl z\tRetryConversion\n"
    "Conversion\tCtrl z\tRetryConversion\n";

TEST_F(ConfigHandlerTest, MigrationKeepsHeaderlessFirstBindingWithBom) {
  TempDirectory dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(dir.path(), "config1.db");
  const std::string original = "\xEF\xBB\xBF" "Conversion\tCtrl Delete\tCancel\r\n";
  Config config;
  config.set_session_keymap(Config::CUSTOM);
  config.set_custom_keymap_table(original);
  ASSERT_OK(FileUtil::SetContents(file, config.SerializeAsString()));
  ConfigHandler::SetConfigFileNameForTesting(file);
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(),
            absl::StrCat(original, kRetryRows));
  ConfigHandler::Reload();
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(),
            absl::StrCat(original, kRetryRows));
}

TEST_F(ConfigHandlerTest, CustomKeymapAddsCandidateHideBindingWhenFree) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "custom_keymap_migration.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  Config input;
  input.set_session_keymap(Config::CUSTOM);
  input.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Prediction\tCtrl Delete\tDeleteSelectedCandidate\n");

  ConfigHandler::SetConfig(input);
  const Config output = ConfigHandler::GetCopiedConfig();
  constexpr absl::string_view kMigrationRow =
      "Conversion\tCtrl Delete\tDeleteSelectedCandidate";
  const size_t first = output.custom_keymap_table().find(kMigrationRow);
  ASSERT_NE(first, std::string::npos);
  EXPECT_EQ(output.custom_keymap_table().find(kMigrationRow, first + 1),
            std::string::npos);

  // Applying the already-migrated config again must not duplicate the row.
  ConfigHandler::SetConfig(output);
  const Config output2 = ConfigHandler::GetCopiedConfig();
  const size_t first2 = output2.custom_keymap_table().find(kMigrationRow);
  ASSERT_NE(first2, std::string::npos);
  EXPECT_EQ(output2.custom_keymap_table().find(kMigrationRow, first2 + 1),
            std::string::npos);

  std::ifstream ifs(config_file, std::ios::binary);
  ASSERT_TRUE(ifs);
  const std::string stored((std::istreambuf_iterator<char>(ifs)),
                           std::istreambuf_iterator<char>());
  EXPECT_NE(stored.find("Conversion\tCtrl Delete\tDeleteSelectedCandidate"),
            std::string::npos);
}

TEST_F(ConfigHandlerTest, BrokenPersonalPresetOnDiskKeepsLastWorkingRules) {
  TempDirectory dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(dir.path(), "config1.db");
  const std::string original = "# saved\r\nqa\tきゅあ\r\n";
  const std::string broken = "a\t\tb\nb\t\ta";
  Config legacy;
  legacy.set_custom_roman_table(original);
  legacy.set_roman_table_preset_id("user:mine");
  legacy.set_roman_table_preset_snapshot_hash(CityFingerprint(original));
  auto* preset = legacy.add_user_roman_table_presets();
  preset->set_id("mine");
  preset->set_table(broken);
  ASSERT_OK(FileUtil::SetContents(file, legacy.SerializeAsString()));
  ConfigHandler::SetConfigFileNameForTesting(file);
  const Config recovered = ConfigHandler::GetCopiedConfig();
  EXPECT_EQ(recovered.custom_roman_table(), original);
  EXPECT_FALSE(recovered.has_roman_table_preset_id());
  Config changed = recovered;
  changed.set_use_emoji_conversion(!recovered.use_emoji_conversion());
  Config saved;
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(recovered, changed, &saved),
            ConfigHandler::UpdateResult::kSuccess);
  ConfigHandler::Reload();
  Config reopened = ConfigHandler::GetCopiedConfig();
  EXPECT_EQ(reopened.custom_roman_table(), original);
  EXPECT_FALSE(reopened.has_roman_table_preset_snapshot_hash());
  ASSERT_EQ(reopened.user_roman_table_presets_size(), 1);
  EXPECT_EQ(reopened.user_roman_table_presets(0).table(), broken);
}

TEST_F(ConfigHandlerTest, ExplicitKeymapEditSurvivesReloadAndStaleWriter) {
  TempDirectory dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(dir.path(), "config1.db");
  Config legacy;
  legacy.set_session_keymap(Config::CUSTOM);
  const std::string original =
      "status\tkey\tcommand\nConversion\tSpace\tConvertNext\n"
      "Conversion\tBackspace\tCancel\n";
  legacy.set_custom_keymap_table(original);
  ASSERT_OK(FileUtil::SetContents(file, legacy.SerializeAsString()));
  ConfigHandler::SetConfigFileNameForTesting(file);
  const Config migrated = ConfigHandler::GetCopiedConfig();
  ASSERT_NE(migrated.custom_keymap_table(), original);
  Config edited = migrated;
  edited.set_custom_keymap_table(original);
  Config committed;
  using Result = ConfigHandler::UpdateResult;
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(migrated, edited, &committed),
            Result::kSuccess);
  EXPECT_EQ(committed.custom_keymap_table(), original);
  EXPECT_EQ(ConfigHandler::CompareAndSetConfig(migrated, migrated, &committed),
            Result::kConflict);
  ConfigHandler::Reload();
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(), original);
}

TEST_F(ConfigHandlerTest, MigrationRetainsEquivalentLegacyKeyBindings) {
  TempDirectory dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(dir.path(), "config1.db");
  for (const char* occupied : {"Control Del", "delete ctrl", "RightCtrl DEL",
                               "Caps Ctrl Delete"}) {
    SCOPED_TRACE(occupied);
    Config legacy;
    legacy.set_session_keymap(Config::CUSTOM);
    const std::string table = absl::StrCat(
        "status\tkey\tcommand\nConversion\t", occupied, "\tCancel\n",
        "Conversion\tSpace\tConvertNext\nZenzConversion\tSPACE\tCommit\n",
        "Conversion\tBackspace\tCancel\nLiveConversion\tBS\tCommit\n");
    legacy.set_custom_keymap_table(table);
    ASSERT_OK(FileUtil::SetContents(file, legacy.SerializeAsString()));
    ConfigHandler::SetConfigFileNameForTesting(file);
    EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(),
              absl::StrCat(table, kRetryRows));
  }
  Config legacy;
  legacy.set_session_keymap(Config::CUSTOM);
  const std::string table =
      "status\tkey\tcommand\nConversion\tCtrl Delete\tDeleteSelectedCandidate\n"
      "ZenzConversion\tdel\tCommit\n";
  legacy.set_custom_keymap_table(table);
  ASSERT_OK(FileUtil::SetContents(file, legacy.SerializeAsString()));
  ConfigHandler::Reload();
  // Delete without Ctrl leaves Ctrl Delete on Zenz's fix to the default's.
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(),
            table + "ZenzConversion\tCtrl Delete\tRevertZenzToMozc\n" +
                std::string(kRetryRows));
}

TEST_F(ConfigHandlerTest, KeymapMigrationUsesEngineKeyNamesAndLiveFallback) {
  TempDirectory dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(dir.path(), "config1.db");
  Config legacy;
  legacy.set_session_keymap(Config::CUSTOM);
  const std::string table =
      "status\tkey\tcommand\nConversion\tControl DEL\tDeleteSelectedCandidate\n"
      "Conversion\tSPACE\tConvertNext\nConversion\tBS\tCancel\n";
  legacy.set_custom_keymap_table(table);
  ASSERT_OK(FileUtil::SetContents(file, legacy.SerializeAsString()));
  ConfigHandler::SetConfigFileNameForTesting(file);
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(),
            table +
                "LiveConversion\tBackspace\tBackspace\n"
                "ZenzConversion\tCtrl Delete\tRevertZenzToMozc\n" +
                std::string(kRetryRows));

  const std::string customized =
      table + "LiveConversion\tspace\tCommit\nLiveConversion\tBS\tCommit\n"
              "ZenzConversion\tRightCtrl DEL\tCommit\n";
  legacy.set_custom_keymap_table(customized);
  ASSERT_OK(FileUtil::SetContents(file, legacy.SerializeAsString()));
  ConfigHandler::Reload();
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(),
            absl::StrCat(customized, kRetryRows));
}

// Ctrl Z for the retry command: added once, only where the key is free in
// every state.
TEST_F(ConfigHandlerTest, CustomKeymapMigrationAddsRetryKeyWhereFree) {
  constexpr absl::string_view kRows =
      "Composition\tCtrl z\tRetryConversion\n"
      "Conversion\tCtrl z\tRetryConversion\n";
  TempDirectory dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(dir.path(), "config1.db");
  const auto migrate = [&](absl::string_view table, uint32_t version) {
    Config legacy;
    legacy.set_session_keymap(Config::CUSTOM);
    legacy.set_custom_keymap_table(std::string(table));
    legacy.set_custom_keymap_migration_version(version);
    EXPECT_OK(FileUtil::SetContents(file, legacy.SerializeAsString()));
    ConfigHandler::SetConfigFileNameForTesting(file);
    return ConfigHandler::GetCopiedConfig();
  };
  for (absl::string_view free :
       {"status\tkey\tcommand\nComposition\tCtrl f\tCommit\n",
        "Conversion\tEnter\tCommit",  // Neither a header nor a last newline.
        "\xEF\xBB\xBF"
        "status\tkey\tcommand\r\nConversion\tEnter\tCommit\r\n",
        "status\tkey\tcommand\n# Ctrl z\n#\tCtrl z\tCommit\n",
        "status\tkey\tcommand\nConversion\tCtrl Shift z\tCommit\n"}) {
    SCOPED_TRACE(free);
    const std::string table = migrate(free, 2).custom_keymap_table();
    EXPECT_TRUE(table.starts_with(free));
    EXPECT_TRUE(table.ends_with(absl::StrCat("\n", kRows)));
    // Once: taken out by the user, it stays out.
    EXPECT_EQ(migrate(free, 3).custom_keymap_table(), free);
    // An older version leaves the rows; there is one of each.
    EXPECT_EQ(migrate(table, 2).custom_keymap_table(), table);
  }
  for (absl::string_view used :
       {"Conversion\tCtrl z\tDisplayAsHalfAlphanumeric\n",
        "Composition\tControl z\tCommit\n",
        "Composition\tCtrl z\tCancel\nConversion\tCtrl z\tCancel\n",
        "Suggestion\tCtrl z\tCommit\n", "Prediction\tRightCtrl z\tCommit\n",
        "Precomposition\tCtrl z\tInsertSpace\n",
        "Conversion\tCtrl z\tSomethingLater\n", "Unknown\tCtrl z\tCommit\n",
        "Conversion\tCtrl z\n", "Conversion\tCtrl y\tRetryConversion\n"}) {
    SCOPED_TRACE(used);
    const std::string table = absl::StrCat("status\tkey\tcommand\n", used);
    EXPECT_EQ(migrate(table, 2).custom_keymap_table(), table);
  }
  // Without a table of its own, the setting runs on the default.
  EXPECT_TRUE(migrate("", 2).custom_keymap_table().empty());
}

TEST_F(ConfigHandlerTest, FailedReloadMigrationMustRetryPersistence) {
  TempDirectory dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(dir.path(), "config1.db");
  Config legacy;
  legacy.set_session_keymap(Config::CUSTOM);
  legacy.set_custom_keymap_table("status\tkey\tcommand\nComposition\tCtrl f\tCommit\n");
  ASSERT_OK(FileUtil::SetContents(file, legacy.SerializeAsString()));
  ASSERT_OK(FileUtil::CreateDirectory(file + ".tmp"));
  ConfigHandler::SetConfigFileNameForTesting(file);
  const Config runtime = ConfigHandler::GetCopiedConfig();
  ASSERT_NE(runtime.custom_keymap_table(), legacy.custom_keymap_table());
  Config committed;
  using Result = ConfigHandler::UpdateResult;
  EXPECT_EQ(ConfigHandler::CompareAndSetConfig(runtime, runtime, &committed),
            Result::kFailure);
  EXPECT_EQ(FileUtil::GetContents(file).value_or(""), legacy.SerializeAsString());
  ASSERT_OK(FileUtil::RemoveDirectory(file + ".tmp"));
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(runtime, runtime, &committed),
            Result::kSuccess);
  Config disk;
  ASSERT_TRUE(disk.ParseFromString(FileUtil::GetContents(file).value_or("")));
  EXPECT_EQ(disk.custom_keymap_table(), runtime.custom_keymap_table());
}

TEST_F(ConfigHandlerTest, ConflictingLegacyPunctuationModesKeepTriggerKeys) {
  TempDirectory dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(dir.path(), "config1.db");
  Config legacy;
  legacy.set_use_auto_conversion(true);
  legacy.set_auto_conversion_key(Config::AUTO_CONVERSION_QUESTION_MARK);
  legacy.set_use_direct_commit(true);
  legacy.set_direct_commit_key(Config::DIRECT_COMMIT_MIDDLE_DOT);
  ASSERT_OK(FileUtil::SetContents(file, legacy.SerializeAsString()));
  ConfigHandler::SetConfigFileNameForTesting(file);
  const Config current = ConfigHandler::GetCopiedConfig();
  EXPECT_TRUE(current.use_auto_conversion());
  EXPECT_FALSE(current.use_direct_commit());
  Config edit = current;
  edit.set_use_auto_conversion(false);
  Config committed;
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(current, edit, &committed),
            ConfigHandler::UpdateResult::kSuccess);
  ConfigHandler::Reload();
  const Config reopened = ConfigHandler::GetCopiedConfig();
  EXPECT_FALSE(reopened.use_direct_commit());
  EXPECT_EQ(reopened.direct_commit_key(), Config::DIRECT_COMMIT_MIDDLE_DOT);
  EXPECT_EQ(reopened.auto_conversion_key(), Config::AUTO_CONVERSION_QUESTION_MARK);
}

TEST_F(ConfigHandlerTest, CustomKeymapMigrationPersistsOnReload) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "custom_keymap_reload_migration.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  Config legacy;
  legacy.set_session_keymap(Config::CUSTOM);
  legacy.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Prediction\tCtrl Delete\tDeleteSelectedCandidate\n");

  {
    std::ofstream ofs(config_file, std::ios::binary | std::ios::trunc);
    ASSERT_TRUE(ofs);
    const std::string serialized = legacy.SerializeAsString();
    ofs.write(serialized.data(), serialized.size());
    ASSERT_TRUE(ofs);
  }

  ConfigHandler::Reload();
  const Config output = ConfigHandler::GetCopiedConfig();
  EXPECT_NE(output.custom_keymap_table().find(
                "Conversion\tCtrl Delete\tDeleteSelectedCandidate"),
            std::string::npos);

  std::ifstream ifs(config_file, std::ios::binary);
  ASSERT_TRUE(ifs);
  Config stored;
  ASSERT_TRUE(stored.ParseFromIstream(&ifs));
  EXPECT_NE(stored.custom_keymap_table().find(
                "Conversion\tCtrl Delete\tDeleteSelectedCandidate"),
            std::string::npos);
}

TEST_F(ConfigHandlerTest,
       CustomKeymapMigrationPreservesExistingAlternateDeleteBinding) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "custom_keymap_alternate.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  Config input;
  input.set_session_keymap(Config::CUSTOM);
  input.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Conversion\tAlt Delete\tDeleteSelectedCandidate\n");

  ConfigHandler::SetConfig(input);
  const Config output = ConfigHandler::GetCopiedConfig();
  EXPECT_NE(output.custom_keymap_table().find(
                "Conversion\tAlt Delete\tDeleteSelectedCandidate"),
            std::string::npos);
  EXPECT_EQ(output.custom_keymap_table().find(
                "Conversion\tCtrl Delete\tDeleteSelectedCandidate"),
            std::string::npos);
}

TEST_F(
    ConfigHandlerTest,
    CustomKeymapMigrationPreservesAlternateDeleteBindingWithLaterRows) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(),
                         "custom_keymap_alternate_with_later_rows.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  Config input;
  input.set_session_keymap(Config::CUSTOM);
  input.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Conversion\tRightCtrl Delete\tDeleteSelectedCandidate\n"
      "Conversion\tCtrl y\tBackspace\n"
      "Conversion\tON\tIMEOn\n");

  ConfigHandler::SetConfig(input);
  const Config output = ConfigHandler::GetCopiedConfig();
  EXPECT_NE(output.custom_keymap_table().find(
                "Conversion\tRightCtrl Delete\tDeleteSelectedCandidate"),
            std::string::npos);
  EXPECT_EQ(output.custom_keymap_table().find(
                "Conversion\tCtrl Delete\tDeleteSelectedCandidate"),
            std::string::npos);
}

TEST_F(ConfigHandlerTest,
       CustomKeymapMigrationFindsDeleteCommandAnywhereInSequence) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(),
                         "custom_keymap_alternate_command_sequence.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  Config input;
  input.set_session_keymap(Config::CUSTOM);
  input.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Conversion\tAlt Delete\tCancel | DeleteSelectedCandidate\n"
      "Conversion\tCtrl y\tBackspace\n");

  ConfigHandler::SetConfig(input);
  const Config output = ConfigHandler::GetCopiedConfig();
  EXPECT_EQ(output.custom_keymap_table().find(
                "Conversion\tCtrl Delete\tDeleteSelectedCandidate"),
            std::string::npos);
}

TEST_F(ConfigHandlerTest, CustomKeymapMigrationPreservesOccupiedCtrlDelete) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "custom_keymap_ctrl_delete_busy.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  Config input;
  input.set_session_keymap(Config::CUSTOM);
  input.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Conversion\tCtrl Delete\tCancel\n");

  ConfigHandler::SetConfig(input);
  const Config output = ConfigHandler::GetCopiedConfig();
  EXPECT_NE(output.custom_keymap_table().find(
                "Conversion\tCtrl Delete\tCancel"),
            std::string::npos);
  EXPECT_EQ(output.custom_keymap_table().find(
                "Conversion\tCtrl Delete\tDeleteSelectedCandidate"),
            std::string::npos);
  // Ctrl Delete is the user's: Zenz's fix gets no binding of it either.
  EXPECT_EQ(output.custom_keymap_table().find("RevertZenzToMozc"),
            std::string::npos);
}

// A binding of Ctrl Delete for Zenz's fix in the table is the user's, kept
// as it is.
TEST_F(ConfigHandlerTest, CustomKeymapMigrationKeepsUserZenzCtrlDelete) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "zenz_ctrl_delete_user.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  const std::string table =
      "status\tkey\tcommand\n"
      "Conversion\tCtrl Delete\tDeleteSelectedCandidate\n"
      "ZenzConversion\tCtrl Delete\tCommit\n";
  Config input;
  input.set_session_keymap(Config::CUSTOM);
  input.set_custom_keymap_table(table);
  ConfigHandler::SetConfig(input);
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(),
            absl::StrCat(table, kRetryRows));
}

// Space opens the candidates of the text on screen: no migration binds it to
// bring back Mozc's text from Zenz's fix.  Ctrl Delete does, as in the
// presets, where it is the default's.
TEST_F(ConfigHandlerTest, CustomKeymapMigrationBindsZenzRevertToCtrlDelete) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "zenz_space_migration.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  Config config;
  config.set_session_keymap(Config::CUSTOM);
  const std::string table =
      "status\tkey\tcommand\n"
      "Conversion\tSpace\tConvertNext\n"
      "Conversion\tEnter\tCommit\n";
  config.set_custom_keymap_table(table);
  ConfigHandler::SetConfig(config);

  const std::string migrated =
      ConfigHandler::GetCopiedConfig().custom_keymap_table();
  EXPECT_EQ(migrated, table +
                          "Conversion\tCtrl Delete\tDeleteSelectedCandidate\n"
                          "ZenzConversion\tCtrl Delete\tRevertZenzToMozc\n" +
                          std::string(kRetryRows));
  ConfigHandler::Reload();
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(), migrated);
}

// The row that bound Space to bring back Mozc's text (added by the first
// migration, or copied from a preset) is taken out once, on reload too, and
// the rest of the table stays as it was.
TEST_F(ConfigHandlerTest, CustomKeymapMigrationRemovesZenzSpaceRevert) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "zenz_space_removal.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  const std::string kept_head =
      "status\tkey\tcommand\n"
      "Conversion\tSpace\tConvertNext\n"
      "Conversion\tCtrl Delete\tDeleteSelectedCandidate\n";
  const std::string kept_tail =
      "ZenzConversion\tCtrl Space\tRevertZenzToMozc\n"
      "ZenzConversion\tEnter\tCommit\n";
  Config legacy;
  legacy.set_session_keymap(Config::CUSTOM);
  legacy.set_custom_keymap_migration_version(1);
  legacy.set_custom_keymap_table(
      kept_head + "ZenzConversion\tSpace\tRevertZenzToMozc\n" + kept_tail +
      "ZenzConversion\tSPACE\tRevertZenzToMozc\n");
  {
    std::ofstream ofs(config_file, std::ios::binary | std::ios::trunc);
    ASSERT_TRUE(ofs);
    const std::string bytes = legacy.SerializeAsString();
    ofs.write(bytes.data(), bytes.size());
    ASSERT_TRUE(ofs);
  }
  ConfigHandler::Reload();
  const std::string migrated =
      ConfigHandler::GetCopiedConfig().custom_keymap_table();
  EXPECT_EQ(migrated, kept_head + kept_tail +
                          "ZenzConversion\tCtrl Delete\tRevertZenzToMozc\n" +
                          std::string(kRetryRows));

  // Stored, and not migrated again.
  ConfigHandler::Reload();
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(), migrated);
  std::ifstream ifs(config_file, std::ios::binary);
  ASSERT_TRUE(ifs);
  Config stored;
  ASSERT_TRUE(stored.ParseFromIstream(&ifs));
  EXPECT_EQ(stored.custom_keymap_table(), migrated);

  // A table saved after this, with the row, is the user's choice and kept.
  Config chosen = ConfigHandler::GetCopiedConfig();
  chosen.set_custom_keymap_table(migrated +
                                 "ZenzConversion\tSpace\tRevertZenzToMozc\n");
  ConfigHandler::SetConfig(chosen);
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(),
            chosen.custom_keymap_table());
}

TEST_F(ConfigHandlerTest, CustomKeymapZenzMigrationPreservesUserSpaceRules) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "zenz_space_custom_rules.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  constexpr absl::string_view kZenzRevert =
      "ZenzConversion\tSpace\tRevertZenzToMozc";
  const std::vector<std::string> custom_tables = {
      // User explicitly selected a different Zenz action.
      "status\tkey\tcommand\n"
      "Conversion\tSpace\tConvertNext\n"
      "ZenzConversion\tSpace\tCommit\n",
      // Non-standard base action and multi-step command: leave untouched.
      "status\tkey\tcommand\n"
      "Conversion\tSpace\tConvertPrev\n",
      "status\tkey\tcommand\n"
      "Conversion\tSpace\tConvertNext|ConvertNext\n",
      // Missing base action and multiple base mappings are ambiguous.
      "status\tkey\tcommand\n"
      "Conversion\tEnter\tCommit\n",
      "status\tkey\tcommand\n"
      "Conversion\tSpace\tConvertNext\n"
      "Conversion\tSpace\tCommit\n",
  };
  for (const std::string& table : custom_tables) {
    Config config;
    config.set_session_keymap(Config::CUSTOM);
    config.set_custom_keymap_table(table);
    ConfigHandler::SetConfig(config);
    const std::string saved =
        ConfigHandler::GetCopiedConfig().custom_keymap_table();
    EXPECT_EQ(saved.find(kZenzRevert), std::string::npos);
    EXPECT_NE(saved.find(table.substr(table.find("\n") + 1)),
              std::string::npos);
  }
}

TEST_F(ConfigHandlerTest, LiveBackspaceMigrationAddsOnlyLiveRuleOnce) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "live_backspace_migration.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  Config config;
  config.set_session_keymap(Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Conversion\tBackspace\tCancel\n"
      "Conversion\tSpace\tConvertNext\n");
  ConfigHandler::SetConfig(config);
  const std::string table = ConfigHandler::GetCopiedConfig().custom_keymap_table();
  constexpr absl::string_view live_row =
      "LiveConversion\tBackspace\tBackspace";
  constexpr absl::string_view zenz_row =
      "ZenzConversion\tBackspace\tBackspace";
  const size_t live_pos = table.find(live_row);
  ASSERT_NE(live_pos, std::string::npos);
  EXPECT_EQ(table.find(live_row, live_pos + 1), std::string::npos);
  // Zenz correction inherits LiveConversion (live origin) or Conversion
  // (manual origin). It must not receive a shared Backspace override.
  EXPECT_EQ(table.find(zenz_row), std::string::npos);
  ConfigHandler::SetConfig(ConfigHandler::GetCopiedConfig());
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(), table);
  ConfigHandler::Reload();
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(), table);
}

TEST_F(ConfigHandlerTest, LiveBackspaceMigrationPreservesExplicitOverrides) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "live_backspace_overrides.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);
  Config config;
  config.set_session_keymap(Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Conversion\tBackspace\tCancel\n"
      "LiveConversion\tBackspace\tCommit\n");
  ConfigHandler::SetConfig(config);
  const std::string table = ConfigHandler::GetCopiedConfig().custom_keymap_table();
  EXPECT_NE(table.find("LiveConversion\tBackspace\tCommit"),
            std::string::npos);
  EXPECT_EQ(table.find("ZenzConversion\tBackspace\tBackspace"),
            std::string::npos);
  EXPECT_EQ(table.find("LiveConversion\tBackspace\tBackspace"),
            std::string::npos);
}

TEST_F(ConfigHandlerTest, LiveBackspaceMigrationWithExistingLiveBindingIsNoop) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "live_backspace_noop.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  // The missing terminal newline detects a no-op migration that needlessly
  // serializes a rewritten table without adding a new rule.
  const std::string original_table =
      "status\tkey\tcommand\n"
      "Conversion\tCtrl Delete\tDeleteSelectedCandidate\n"
      "ZenzConversion\tCtrl Delete\tRevertZenzToMozc\n"
      "Conversion\tBackspace\tCancel\n"
      "LiveConversion\tBackspace\tCommit";
  Config config;
  config.set_session_keymap(Config::CUSTOM);
  // Nothing at all to add: Ctrl+Z is in use, too.
  const std::string complete_table =
      absl::StrCat(original_table, "\nConversion\tCtrl z\tCommit");
  config.set_custom_keymap_table(complete_table);
  ConfigHandler::SetConfig(config);
  ASSERT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(),
            complete_table);
  // Only the retry key to add.
  config.set_custom_keymap_table(original_table);
  ConfigHandler::SetConfig(config);
  const std::string migrated_table =
      absl::StrCat(original_table, "\n", kRetryRows);
  ASSERT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(),
            migrated_table);

  // Verify that Reload() does not persist a needless migration.  A fixed
  // previous timestamp makes a spurious SetMetaData()/AtomicUpdate detectable.
  Config stored = ConfigHandler::GetCopiedConfig();
  stored.mutable_general_config()->set_last_modified_time(1000);
  const std::string saved_bytes = stored.SerializeAsString();
  {
    std::ofstream ofs(config_file, std::ios::binary | std::ios::trunc);
    ASSERT_TRUE(ofs);
    ofs.write(saved_bytes.data(), saved_bytes.size());
    ASSERT_TRUE(ofs);
  }
  ConfigHandler::Reload();
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(),
            migrated_table);
  std::ifstream ifs(config_file, std::ios::binary);
  ASSERT_TRUE(ifs);
  const std::string reloaded_bytes((std::istreambuf_iterator<char>(ifs)),
                                   std::istreambuf_iterator<char>());
  EXPECT_EQ(reloaded_bytes, saved_bytes);
}

TEST_F(ConfigHandlerTest, LiveBackspaceMigrationPreservesCustomZenzBinding) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "live_backspace_custom_zenz.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  Config config;
  config.set_session_keymap(Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Conversion\tBackspace\tCancel\n"
      "ZenzConversion\tBackspace\tCommit\n");
  ConfigHandler::SetConfig(config);
  const std::string migrated =
      ConfigHandler::GetCopiedConfig().custom_keymap_table();
  EXPECT_NE(migrated.find("LiveConversion\tBackspace\tBackspace"),
            std::string::npos);
  EXPECT_NE(migrated.find("ZenzConversion\tBackspace\tCommit"),
            std::string::npos);
  EXPECT_EQ(migrated.find("ZenzConversion\tBackspace\tBackspace"),
            std::string::npos);
  ConfigHandler::Reload();
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().custom_keymap_table(), migrated);
}

TEST_F(ConfigHandlerTest, SwitchingConfigFilesDoesNotReuseOldHash) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string first_path =
      FileUtil::JoinPath(temp_dir.path(), "hash_first.db");
  const std::string second_path =
      FileUtil::JoinPath(temp_dir.path(), "hash_second.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(first_path));
  ASSERT_OK(FileUtil::UnlinkIfExists(second_path));

  ConfigHandler::SetConfigFileNameForTesting(first_path);
  Config input;
  input.set_incognito_mode(true);
  ConfigHandler::SetConfig(input);
  ASSERT_TRUE(ConfigHandler::GetCopiedConfig().incognito_mode());

  // The second file does not exist.  Its empty config must not inherit the
  // fingerprint of the previously saved file.
  ConfigHandler::SetConfigFileNameForTesting(second_path);
  ASSERT_FALSE(ConfigHandler::GetCopiedConfig().incognito_mode());
  ConfigHandler::SetConfig(input);
  EXPECT_TRUE(ConfigHandler::GetCopiedConfig().incognito_mode());
  std::ifstream ifs(second_path, std::ios::binary);
  ASSERT_TRUE(ifs);
  Config persisted;
  ASSERT_TRUE(persisted.ParseFromIstream(&ifs));
  EXPECT_TRUE(persisted.incognito_mode());
}

TEST_F(ConfigHandlerTest, ReloadUpdatesDeduplicationHashes) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "hash_external_reload.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  Config input;
  input.set_incognito_mode(true);
  ConfigHandler::SetConfig(input);
  ASSERT_TRUE(ConfigHandler::GetCopiedConfig().incognito_mode());

  // Simulate a different process rewriting the same config file.
  Config external = ConfigHandler::GetCopiedConfig();
  external.set_incognito_mode(false);
  const std::string external_bytes = external.SerializeAsString();
  {
    std::ofstream ofs(config_file, std::ios::binary | std::ios::trunc);
    ASSERT_TRUE(ofs);
    ofs.write(external_bytes.data(), external_bytes.size());
    ASSERT_TRUE(ofs);
  }
  ConfigHandler::Reload();
  ASSERT_FALSE(ConfigHandler::GetCopiedConfig().incognito_mode());

  // Restoring the former value must not be suppressed by a stale hash.
  ConfigHandler::SetConfig(input);
  EXPECT_TRUE(ConfigHandler::GetCopiedConfig().incognito_mode());
  std::ifstream ifs(config_file, std::ios::binary);
  ASSERT_TRUE(ifs);
  Config persisted;
  ASSERT_TRUE(persisted.ParseFromIstream(&ifs));
  EXPECT_TRUE(persisted.incognito_mode());
}

TEST_F(ConfigHandlerTest, MissingConfigUsesTitiqProductDefaults) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "mozc_config_test_tmp");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);
  ConfigHandler::Reload();

  ExpectTitiqProductDefaults(ConfigHandler::GetCopiedConfig());
}

TEST_F(ConfigHandlerTest, PunctuationConversionOverridesLiveConversion) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "punctuation_conversion.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  Config input;
  input.set_use_auto_conversion(true);
  input.set_auto_conversion_key(Config::AUTO_CONVERSION_TOUTEN);
  input.set_use_live_conversion(true);
  input.set_use_zenz_live_correction(true);
  ConfigHandler::SetConfig(input);
  ConfigHandler::Reload();
  Config output = ConfigHandler::GetCopiedConfig();
  EXPECT_TRUE(output.use_auto_conversion());
  EXPECT_FALSE(output.use_live_conversion());
  EXPECT_TRUE(output.use_zenz_live_correction());
  EXPECT_EQ(output.auto_conversion_key(), Config::AUTO_CONVERSION_TOUTEN);

  // Switching back to live conversion must retain the Zenz preference.
  output.set_use_auto_conversion(false);
  output.set_use_live_conversion(true);
  ConfigHandler::SetConfig(output);
  ConfigHandler::Reload();
  output = ConfigHandler::GetCopiedConfig();
  EXPECT_FALSE(output.use_auto_conversion());
  EXPECT_TRUE(output.use_live_conversion());
  EXPECT_TRUE(output.use_zenz_live_correction());
}

// The settings could turn Zenz off as field 1003. That field is not read
// any more: Zenz is on after the update.
TEST_F(ConfigHandlerTest, ZenzOffOfEarlierSettingsIsNotRead) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "zenz_off_of_earlier_settings.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  Config input;
  input.set_use_live_conversion(false);
  std::string stored = input.SerializeAsString();
  // Field 1003, varint, false.
  stored += std::string("\xd8\x3e\x00", 3);
  {
    std::ofstream ofs(config_file, std::ios::binary | std::ios::trunc);
    ASSERT_TRUE(ofs);
    ofs << stored;
  }
  ConfigHandler::Reload();
  const Config output = ConfigHandler::GetCopiedConfig();
  EXPECT_FALSE(output.use_live_conversion());
  EXPECT_TRUE(output.use_zenz_live_correction());
  EXPECT_TRUE(output.use_rinna_reranking());
}

TEST_F(ConfigHandlerTest, PunctuationConversionNormalizesLegacyConfigOnReload) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "punctuation_legacy.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);

  // A legacy config may omit the field that Titiq now defaults to true.
  for (const bool explicit_live : {false, true}) {
    Config input;
    input.set_use_auto_conversion(true);
    input.set_use_zenz_live_correction(false);
    if (explicit_live) {
      input.set_use_live_conversion(true);
    }
    {
      std::ofstream ofs(config_file, std::ios::binary | std::ios::trunc);
      ASSERT_TRUE(ofs);
      ASSERT_TRUE(input.SerializeToOstream(&ofs));
    }
    ConfigHandler::Reload();
    const Config output = ConfigHandler::GetCopiedConfig();
    EXPECT_TRUE(output.use_auto_conversion());
    EXPECT_FALSE(output.use_live_conversion());
    EXPECT_FALSE(output.use_zenz_live_correction());
  }
}

TEST_F(ConfigHandlerTest, DirectCommitExplicitPreferenceSurvivesReload) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "direct_commit_preference.db");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);
  ConfigHandler::Reload();

  for (const bool enabled : {true, false}) {
    Config input = ConfigHandler::GetCopiedConfig();
    input.set_use_direct_commit(enabled);
    input.set_direct_commit_key(Config::DIRECT_COMMIT_QUESTION_MARK);
    ConfigHandler::SetConfig(input);
    ConfigHandler::Reload();
    const Config output = ConfigHandler::GetCopiedConfig();
    EXPECT_TRUE(output.has_use_direct_commit());
    EXPECT_EQ(output.use_direct_commit(), enabled);
    EXPECT_EQ(output.direct_commit_key(), Config::DIRECT_COMMIT_QUESTION_MARK);
  }
}

TEST_F(ConfigHandlerTest, TitiqProductDefaultsPreserveExplicitSettings) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "mozc_config_test_tmp");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);
  ConfigHandler::Reload();

  Config input;
  input.set_use_live_conversion(false);
  input.set_show_live_conversion_ruby_window(false);
  input.set_show_candidate_window_on_initial_conversion(false);
  input.set_use_direct_commit(false);
  input.set_direct_commit_key(0);
  input.set_use_zenz_live_correction(false);
  input.set_use_rinna_reranking(false);
  input.set_use_realtime_conversion(true);

  ConfigHandler::SetConfig(input);
  const Config output = ConfigHandler::GetCopiedConfig();

  EXPECT_FALSE(output.use_live_conversion());
  EXPECT_FALSE(output.show_live_conversion_ruby_window());
  EXPECT_FALSE(output.show_candidate_window_on_initial_conversion());
  EXPECT_FALSE(output.use_direct_commit());
  EXPECT_EQ(output.direct_commit_key(), 0);
  EXPECT_FALSE(output.use_zenz_live_correction());
  EXPECT_FALSE(output.use_rinna_reranking());
  EXPECT_TRUE(output.use_realtime_conversion());
}

// Strict reading is opt-in. Missing fields must remain OFF, while an explicit
// ON preference must survive persistence and reload.
// A legacy on-disk config may contain only field 1011. Normalization must
// preserve that choice for all three new fields without rewriting the file.
TEST_F(ConfigHandlerTest, OnlyConfirmedMigrationReleasesLegacyHistory) {
  TempDirectory dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(dir.path(), "legacy.db");
  Config legacy;
  legacy.set_use_history_suggest(false);
  ASSERT_OK(FileUtil::SetContents(file, legacy.SerializeAsString()));
  ConfigHandler::SetConfigFileNameForTesting(file);
  Config initial = ConfigHandler::GetCopiedConfig();
  ASSERT_FALSE(initial.use_history_suggest());
  EXPECT_EQ(initial.history_learning_level(), Config::DEFAULT_HISTORY);

  // A full reset, a CAS from an old editor and a field omitted in a key
  // command cannot consent on the user's behalf.
  ASSERT_TRUE(ConfigHandler::SetConfig(ConfigHandler::GetProductDefaultConfig()));
  ConfigHandler::Reload();
  initial = ConfigHandler::GetCopiedConfig();
  ASSERT_FALSE(initial.use_history_suggest());
  using Result = ConfigHandler::UpdateResult;
  Config next = initial;
  next.clear_use_history_suggest();
  next.set_history_learning_level(Config::NO_HISTORY);
  Config disabled;
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(initial, next, &disabled),
            Result::kSuccess);
  ASSERT_FALSE(disabled.use_history_suggest());
  next = disabled;
  next.set_use_history_suggest(true);
  next.set_auto_history_suggest(false);
  Config saved;
  EXPECT_EQ(ConfigHandler::CompareAndSetConfig(disabled, next, &saved, true),
            Result::kFailure);

  next = disabled;
  next.set_history_learning_level(Config::READ_ONLY);
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(disabled, next, &initial),
            Result::kSuccess);
  next = initial;
  next.set_use_history_suggest(true);
  next.set_auto_history_suggest(false);
  Config unrelated = next;
  unrelated.set_history_learning_level(Config::DEFAULT_HISTORY);
  EXPECT_EQ(ConfigHandler::CompareAndSetConfig(initial, unrelated, &saved, true),
            Result::kFailure);
  ASSERT_OK(FileUtil::CreateDirectory(file + ".tmp"));
  EXPECT_EQ(ConfigHandler::CompareAndSetConfig(initial, next, &saved, true),
            Result::kFailure);
  EXPECT_FALSE(ConfigHandler::GetCopiedConfig().use_history_suggest());
  ASSERT_OK(FileUtil::RemoveDirectory(file + ".tmp"));
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(initial, next, &saved, true),
            Result::kSuccess);
  EXPECT_EQ(ConfigHandler::CompareAndSetConfig(initial, next, &saved, true),
            Result::kConflict);
  ConfigHandler::Reload();
  const Config reopened = ConfigHandler::GetCopiedConfig();
  EXPECT_TRUE(reopened.use_history_suggest());
  EXPECT_FALSE(reopened.auto_history_suggest());
  EXPECT_EQ(reopened.history_learning_level(), Config::READ_ONLY);
}

TEST_F(ConfigHandlerTest, MigrationProtectsTheOriginalFile) {
  TempDirectory dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(dir.path(), "original.db");
  Config legacy;
  legacy.set_use_history_suggest(false);
  ASSERT_OK(FileUtil::SetContents(file, legacy.SerializeAsString()));
  ConfigHandler::SetConfigFileNameForTesting(file);
  const Config initial = ConfigHandler::GetCopiedConfig();
  Config next = initial;
  next.set_use_history_suggest(true);
  next.set_auto_history_suggest(false);
  legacy.set_incognito_mode(true);
  ASSERT_OK(FileUtil::SetContents(file, legacy.SerializeAsString()));
  Config saved;
  EXPECT_NE(ConfigHandler::CompareAndSetConfig(initial, next, &saved, true),
            ConfigHandler::UpdateResult::kSuccess);
  EXPECT_EQ(FileUtil::GetContents(file).value_or(""), legacy.SerializeAsString());
  EXPECT_FALSE(ConfigHandler::GetCopiedConfig().use_history_suggest());
}

TEST_F(ConfigHandlerTest, CorruptSettingsFailClosedUntilExplicitReset) {
  TempDirectory dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(dir.path(), "broken.db");
  using Result = ConfigHandler::UpdateResult;
  for (const std::string bytes : {"", "invalid"}) {
    ASSERT_OK(FileUtil::SetContents(file, bytes));
    ConfigHandler::SetConfigFileNameForTesting(file);
    const Config locked = ConfigHandler::GetCopiedConfig();
    ASSERT_TRUE(locked.config_recovery_required());
    EXPECT_TRUE(locked.incognito_mode());
    EXPECT_FALSE(locked.use_history_suggest());
    EXPECT_EQ(locked.history_learning_level(), Config::NO_HISTORY);
    EXPECT_FALSE(locked.learn_typing_corrections());
    Config defaults = ConfigHandler::GetProductDefaultConfig();
    Config committed;
    EXPECT_FALSE(ConfigHandler::SetConfig(defaults));
    EXPECT_EQ(ConfigHandler::CompareAndSetConfig(locked, defaults, &committed),
              Result::kFailure);
    EXPECT_EQ(FileUtil::GetContents(file).value_or("lost"), bytes);
    ConfigHandler::Reload();
    EXPECT_TRUE(ConfigHandler::GetCopiedConfig().config_recovery_required());
    defaults.set_use_history_suggest(false);
    ASSERT_EQ(ConfigHandler::CompareAndSetConfig(
                  locked, defaults, &committed, false, true),
              Result::kSuccess);
    ConfigHandler::Reload();
    EXPECT_FALSE(ConfigHandler::GetCopiedConfig().has_config_recovery_required());
    EXPECT_FALSE(ConfigHandler::GetCopiedConfig().use_history_suggest());
  }
}

TEST_F(ConfigHandlerTest, CompareAndSetConfigReturnsCommittedSnapshot) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(temp_dir.path(), "cas.db");
  ConfigHandler::SetConfigFileNameForTesting(file);
  using Result = ConfigHandler::UpdateResult;
  const Config initial = ConfigHandler::GetCopiedConfig();
  Config pending = initial;
  pending.set_use_emoji_conversion(!initial.use_emoji_conversion());
  Config committed;
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(initial, pending, &committed),
            Result::kSuccess);
  EXPECT_EQ(committed.SerializeAsString(),
            ConfigHandler::GetCopiedConfig().SerializeAsString());
  EXPECT_TRUE(committed.general_config().has_last_modified_time());
  EXPECT_EQ(committed.use_emoji_conversion(), pending.use_emoji_conversion());

  // Stale writers cannot overwrite the first save.
  Config untouched;
  untouched.set_verbose_level(42);
  EXPECT_EQ(ConfigHandler::CompareAndSetConfig(initial, initial, &untouched),
            Result::kConflict);
  EXPECT_EQ(untouched.verbose_level(), 42);
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().SerializeAsString(),
            committed.SerializeAsString());

  // A second apply from the exact acknowledgement succeeds, including a reset
  // whose edit base is deliberately independent of the server snapshot.
  const Config defaults = ConfigHandler::GetProductDefaultConfig();
  Config second;
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(committed, defaults, &second),
            Result::kSuccess);
  EXPECT_EQ(second.SerializeAsString(),
            ConfigHandler::GetCopiedConfig().SerializeAsString());
  Config same;
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(second, second, &same),
            Result::kSuccess);
  EXPECT_EQ(second.SerializeAsString(), same.SerializeAsString());
}

TEST_F(ConfigHandlerTest, CompareAndSetConfigNoOpDoesNotRepublish) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  ConfigHandler::SetConfigFileNameForTesting(
      FileUtil::JoinPath(temp_dir.path(), "cas_no_op.db"));
  using Result = ConfigHandler::UpdateResult;
  const Config initial = ConfigHandler::GetCopiedConfig();
  Config requested = initial;
  requested.set_use_emoji_conversion(!initial.use_emoji_conversion());
  Config first;
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(initial, requested, &first),
            Result::kSuccess);
  const auto published = ConfigHandler::GetSharedConfig();
  Config same = first;
  same.mutable_general_config()->set_last_modified_time(1);
  same.mutable_general_config()->set_last_modified_product_version("old");
  same.mutable_general_config()->set_platform("old");
#ifdef NDEBUG
  same.set_verbose_level(0);
#endif
  Config committed;
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(first, same, &committed),
            Result::kSuccess);
  EXPECT_EQ(ConfigHandler::GetSharedConfig(), published);
  EXPECT_EQ(committed.SerializeAsString(), first.SerializeAsString());

  ConfigHandler::Reload();
  const auto reloaded = ConfigHandler::GetSharedConfig();
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(*reloaded, same, &committed),
            Result::kSuccess);
  EXPECT_EQ(ConfigHandler::GetSharedConfig(), reloaded);
}

TEST_F(ConfigHandlerTest, CompareAndSetConfigWriteFailureDoesNotPublish) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(
      FileUtil::JoinPath(temp_dir.path(), "missing_parent"), "config.db");
  ConfigHandler::SetConfigFileNameForTesting(file);
  const Config initial = ConfigHandler::GetCopiedConfig();
  Config pending = initial;
  pending.set_use_emoji_conversion(!initial.use_emoji_conversion());
  Config committed;
  committed.set_verbose_level(42);
  using Result = ConfigHandler::UpdateResult;
  EXPECT_EQ(ConfigHandler::CompareAndSetConfig(initial, pending, &committed),
            Result::kFailure);
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().SerializeAsString(),
            initial.SerializeAsString());
  EXPECT_EQ(committed.verbose_level(), 42);
  EXPECT_EQ(ConfigHandler::CompareAndSetConfig(initial, pending, &committed),
            Result::kFailure);
}

TEST_F(ConfigHandlerTest, LegacyConfigWriteFailureAppliesAndRetries) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string parent = FileUtil::JoinPath(temp_dir.path(), "missing_parent");
  const std::string file = FileUtil::JoinPath(parent, "config.db");
  ConfigHandler::SetConfigFileNameForTesting(file);
  Config pending = ConfigHandler::GetCopiedConfig();
  pending.set_incognito_mode(true);
  EXPECT_FALSE(ConfigHandler::SetConfig(pending));
  const Config runtime = ConfigHandler::GetCopiedConfig();
  EXPECT_TRUE(runtime.incognito_mode());
  // The identical runtime value is not a persisted no-op.
  EXPECT_FALSE(ConfigHandler::SetConfig(runtime));
  Config committed;
  using Result = ConfigHandler::UpdateResult;
  const Config before_retry = ConfigHandler::GetCopiedConfig();
  EXPECT_EQ(ConfigHandler::CompareAndSetConfig(before_retry, before_retry,
                                               &committed),
            Result::kFailure);
  ASSERT_TRUE(FileUtil::CreateDirectory(parent).ok());
  const Config current = ConfigHandler::GetCopiedConfig();
  ASSERT_EQ(ConfigHandler::CompareAndSetConfig(current, current, &committed),
            Result::kSuccess);
  ConfigHandler::Reload();
  EXPECT_TRUE(ConfigHandler::GetCopiedConfig().incognito_mode());
}

TEST_F(ConfigHandlerTest, CompareAndSetConfigAllowsOnlyOneConcurrentWriter) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string file = FileUtil::JoinPath(temp_dir.path(), "concurrent.db");
  ConfigHandler::SetConfigFileNameForTesting(file);
  const Config initial = ConfigHandler::GetCopiedConfig();
  Config a = initial;
  a.set_use_emoji_conversion(!initial.use_emoji_conversion());
  Config b = initial;
  b.set_incognito_mode(!initial.incognito_mode());
  using Result = ConfigHandler::UpdateResult;
  Result result_a = Result::kFailure;
  Result result_b = Result::kFailure;
  absl::Notification start;
  Thread first([&] {
    start.WaitForNotification();
    Config committed;
    result_a = ConfigHandler::CompareAndSetConfig(initial, a, &committed);
  });
  Thread second([&] {
    start.WaitForNotification();
    Config committed;
    result_b = ConfigHandler::CompareAndSetConfig(initial, b, &committed);
  });
  start.Notify();
  first.Join();
  second.Join();
  EXPECT_TRUE((result_a == Result::kSuccess && result_b == Result::kConflict) ||
              (result_b == Result::kSuccess && result_a == Result::kConflict));
}

TEST_F(ConfigHandlerTest, SetMetadata) {
  auto make_Config_with_clock = [](int seconds, bool incognito) {
    Config input = ConfigHandler::DefaultConfig();
    input.set_incognito_mode(incognito);
    ClockMock clock(absl::FromUnixSeconds(seconds));
    Clock::SetClockForUnitTest(&clock);
    ConfigHandler::SetConfig(input);
    Clock::SetClockForUnitTest(nullptr);
    return ConfigHandler::GetCopiedConfig();
  };

  {
    const Config input1 = make_Config_with_clock(1000, false);
    const Config input2 = make_Config_with_clock(1000, false);
    const Config input3 = make_Config_with_clock(1001, false);

    // Don't update the config as long as the content is the same.
    EXPECT_EQ(absl::StrCat(input1), absl::StrCat(input2));
    EXPECT_EQ(absl::StrCat(input2), absl::StrCat(input3));
  }

  {
    const Config input1 = make_Config_with_clock(1000, true);
    const Config input2 = make_Config_with_clock(1000, false);
    const Config input3 = make_Config_with_clock(1001, true);

    EXPECT_EQ(input1.general_config().last_modified_time(), 1000);
    EXPECT_EQ(input2.general_config().last_modified_time(), 1000);
    EXPECT_EQ(input3.general_config().last_modified_time(), 1001);
  }
}

TEST_F(ConfigHandlerTest, SetConfig_IdentityCheck) {
  Config input;

  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string config_file =
      FileUtil::JoinPath(temp_dir.path(), "mozc_config_test_tmp");
  ASSERT_OK(FileUtil::UnlinkIfExists(config_file));
  ConfigHandler::SetConfigFileNameForTesting(config_file);
  EXPECT_EQ(ConfigHandler::GetConfigFileNameForTesting(), config_file);
  ConfigHandler::Reload();

  ConfigHandler::GetDefaultConfig(&input);
  input.set_incognito_mode(true);
#ifndef NDEBUG
  input.set_verbose_level(2);
#endif  // NDEBUG

  ClockMock clock1(absl::FromUnixSeconds(1000));

  Clock::SetClockForUnitTest(&clock1);
  ConfigHandler::SetConfig(input);
  std::shared_ptr<const config::Config> output1 =
      ConfigHandler::GetSharedConfig();

  ClockMock clock2(absl::FromUnixSeconds(1001));
  Clock::SetClockForUnitTest(&clock2);
  ConfigHandler::SetConfig(input);
  std::shared_ptr<const config::Config> output2 =
      ConfigHandler::GetSharedConfig();

  // As SetConfig() is called twice with the same config,
  // GetSharedConfig() must return the identical (including metadata!) config.
  // This also means no actual storage write access happened.
  EXPECT_EQ(absl::StrCat(*output1), absl::StrCat(*output2));
  Clock::SetClockForUnitTest(nullptr);
}

TEST_F(ConfigHandlerTest, ConfigFileNameConfig) {
  const std::string config_file = absl::StrCat("config", kConfigVersion, ".db");
  const std::string filename =
      FileUtil::JoinPath(SystemUtil::GetUserProfileDirectory(), config_file);
  ASSERT_OK(FileUtil::UnlinkIfExists(filename));
  Config input;
  ConfigHandler::SetConfig(input);
  EXPECT_OK(FileUtil::FileExists(filename));
}

TEST_F(ConfigHandlerTest, SetConfigFileName) {
  Config mozc_config;
  const bool default_incognito_mode = mozc_config.incognito_mode();
  mozc_config.set_incognito_mode(!default_incognito_mode);
  ConfigHandler::SetConfig(mozc_config);
  ConfigHandler::SetConfigFileNameForTesting(
      "memory://set_config_file_name_test.db");
  // After SetConfigFileName called, settings are set as default.
  EXPECT_EQ(ConfigHandler::GetSharedConfig()->incognito_mode(),
            default_incognito_mode);
}

#if !defined(__ANDROID__)
// Temporarily disable this test because FileUtil::CopyFile fails on
// Android for some reason.
TEST_F(ConfigHandlerTest, LoadTestConfig) {
  // TODO(yukawa): Generate test data automatically so that we can keep
  //     the compatibility among variety of config files.
  // TODO(yukawa): Enumerate test data in the directory automatically.
  constexpr std::array<absl::string_view, 1> kDataFiles = {
      "mac_config1.db",
  };

  for (absl::string_view file_name : kDataFiles) {
    const std::string src_path = mozc::testing::GetSourceFileOrDie(
        {"data", "test", "config", file_name});
    const std::string dest_path =
        FileUtil::JoinPath(SystemUtil::GetUserProfileDirectory(), file_name);
    ASSERT_OK(FileUtil::CopyFile(src_path, dest_path))
        << "Copy failed: " << src_path << " to " << dest_path;

    ConfigHandler::SetConfigFileNameForTesting(
        absl::StrCat("user://", file_name));
    ConfigHandler::Reload();
  }
}
#endif  // !__ANDROID__

TEST_F(ConfigHandlerTest, GetDefaultConfig) {
  Config output;

  output.Clear();
  ConfigHandler::GetDefaultConfig(&output);
#ifdef __APPLE__
  EXPECT_EQ(output.session_keymap(), Config::KOTOERI);
#elif defined(OS_CHROMEOS)  // __APPLE__
  EXPECT_EQ(output.session_keymap(), Config::CHROMEOS);
#else   // __APPLE__ || OS_CHROMEOS
  EXPECT_EQ(output.session_keymap(), Config::MSIME);
#endif  // __APPLE__ || OS_CHROMEOS

  EXPECT_FALSE(output.has_use_live_conversion());
  EXPECT_FALSE(output.has_show_live_conversion_ruby_window());
  EXPECT_FALSE(output.has_show_candidate_window_on_initial_conversion());
  EXPECT_FALSE(output.has_use_direct_commit());
  EXPECT_FALSE(output.has_direct_commit_key());
  EXPECT_FALSE(output.has_use_zenz_live_correction());
  EXPECT_FALSE(output.has_use_realtime_conversion());
  EXPECT_EQ(output.live_conversion_min_key_length(), 2);
  EXPECT_EQ(output.character_form_rules_size(), 13);

  struct TestCase {
    absl::string_view group;
    Config::CharacterForm preedit_character_form;
    Config::CharacterForm conversion_character_form;
  };

  constexpr std::array<TestCase, 13> kTestCases = {{
      // "ア"
      {"ア", Config::FULL_WIDTH, Config::FULL_WIDTH},
      {"A", Config::HALF_WIDTH, Config::HALF_WIDTH},
      {"0", Config::HALF_WIDTH, Config::HALF_WIDTH},
      {"(){}[]", Config::FULL_WIDTH, Config::LAST_FORM},
      {".,", Config::FULL_WIDTH, Config::LAST_FORM},
      // "。、",
      {"。、", Config::FULL_WIDTH, Config::FULL_WIDTH},
      // "・「」"
      {"・「」", Config::FULL_WIDTH, Config::FULL_WIDTH},
      {"\"'", Config::FULL_WIDTH, Config::LAST_FORM},
      {":;", Config::FULL_WIDTH, Config::LAST_FORM},
      {"#%&@$^_|`\\", Config::FULL_WIDTH, Config::LAST_FORM},
      {"~", Config::FULL_WIDTH, Config::LAST_FORM},
      {"<>=+-/*", Config::FULL_WIDTH, Config::LAST_FORM},
      {"?!", Config::FULL_WIDTH, Config::LAST_FORM},
  }};
  EXPECT_EQ(output.character_form_rules_size(), kTestCases.size());
  for (size_t i = 0; i < kTestCases.size(); ++i) {
    EXPECT_EQ(output.character_form_rules(i).group(), kTestCases[i].group);
    EXPECT_EQ(output.character_form_rules(i).preedit_character_form(),
              kTestCases[i].preedit_character_form);
    EXPECT_EQ(output.character_form_rules(i).conversion_character_form(),
              kTestCases[i].conversion_character_form);
  }
}

TEST_F(ConfigHandlerTest, ProductDefaultConfig) {
  ExpectTitiqProductDefaults(ConfigHandler::GetProductDefaultConfig());
}

TEST_F(ConfigHandlerTest, DefaultConfig) {
  Config config;
  ConfigHandler::GetDefaultConfig(&config);
  EXPECT_EQ(absl::StrCat(ConfigHandler::DefaultConfig()), absl::StrCat(config));
}

// Returns concatenated serialized data of |Config::character_form_rules|.
std::string ExtractCharacterFormRules(const Config& config) {
  std::string rules;
  for (size_t i = 0; i < config.character_form_rules_size(); ++i) {
    EXPECT_TRUE(config.character_form_rules(i).AppendToString(&rules));
  }
  return rules;
}

TEST_F(ConfigHandlerTest, ConcurrentAccess) {
  std::vector<Config> configs;

  {
    Config config;
    ConfigHandler::GetDefaultConfig(&config);
    configs.push_back(config);
  }
  {
    Config config;
    ConfigHandler::GetDefaultConfig(&config);
    config.clear_character_form_rules();
    {
      auto* rule = config.add_character_form_rules();
      rule->set_group("0");
      rule->set_preedit_character_form(Config::HALF_WIDTH);
      rule->set_conversion_character_form(Config::HALF_WIDTH);
    }
    {
      auto* rule = config.add_character_form_rules();
      rule->set_group("A");
      rule->set_preedit_character_form(Config::LAST_FORM);
      rule->set_conversion_character_form(Config::LAST_FORM);
    }
    configs.push_back(config);
  }
  {
    Config config;
    ConfigHandler::GetDefaultConfig(&config);
    {
      auto* rule = config.add_character_form_rules();
      rule->set_group("0");
      rule->set_preedit_character_form(Config::HALF_WIDTH);
      rule->set_conversion_character_form(Config::HALF_WIDTH);
    }
    {
      auto* rule = config.add_character_form_rules();
      rule->set_group("A");
      rule->set_preedit_character_form(Config::LAST_FORM);
      rule->set_conversion_character_form(Config::LAST_FORM);
    }
    configs.push_back(config);
  }

  // Since |ConfigHandler::SetConfig()| actually updates some metadata in
  // |GeneralConfig|, the returned object from |ConfigHandler::GetConfig()|
  // is not predictable.  Hence we only make sure that
  // |Config::character_form_rules()| is one of expected values.
  absl::flat_hash_set<std::string> character_form_rules_set;
  for (const auto& config : configs) {
    character_form_rules_set.insert(ExtractCharacterFormRules(config));
  }

  // Before starting concurrent test, check to see if it works in single
  // thread.
  for (const auto& config : configs) {
    // Update the global config.
    ConfigHandler::SetConfig(config);

    // Check to see if the returned config contains one of expected
    // |Config::character_form_rules()|.
    const auto& rules =
        ExtractCharacterFormRules(ConfigHandler::GetCopiedConfig());
    ASSERT_TRUE(character_form_rules_set.contains(rules));
  }

  {
    absl::Notification cancel;

    std::vector<Thread> set_threads;
    for (int i = 0; i < 2; ++i) {
      set_threads.push_back(Thread([&cancel, &configs] {
        absl::BitGen gen;
        while (!cancel.HasBeenNotified()) {
          const size_t next_index = absl::Uniform(gen, 0u, configs.size());
          ConfigHandler::SetConfig(configs[next_index]);
        }
      }));
    }

    std::vector<Thread> get_threads;
    for (int i = 0; i < 4; ++i) {
      get_threads.push_back(Thread([&cancel, &character_form_rules_set] {
        while (!cancel.HasBeenNotified()) {
          const auto& rules =
              ExtractCharacterFormRules(ConfigHandler::GetCopiedConfig());
          EXPECT_TRUE(character_form_rules_set.contains(rules));
        }
      }));
    }

    // Wait for a while to see if everything goes well.
    // 250 msec is good enough to crash the code if it is not guarded by
    // the lock, but feel free to change the duration.  It is basically an
    // arbitrary number.
    absl::SleepFor(absl::Milliseconds(250));

    cancel.Notify();
    for (auto& set_thread : set_threads) {
      set_thread.Join();
    }
    for (auto& get_thread : get_threads) {
      get_thread.Join();
    }
  }
}

TEST_F(ConfigHandlerTest, GetSharedConfig) {
  auto config1 = ConfigHandler::GetSharedConfig();
  auto config2 = ConfigHandler::GetSharedConfig();
  EXPECT_EQ(config1, config2);

  Config config = *config1;
  config.set_incognito_mode(true);
  ConfigHandler::SetConfig(config);
  auto config3 = ConfigHandler::GetSharedConfig();
  EXPECT_NE(config1, config3);
  EXPECT_NE(config2, config3);

  auto config4 = ConfigHandler::GetSharedConfig();
  EXPECT_EQ(config3, config4);
}

// Missing is not an explicit user choice: old profiles enable the feature on
// upgrade. A saved false remains false; neither normalization nor reload may
// rewrite the original config file merely to resolve this default.
TEST_F(ConfigHandlerTest, EnglishFeatureUpgradeDefaultAndExplicitChoices) {
  for (const int state : {-1, 0, 1}) {
    TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
    const std::string file = FileUtil::JoinPath(
        temp_dir.path(), "english_feature_upgrade.db");
    Config legacy;
    if (state >= 0) {
      legacy.set_enable_english_input_exceptions(state == 1);
    }
    const std::string serialized = legacy.SerializeAsString();
    {
      std::ofstream ofs(file, std::ios::binary | std::ios::trunc);
      ASSERT_TRUE(ofs);
      ofs.write(serialized.data(), serialized.size());
      ASSERT_TRUE(ofs);
    }
    ConfigHandler::SetConfigFileNameForTesting(file);
    const Config loaded = ConfigHandler::GetCopiedConfig();
    EXPECT_EQ(loaded.enable_english_input_exceptions(), state != 0);
    EXPECT_TRUE(loaded.has_enable_english_input_exceptions());
    ConfigHandler::Reload();
    EXPECT_EQ(ConfigHandler::GetCopiedConfig()
                  .enable_english_input_exceptions(), state != 0);
    std::ifstream ifs(file, std::ios::binary);
    ASSERT_TRUE(ifs);
    Config persisted;
    ASSERT_TRUE(persisted.ParseFromIstream(&ifs));
    EXPECT_EQ(persisted.has_enable_english_input_exceptions(), state >= 0);
    if (state >= 0) {
      EXPECT_EQ(persisted.enable_english_input_exceptions(), state == 1);
    }
  }
}

TEST_F(ConfigHandlerTest, EnglishPresetsDefaultOnAndCatalogIsConservative) {
  const Config defaults = ConfigHandler::GetProductDefaultConfig();
  EXPECT_TRUE(defaults.enable_english_input_exceptions());
  EXPECT_TRUE(defaults.auto_update_english_presets());
  const auto& catalog = ConfigHandler::RecommendedEnglishInputExceptions();
  ASSERT_FALSE(catalog.empty());
  ASSERT_EQ(defaults.english_input_exceptions_size(), catalog.size());
  absl::flat_hash_set<std::string> ids;
  int automatic = 0;
  int candidate_only = 0;
  for (const auto& row : defaults.english_input_exceptions()) {
    ASSERT_TRUE(ids.insert(row.system_preset_id()).second);
    EXPECT_EQ(row.input(), row.system_preset_id());
    EXPECT_TRUE(row.enabled());
    EXPECT_GE(row.input().size(), 2);
    EXPECT_LE(row.input().size(), 64);
    EXPECT_FALSE(row.preferred().empty());
    EXPECT_LE(row.preferred().size(), 128);
    for (const unsigned char c : row.input()) {
      EXPECT_GE(c, 'a');
      EXPECT_LE(c, 'z');
    }
    for (const unsigned char c : row.preferred()) {
      EXPECT_GE(c, 0x21);
      EXPECT_LE(c, 0x7e);
    }
    if (row.behavior() == Config::EnglishInputException::AUTO_ASCII) {
      ++automatic;
    } else {
      EXPECT_EQ(row.behavior(),
                Config::EnglishInputException::CANDIDATE_ONLY);
      ++candidate_only;
    }
  }
  EXPECT_EQ(automatic + candidate_only,
            defaults.english_input_exceptions_size());
}

TEST_F(ConfigHandlerTest, YouTubePresetUsesAutomaticAsciiMode) {
  const Config defaults = ConfigHandler::GetProductDefaultConfig();
  int youtube_count = 0;
  for (const auto& entry : defaults.english_input_exceptions()) {
    if (entry.input() != "youtube") {
      continue;
    }
    ++youtube_count;
    EXPECT_EQ(entry.preferred(), "YouTube");
    EXPECT_TRUE(entry.enabled());
    EXPECT_EQ(entry.system_preset_id(), "youtube");
    EXPECT_EQ(entry.behavior(), Config::EnglishInputException::AUTO_ASCII);
  }
  EXPECT_EQ(youtube_count, 1);
}

TEST_F(ConfigHandlerTest, EnglishPresetsRespectCustomEditsAndTombstones) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string file =
      FileUtil::JoinPath(temp_dir.path(), "english_presets_custom.db");
  ConfigHandler::SetConfigFileNameForTesting(file);
  Config config = ConfigHandler::GetProductDefaultConfig();
  ASSERT_GT(config.english_input_exceptions_size(), 0);
  const std::string key = config.english_input_exceptions(0).input();
  auto* row = config.mutable_english_input_exceptions(0);
  row->set_preferred("CustomPreferred");
  row->clear_system_preset_id();
  config.add_suppressed_english_preset_ids(key);
  const int expected_count = config.english_input_exceptions_size();
  ConfigHandler::SetConfig(config);
  const Config first = ConfigHandler::GetCopiedConfig();
  ASSERT_EQ(first.english_input_exceptions_size(), expected_count);
  bool found = false;
  for (const auto& entry : first.english_input_exceptions()) {
    if (entry.input() == key) {
      EXPECT_EQ(entry.preferred(), "CustomPreferred");
      EXPECT_TRUE(entry.system_preset_id().empty());
      found = true;
    }
  }
  EXPECT_TRUE(found);
  ConfigHandler::Reload();
  const Config restored = ConfigHandler::GetCopiedConfig();
  EXPECT_EQ(restored.english_input_exceptions_size(), expected_count);
  bool still_custom = false;
  for (const auto& entry : restored.english_input_exceptions()) {
    if (entry.input() == key && entry.preferred() == "CustomPreferred" &&
        entry.system_preset_id().empty()) {
      still_custom = true;
    }
  }
  EXPECT_TRUE(still_custom);
}

TEST_F(ConfigHandlerTest, EnglishPresetDeletionAndAutoUpdateOff) {
  TempDirectory temp_dir = testing::MakeTempDirectoryOrDie();
  const std::string file =
      FileUtil::JoinPath(temp_dir.path(), "english_presets_delete.db");
  ConfigHandler::SetConfigFileNameForTesting(file);
  Config config = ConfigHandler::GetProductDefaultConfig();
  const int baseline = config.english_input_exceptions_size();
  ASSERT_GT(baseline, 0);
  const std::string removed = config.english_input_exceptions(0).input();
  config.mutable_english_input_exceptions()->DeleteSubrange(0, 1);
  config.add_suppressed_english_preset_ids(removed);
  ConfigHandler::SetConfig(config);
  ConfigHandler::Reload();
  Config restored = ConfigHandler::GetCopiedConfig();
  EXPECT_EQ(restored.english_input_exceptions_size(), baseline - 1);
  for (const auto& row : restored.english_input_exceptions()) {
    EXPECT_NE(row.input(), removed);
  }
  restored.set_auto_update_english_presets(false);
  restored.clear_english_input_exceptions();
  ConfigHandler::SetConfig(restored);
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().english_input_exceptions_size(), 0);
  restored = ConfigHandler::GetCopiedConfig();
  restored.set_auto_update_english_presets(true);
  ConfigHandler::SetConfig(restored);
  EXPECT_EQ(ConfigHandler::GetCopiedConfig().english_input_exceptions_size(),
            baseline - 1);
}

}  // namespace
}  // namespace config
}  // namespace mozc
