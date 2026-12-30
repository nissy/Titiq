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

// Handler of mozc configuration.
#include "config/config_handler.h"

#include <atomic>
#include <cstdint>
#include <istream>
#include <iterator>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

#include "absl/base/no_destructor.h"
#include "absl/base/thread_annotations.h"
#include "absl/log/log.h"
#include "absl/strings/ascii.h"
#include "absl/strings/str_format.h"
#include "absl/strings/str_join.h"
#include "absl/strings/str_split.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/time.h"
#include "base/clock.h"
#include "base/config_file_stream.h"
#include "base/file_util.h"
#include "base/hash.h"
#include "base/port.h"
#include "base/process_mutex.h"
#include "base/strings/assign.h"
#include "base/system_util.h"
#include "base/thread.h"
#include "base/version.h"
#include "base/vlog.h"
#include "composer/key_event_util.h"
#include "composer/key_parser.h"
#include "config/keymap_table.h"
#include "config/roman_table_presets.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"

namespace mozc {
namespace config {
namespace {

constexpr absl::string_view kFileNamePrefix = "user://config";

constexpr uint32_t kTitiqDefaultDirectCommitKey =
    Config::DIRECT_COMMIT_KUTEN |
    Config::DIRECT_COMMIT_TOUTEN |
    Config::DIRECT_COMMIT_QUESTION_MARK |
    Config::DIRECT_COMMIT_EXCLAMATION_MARK |
    Config::DIRECT_COMMIT_OPEN_BRACKET |
    Config::DIRECT_COMMIT_CLOSE_BRACKET;

constexpr uint32_t kCustomKeymapMigrationVersion = 3;

// A default may be specialized for live/Zenz conversion only if the base
// binding is unambiguous. Use the same key identities as the running IME.
struct LegacyBinding {
  commands::KeyEvent pattern;
  int matches = 0;
  bool is_default = false;

  explicit LegacyBinding(absl::string_view key) {
    KeyParser::ParseKey(key, &pattern);
  }
  bool Overlaps(const commands::KeyEvent& event) const {
    return KeyEventUtil::KeyBindingPatternsOverlap(pattern, event);
  }
  void Observe(const commands::KeyEvent& event, bool default_command) {
    if (Overlaps(event)) {
      ++matches;
      is_default = matches == 1 && default_command &&
                   KeyEventUtil::GetModifiers(pattern) ==
                       KeyEventUtil::GetModifiers(event);
    }
  }
};

// Space with Zenz's fix shown, bound to bring back Mozc's text: the row the
// first migration added, and the presets had, before Space opened the
// candidates of the text on screen as it does now.
bool IsZenzSpaceRevertRow(absl::string_view line) {
  const std::vector<absl::string_view> cells =
      absl::StrSplit(absl::StripAsciiWhitespace(line), '\t');
  if (cells.size() != 3 ||
      absl::StripAsciiWhitespace(cells[0]) != "ZenzConversion" ||
      absl::StripAsciiWhitespace(cells[2]) != "RevertZenzToMozc") {
    return false;
  }
  commands::KeyEvent key;
  if (!KeyParser::ParseKey(absl::StripAsciiWhitespace(cells[1]), &key)) {
    return false;
  }
  const LegacyBinding space("Space");
  return space.Overlaps(key) && KeyEventUtil::GetModifiers(space.pattern) ==
                                    KeyEventUtil::GetModifiers(key);
}

// Whether Ctrl Z is bound in any state, or a row that cannot be read names
// it, or the retry command has a key already.
bool UsesRetryKey(const std::string& table) {
  const LegacyBinding ctrl_z("Ctrl z");
  std::istringstream stream(table);
  KeymapTableReader reader(stream);
  std::string row;
  while (reader.Read(row)) {
    const std::vector<absl::string_view> cells =
        absl::StrSplit(absl::StripAsciiWhitespace(row), '\t');
    if (cells.size() < 2) continue;
    commands::KeyEvent key;
    if (KeyParser::ParseKey(absl::StripAsciiWhitespace(cells[1]), &key) &&
        ctrl_z.Overlaps(key)) {
      return true;
    }
    if (cells.size() < 3) continue;
    for (absl::string_view step : absl::StrSplit(cells[2], '|')) {
      if (absl::StripAsciiWhitespace(step) == "RetryConversion") return true;
    }
  }
  return false;
}

bool MaybeMigrateTitiqCustomKeymap(Config* config) {
  const uint32_t version = config->custom_keymap_migration_version();
  if (version >= kCustomKeymapMigrationVersion ||
      config->session_keymap() != Config::CUSTOM ||
      config->custom_keymap_table().empty()) {
    return false;
  }

  std::string table;
  bool changed = false;
  if (version < 2) {
    // Version 2: Space opens the candidates whoever wrote the text (Ctrl
    // Delete brings back Mozc's text, below).
    std::vector<absl::string_view> kept;
    for (absl::string_view line :
         absl::StrSplit(config->custom_keymap_table(), '\n')) {
      if (IsZenzSpaceRevertRow(line)) {
        changed = true;
      } else {
        kept.push_back(line);
      }
    }
    table = absl::StrJoin(kept, "\n");
  } else {
    table = config->custom_keymap_table();
  }

  std::string additions;
  if (version < 1) {
    // Version 1: Ctrl Delete hides the candidate, Backspace edits the live
    // reading.
    LegacyBinding ctrl_delete("Ctrl Delete");
    LegacyBinding backspace("Backspace");
    bool has_hide_command = false;
    bool has_live_backspace = false;
    std::istringstream stream(table);
    KeymapTableReader reader(stream);
    std::string row;
    while (reader.Read(row)) {
      const absl::string_view line = absl::StripAsciiWhitespace(row);
      const std::vector<absl::string_view> cells = absl::StrSplit(line, '\t');
      if (cells.size() != 3) continue;
      const auto state = absl::StripAsciiWhitespace(cells[0]);
      if (state != "Conversion" && state != "LiveConversion") continue;
      commands::KeyEvent key;
      if (!KeyParser::ParseKey(absl::StripAsciiWhitespace(cells[1]), &key)) continue;
      const auto command = absl::StripAsciiWhitespace(cells[2]);
      if (state == "Conversion") {
        for (absl::string_view step : absl::StrSplit(command, '|')) {
          if (absl::StripAsciiWhitespace(step) == "DeleteSelectedCandidate") {
            has_hide_command = true;
          }
        }
        ctrl_delete.Observe(key, command == "DeleteSelectedCandidate");
        backspace.Observe(key, command == "Cancel");
      } else {
        has_live_backspace |= backspace.Overlaps(key);
      }
    }
    if (ctrl_delete.matches == 0 && !has_hide_command) {
      additions += "Conversion\tCtrl Delete\tDeleteSelectedCandidate\n";
    }
    if (backspace.is_default && !has_live_backspace) {
      additions += "LiveConversion\tBackspace\tBackspace\n";
    }
  }

  if (version < 2) {
    // Version 2: Ctrl Delete on Zenz's fix brings back Mozc's text, where
    // Ctrl Delete is the default's and Zenz's fix has no binding of its own.
    std::string rows = table;
    if (!rows.empty() && rows.back() != '\n') rows.push_back('\n');
    rows.append(additions);
    LegacyBinding ctrl_delete("Ctrl Delete");
    bool has_zenz_ctrl_delete = false;
    std::istringstream stream(rows);
    KeymapTableReader reader(stream);
    std::string row;
    while (reader.Read(row)) {
      const std::vector<absl::string_view> cells =
          absl::StrSplit(absl::StripAsciiWhitespace(row), '\t');
      if (cells.size() != 3) continue;
      const auto state = absl::StripAsciiWhitespace(cells[0]);
      if (state != "Conversion" && state != "ZenzConversion") continue;
      commands::KeyEvent key;
      if (!KeyParser::ParseKey(absl::StripAsciiWhitespace(cells[1]), &key)) {
        continue;
      }
      if (state == "Conversion") {
        ctrl_delete.Observe(key, absl::StripAsciiWhitespace(cells[2]) ==
                                     "DeleteSelectedCandidate");
      } else {
        has_zenz_ctrl_delete |= ctrl_delete.Overlaps(key);
      }
    }
    if (ctrl_delete.is_default && !has_zenz_ctrl_delete) {
      additions += "ZenzConversion\tCtrl Delete\tRevertZenzToMozc\n";
    }
  }

  // Version 3: Ctrl Z shows another text of the same reading, where the key
  // is free. A row the user removes later is not added again.
  if (!UsesRetryKey(table)) {
    additions +=
        "Composition\tCtrl z\tRetryConversion\n"
        "Conversion\tCtrl z\tRetryConversion\n";
  }

  config->set_custom_keymap_migration_version(kCustomKeymapMigrationVersion);
  if (!changed && additions.empty()) return false;
  if (!additions.empty()) {
    if (!table.empty() && table.back() != '\n') table.push_back('\n');
    table.append(additions);
  }
  config->set_custom_keymap_table(std::move(table));
  return true;
}

// Applies Titiq-specific product defaults only to fields that have not been
// explicitly stored.  Keep this shared by normalization and the user-facing
// product-default accessor so that a fresh profile, an older profile missing
// newer fields, and "Reset to defaults" all resolve to the same values without
// overwriting explicit user choices.
// Reconcile only untouched system-managed rows. Custom rows always win.
// This is deterministic and idempotent; the catalog is embedded and offline.
void SyncEnglishPresetCatalog(Config* config) {
  if (!config->auto_update_english_presets()) return;
  using Entry = Config::EnglishInputException;
  const auto& catalog = ConfigHandler::RecommendedEnglishInputExceptions();
  std::map<std::string, const Entry*> official;
  for (const auto& item : catalog) {
    official.emplace(item.system_preset_id(), &item);
  }
  const std::set<std::string> suppressed(
      config->suppressed_english_preset_ids().begin(),
      config->suppressed_english_preset_ids().end());
  std::set<std::string> custom_inputs;
  for (const auto& rule : config->english_input_exceptions()) {
    if (rule.system_preset_id().empty()) custom_inputs.insert(rule.input());
  }
  auto* entries = config->mutable_english_input_exceptions();
  std::set<std::string> present;
  for (int i = entries->size() - 1; i >= 0; --i) {
    Entry* entry = entries->Mutable(i);
    const std::string id = entry->system_preset_id();
    if (id.empty()) continue;
    const auto it = official.find(id);
    if (it == official.end() || suppressed.count(id) != 0 ||
        custom_inputs.count(it->second->input()) != 0 ||
        !present.insert(id).second) {
      entries->DeleteSubrange(i, 1);
      continue;
    }
    // A managed row follows the packaged catalog's spelling and behavior.
    // User edits are converted to custom rows in the UI before being saved.
    entry->MergeFrom(*it->second);
  }
  for (const auto& preset : catalog) {
    if (entries->size() >= 4096) break;
    const std::string& id = preset.system_preset_id();
    if (present.count(id) != 0 || suppressed.count(id) != 0 ||
        custom_inputs.count(preset.input()) != 0) continue;
    *entries->Add() = preset;
  }
}

void ApplyTitiqProductDefaults(Config* config) {
  if (!config->has_use_live_conversion()) {
    config->set_use_live_conversion(true);
  }
  if (!config->has_show_live_conversion_ruby_window()) {
    config->set_show_live_conversion_ruby_window(true);
  }
  if (!config->has_show_candidate_window_on_initial_conversion()) {
    config->set_show_candidate_window_on_initial_conversion(true);
  }
  if (!config->has_use_direct_commit()) {
    config->set_use_direct_commit(false);
  }
  if (!config->has_direct_commit_key()) {
    config->set_direct_commit_key(kTitiqDefaultDirectCommitKey);
  }
  if (!config->has_use_zenz_live_correction()) {
    config->set_use_zenz_live_correction(true);
  }
  if (!config->has_use_rinna_reranking()) {
    config->set_use_rinna_reranking(true);
  }
  if (!config->has_use_realtime_conversion()) {
    config->set_use_realtime_conversion(false);
  }

  if (!config->has_enable_english_input_exceptions()) {
    config->set_enable_english_input_exceptions(true);
  }
  if (!config->has_auto_update_english_presets()) {
    config->set_auto_update_english_presets(true);
  }
  SyncEnglishPresetCatalog(config);
}

void AddCharacterFormRule(const absl::string_view group,
                          const Config::CharacterForm preedit_form,
                          const Config::CharacterForm conversion_form,
                          Config* config) {
  Config::CharacterFormRule* rule = config->add_character_form_rules();
  rule->set_group(group);
  rule->set_preedit_character_form(preedit_form);
  rule->set_conversion_character_form(conversion_form);
}

bool GetPlatformSpecificDefaultEmojiSetting() {
  // Disable Unicode emoji conversion by default on specific platforms.
  bool use_emoji_conversion_default = true;
  if constexpr (port::IsAndroid()) {
    use_emoji_conversion_default = false;
  }
  return use_emoji_conversion_default;
}

Config CreateDefaultConfig() {
  Config config;
  config.set_session_keymap(ConfigHandler::GetDefaultKeyMap());

  constexpr Config::CharacterForm kFullWidth = Config::FULL_WIDTH;
  constexpr Config::CharacterForm kHalfWidth = Config::HALF_WIDTH;
  constexpr Config::CharacterForm kLastForm = Config::LAST_FORM;
  // "ア"
  AddCharacterFormRule("ア", kFullWidth, kFullWidth, &config);
  AddCharacterFormRule("A", kHalfWidth, kHalfWidth, &config);
  AddCharacterFormRule("0", kHalfWidth, kHalfWidth, &config);
  AddCharacterFormRule("(){}[]", kFullWidth, kLastForm, &config);
  AddCharacterFormRule(".,", kFullWidth, kLastForm, &config);
  // "。、",
  AddCharacterFormRule("。、", kFullWidth, kFullWidth, &config);
  // "・「」"
  AddCharacterFormRule("・「」", kFullWidth, kFullWidth, &config);
  AddCharacterFormRule("\"'", kFullWidth, kLastForm, &config);
  AddCharacterFormRule(":;", kFullWidth, kLastForm, &config);
  AddCharacterFormRule("#%&@$^_|`\\", kFullWidth, kLastForm, &config);
  AddCharacterFormRule("~", kFullWidth, kLastForm, &config);
  AddCharacterFormRule("<>=+-/*", kFullWidth, kLastForm, &config);
  AddCharacterFormRule("?!", kFullWidth, kLastForm, &config);

  if (GetPlatformSpecificDefaultEmojiSetting()) {
    config.set_use_emoji_conversion(true);
  }

  return config;
}

void SetMetaData(Config* config) {
  GeneralConfig* general_config = config->mutable_general_config();
  general_config->set_config_version(kConfigVersion);
  general_config->set_last_modified_time(
      absl::ToUnixSeconds(Clock::GetAbslTime()));
  general_config->set_last_modified_product_version(Version::GetMozcVersion());
  general_config->set_platform(SystemUtil::GetOSVersionString());
}

// These fields are assigned by SetMetaData, not by the user. Keep all other
// GeneralConfig fields (including unknown fields) intact.
void ClearGeneratedMetadata(Config* config) {
  if (!config->has_general_config()) return;
  auto* general = config->mutable_general_config();
  general->clear_config_version();
  general->clear_last_modified_time();
  general->clear_last_modified_product_version();
  general->clear_platform();
  if (general->ByteSizeLong() == 0) {
    config->clear_general_config();
  }
}

void NormalizeConfig(Config* config) {
#ifdef NDEBUG
  // Delete the optional field from the config.
  config->clear_verbose_level();
  // Fall back if the default value is not the expected value.
  if (config->verbose_level() != 0) {
    config->set_verbose_level(0);
  }
#endif  // NDEBUG

  mozc::internal::SetConfigVLogLevel(config->verbose_level());

  // Initialize platform specific configuration.
  if (config->session_keymap() == Config::NONE) {
    config->set_session_keymap(ConfigHandler::GetDefaultKeyMap());
  }

  if (GetPlatformSpecificDefaultEmojiSetting() &&
      !config->has_use_emoji_conversion()) {
    config->set_use_emoji_conversion(true);
  }

  ApplyTitiqProductDefaults(config);

  // Punctuation-triggered conversion is an alternative to automatic live
  // conversion. Prefer the explicit punctuation mode in legacy conflicts,
  // including configs whose live-conversion field was absent.
  if (config->use_auto_conversion()) {
    config->set_use_live_conversion(false);
    config->set_use_direct_commit(false);
  }

  // Follows bundled preset revisions only while the saved snapshot is intact.
  NormalizeRomanTablePreset(config);
}

// The unnormalized file matters: defaults and keymap migration can map
// different files to the same effective snapshot. Only files we actually
// read (including an empty regular file) may be replaced by recovery.
struct ConfigSource {
  std::string path;
  std::optional<std::string> contents;
  bool readable = true;

  static ConfigSource Read(absl::string_view filename) {
    ConfigSource source;
    source.path = ConfigFileStream::GetFileName(filename);
    if (source.path.empty()) {
      // In-memory and built-in resources have no file to protect.
      auto stream = ConfigFileStream::OpenReadBinary(filename);
      if (stream && stream->peek() != std::istream::traits_type::eof()) {
        source.contents.emplace(std::istreambuf_iterator<char>(*stream),
                                std::istreambuf_iterator<char>());
      }
    } else {
      auto file = FileUtil::GetContentsIfExists(source.path);
      source.readable = file.ok();
      if (file.ok()) source.contents = *std::move(file);
    }
    return source;
  }

  bool Matches(absl::string_view filename) const {
    if (!readable) return false;
    const auto current = Read(filename);
    return current.readable && path == current.path &&
           contents == current.contents;
  }
};

// A legacy command can take effect without a durable write (in particular,
// turning incognito on). Never use that path to loosen privacy restrictions.
bool WidensHistoryAccess(const Config& before, const Config& after) {
  return (before.incognito_mode() && !after.incognito_mode()) ||
         (before.presentation_mode() && !after.presentation_mode()) ||
         (before.history_learning_level() > after.history_learning_level()) ||
         (!before.use_history_suggest() && after.use_history_suggest()) ||
         (!before.auto_history_suggest() && after.auto_history_suggest()) ||
         (!before.learn_typing_corrections() && after.learn_typing_corrections());
}

class ConfigHandlerImpl final {
 public:
  ConfigHandlerImpl()
      :  // <user_profile>/config1.db
        filename_(absl::StrFormat("%s%d.db", kFileNamePrefix, kConfigVersion)),
        default_config_(std::make_shared<Config>(CreateDefaultConfig())) {
    Reload();
  }

  std::shared_ptr<const Config> GetSharedConfig() const;
  std::shared_ptr<const Config> GetSharedDefaultConfig() const;

  bool SetConfig(Config config);
  ConfigHandler::UpdateResult CompareAndSetConfig(
      const Config& expected, Config config, Config* committed,
      bool migrate_history, bool recover_config);
  void Reload();

  void SetConfigFileName(absl::string_view filename)
      ABSL_LOCKS_EXCLUDED(mutex_);

  std::string GetConfigFileName() const ABSL_LOCKS_EXCLUDED(mutex_);

 private:
  void SetConfigInternal(std::shared_ptr<Config> config);
  bool SetConfigLocked(Config config, bool require_persistence,
                       bool migrate_history = false, bool recover_config = false)
      ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);
  void ReloadLocked() ABSL_EXCLUSIVE_LOCKS_REQUIRED(mutex_);

  std::string filename_ ABSL_GUARDED_BY(mutex_);
  ConfigSource source_ ABSL_GUARDED_BY(mutex_);
  std::atomic<uint64_t> config_hash_ = 0;   // hash of final config.
  std::atomic<uint64_t> content_hash_ = 0;  // hash w/o metadata.
  AtomicSharedPtr<Config> config_;
  std::shared_ptr<const Config> default_config_;
  mutable absl::Mutex mutex_;
};

ConfigHandlerImpl* GetConfigHandlerImpl() {
  static absl::NoDestructor<ConfigHandlerImpl> impl;
  return impl.get();
}

std::shared_ptr<const Config> ConfigHandlerImpl::GetSharedConfig() const {
  // TODO(all): use std::atomic<std::shared_ptr<T>> once it is fully supported.
  return config_.load();
}

std::shared_ptr<const Config> ConfigHandlerImpl::GetSharedDefaultConfig()
    const {
  return default_config_;
}

// update internal data
void ConfigHandlerImpl::SetConfigInternal(std::shared_ptr<Config> config) {
  config_.store(std::move(config));
}

bool ConfigHandlerImpl::SetConfig(Config config) {
  absl::WriterMutexLock lock(mutex_);
  return SetConfigLocked(std::move(config), /*require_persistence=*/false);
}

ConfigHandler::UpdateResult ConfigHandlerImpl::CompareAndSetConfig(
    const Config& expected, Config config, Config* committed,
    bool migrate_history, bool recover_config) {
  if (committed == nullptr) {
    return ConfigHandler::UpdateResult::kFailure;
  }
  absl::WriterMutexLock lock(mutex_);
  if (GetSharedConfig()->SerializeAsString() != expected.SerializeAsString()) {
    return ConfigHandler::UpdateResult::kConflict;
  }
  if (migrate_history || recover_config) {
    if (migrate_history && recover_config) {
      return ConfigHandler::UpdateResult::kFailure;
    }
    // Validate the exact authorized operation on the server. A confirmation
    // cannot smuggle unrelated changes, including enabling learning.
    Config allowed;
    if (migrate_history) {
      if (expected.use_history_suggest() ||
          expected.history_learning_level() == Config::NO_HISTORY ||
          expected.config_recovery_required() || config_hash_ == 0) {
        return ConfigHandler::UpdateResult::kFailure;
      }
      allowed = expected;
      allowed.set_use_history_suggest(true);
      allowed.set_auto_history_suggest(false);
    } else {
      if (!expected.config_recovery_required()) {
        return ConfigHandler::UpdateResult::kFailure;
      }
      allowed = ConfigHandler::GetProductDefaultConfig();
      allowed.set_use_history_suggest(false);
    }
    if (config.SerializeAsString() != allowed.SerializeAsString()) {
      return ConfigHandler::UpdateResult::kFailure;
    }
  }
  // Both settings editors send a full replacement when the user edits or
  // imports a table. Missing bindings in that replacement are intentional.
  if (!config.custom_keymap_table().empty() &&
      config.custom_keymap_table() != expected.custom_keymap_table() &&
      config.custom_keymap_migration_version() < kCustomKeymapMigrationVersion) {
    config.set_custom_keymap_migration_version(kCustomKeymapMigrationVersion);
  }
  if (!SetConfigLocked(std::move(config), /*require_persistence=*/true,
                       migrate_history, recover_config)) {
    return ConfigHandler::UpdateResult::kFailure;
  }
  *committed = *GetSharedConfig();
  return ConfigHandler::UpdateResult::kSuccess;
}

bool ConfigHandlerImpl::SetConfigLocked(Config config, bool require_persistence,
                                        bool migrate_history,
                                        bool recover_config) {
  const auto current = GetSharedConfig();
  if (current->config_recovery_required() != recover_config ||
      config.config_recovery_required()) {
    return false;
  }
  config.clear_config_recovery_required();
  if (!current->use_history_suggest() && !migrate_history) {
    config.set_use_history_suggest(false);
  }

  // The product server already holds the profile's server mutex. Also
  // serialize writers outside that server (e.g. keymap upgrades on load).
  ProcessMutex writer("titiq_config");
  const std::string path = ConfigFileStream::GetFileName(filename_);
  if (!path.empty() && !writer.Lock()) return false;
  if (source_.path != path) {
    // A profile switch is safe only for a new, empty profile. Never carry a
    // confirmation to another profile.
    if (migrate_history || recover_config ||
        !ConfigSource{path, std::nullopt}.Matches(filename_)) {
      return false;
    }
    config_hash_ = content_hash_ = 0;
  } else if (!source_.Matches(filename_)) {
    return false;
  }
  MaybeMigrateTitiqCustomKeymap(&config);

  const uint64_t config_hash = CityFingerprint(config.SerializeAsString());

  // If the wire format of config is identical to the one of the previously
  // stored config, skip updating.
  if (config_hash_ == config_hash) {
    return true;
  }

  auto output_config = std::make_shared<Config>(std::move(config));

  // Fix config because `config` may be broken.
  NormalizeConfig(output_config.get());

  // Compare the same metadata-free representation after every normalization,
  // including the first save from a profile without server metadata.
  ClearGeneratedMetadata(output_config.get());
  const uint64_t content_hash =
      CityFingerprint(output_config->SerializeAsString());
  if (content_hash_ == content_hash) {
    return true;
  }

  SetMetaData(output_config.get());
  const std::string serialized = output_config->SerializeAsString();
  const std::string& filename = filename_;

  MOZC_VLOG(1) << "Setting new config: " << filename;
  if (!ConfigFileStream::AtomicUpdate(filename, serialized)) {
    LOG(ERROR) << "Failed to persist config";
    if (require_persistence || WidensHistoryAccess(*current, *output_config)) {
      // NormalizeConfig also changes the process-local logging level.
      mozc::internal::SetConfigVLogLevel(GetSharedConfig()->verbose_level());
    } else {
      // Preserve the legacy runtime behavior, including incognito commands.
      // The published config is not persisted; a subsequent save must retry.
      config_hash_ = 0;
      content_hash_ = 0;
      SetConfigInternal(std::move(output_config));
    }
    return false;
  }
  source_ = ConfigSource{path, serialized};
  content_hash_ = content_hash;
  config_hash_ = CityFingerprint(serialized);

#ifdef DEBUG
  const std::string debug_content = absl::StrCat(
      "# This is a text-based config file for debugging.\n"
      "# Nothing happens when you edit this file manually.\n",
      *output_config);
  ConfigFileStream::AtomicUpdate(absl::StrCat(filename, ".txt"), debug_content);
#endif  // DEBUG

  SetConfigInternal(output_config);
  return true;
}

// Reload from file
void ConfigHandlerImpl::Reload() {
  absl::WriterMutexLock lock(mutex_);
  ReloadLocked();
}

void ConfigHandlerImpl::ReloadLocked() {
  const std::string& filename = filename_;

  MOZC_VLOG(1) << "Reloading config file: " << filename;
  ConfigSource source = ConfigSource::Read(filename);
  if (!source.path.empty() && source.path == source_.path && !source.contents &&
      (source_.contents || !source_.readable)) {
    // Losing an existing file during reload is not a first launch.
    source.readable = false;
  }
  source_ = std::move(source);
  auto input_config = std::make_shared<Config>();
  bool persisted = source_.readable && source_.contents.has_value();
  if (!source_.readable ||
      (persisted && (source_.contents->empty() ||
                     !input_config->ParseFromString(*source_.contents) ||
                     input_config->has_config_recovery_required()))) {
    LOG(ERROR) << "Cannot load settings. Learning suspended until recovery.";
    input_config->Clear();
    input_config->set_config_recovery_required(true);
    input_config->set_incognito_mode(true);
    input_config->set_history_learning_level(Config::NO_HISTORY);
    input_config->set_use_history_suggest(false);
    input_config->set_learn_typing_corrections(false);
    input_config->set_use_zenz_live_correction(false);
    input_config->set_use_rinna_reranking(false);
    input_config->set_presentation_mode(true);
    persisted = false;
  }

  // Persist only the CUSTOM-keymap migration before normalization so
  // unrelated product defaults remain represented by field absence.
  if (persisted && MaybeMigrateTitiqCustomKeymap(input_config.get())) {
    SetMetaData(input_config.get());
    const std::string migrated = input_config->SerializeAsString();
    ProcessMutex writer("titiq_config");
    if ((!source_.path.empty() && !writer.Lock()) ||
        !source_.Matches(filename) ||
        !ConfigFileStream::AtomicUpdate(filename, migrated)) {
      persisted = false;
      LOG(ERROR) << "Failed to persist CUSTOM keymap migration: " << filename;
    } else {
      source_.contents = migrated;
    }
  }

  // Fill unset product defaults without overriding the privacy safeguards.
  NormalizeConfig(input_config.get());

  // Keep SetConfig()'s deduplication fingerprints synchronized with the config
  // installed by Reload().  Otherwise an identical value from a previous
  // config file (or before an external reload) can suppress a necessary write.
  // A missing or broken file, or a failed migration write, requires a retry.
  if (persisted) {
    config_hash_ = CityFingerprint(input_config->SerializeAsString());
    Config without_metadata = *input_config;
    ClearGeneratedMetadata(&without_metadata);
    content_hash_ = CityFingerprint(without_metadata.SerializeAsString());
  } else {
    config_hash_ = 0;
    content_hash_ = 0;
  }

  SetConfigInternal(input_config);
}

void ConfigHandlerImpl::SetConfigFileName(const absl::string_view filename) {
  absl::WriterMutexLock lock(mutex_);
  MOZC_VLOG(1) << "set new config file name: " << filename;
  strings::Assign(filename_, filename);
  ReloadLocked();
}

std::string ConfigHandlerImpl::GetConfigFileName() const {
  absl::ReaderMutexLock lock(mutex_);
  return filename_;
}
}  // namespace

Config ConfigHandler::GetCopiedConfig() { return *GetSharedConfig(); }

std::shared_ptr<const Config> ConfigHandler::GetSharedConfig() {
  return GetConfigHandlerImpl()->GetSharedConfig();
}

bool ConfigHandler::SetConfig(Config config) {
  return GetConfigHandlerImpl()->SetConfig(std::move(config));
}

ConfigHandler::UpdateResult ConfigHandler::CompareAndSetConfig(
    const Config& expected, Config config, Config* committed,
    bool migrate_history, bool recover_config) {
  return GetConfigHandlerImpl()->CompareAndSetConfig(
      expected, std::move(config), committed, migrate_history, recover_config);
}

bool ConfigHandler::RequiresDisplayRefresh(const Config& requested,
                                          const Config& committed) {
  const auto without_generated_metadata = [](Config config) {
    ClearGeneratedMetadata(&config);
    // Release builds normalize an explicitly set zero to an absent field.
    // Both represent the same value in the settings UI.
    if (config.verbose_level() == 0) {
      config.clear_verbose_level();
    }
    return config.SerializeAsString();
  };
  return without_generated_metadata(requested) !=
         without_generated_metadata(committed);
}

// static
void ConfigHandler::GetDefaultConfig(Config* config) {
  *config = DefaultConfig();
}

Config ConfigHandler::GetProductDefaultConfig() {
  Config config = DefaultConfig();
  ApplyTitiqProductDefaults(&config);
  return config;
}

const std::vector<Config::EnglishInputException>&
ConfigHandler::RecommendedEnglishInputExceptions() {
  static const std::vector<Config::EnglishInputException> presets = [] {
    struct Row {
      const char* input;
      const char* preferred;
      bool automatic;
    };
    static constexpr Row kCatalog[] = {
#include "config/english_preset_catalog.inc"
    };
    std::vector<Config::EnglishInputException> result;
    result.reserve(sizeof(kCatalog) / sizeof(kCatalog[0]));
    for (const auto& r : kCatalog) {
      Config::EnglishInputException preset;
      preset.set_input(r.input);
      preset.set_preferred(r.preferred);
      preset.set_behavior(r.automatic
          ? Config::EnglishInputException::AUTO_ASCII
          : Config::EnglishInputException::CANDIDATE_ONLY);
      preset.set_enabled(true);
      preset.set_system_preset_id(r.input);
      result.push_back(std::move(preset));
    }
    return result;
  }();
  return presets;
}

std::shared_ptr<const Config> ConfigHandler::GetSharedDefaultConfig() {
  return GetConfigHandlerImpl()->GetSharedDefaultConfig();
}

// static
const Config& ConfigHandler::DefaultConfig() {
  return *GetSharedDefaultConfig();  // NOLINT: The referenced object has static
                                     // lifetime.
}

// Reload from file
void ConfigHandler::Reload() { GetConfigHandlerImpl()->Reload(); }

void ConfigHandler::SetConfigFileNameForTesting(
    const absl::string_view filename) {
  GetConfigHandlerImpl()->SetConfigFileName(filename);
}

std::string ConfigHandler::GetConfigFileNameForTesting() {
  return GetConfigHandlerImpl()->GetConfigFileName();
}

Config::SessionKeymap ConfigHandler::GetDefaultKeyMap() {
  if constexpr (port::IsMacos()) {
    return Config::KOTOERI;
  } else if constexpr (port::IsChromeos()) {
    return Config::CHROMEOS;
  } else {
    return Config::MSIME;
  }
}

}  // namespace config
}  // namespace mozc
