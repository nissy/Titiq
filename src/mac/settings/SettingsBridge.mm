// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "mac/settings/SettingsBridge.h"

#include <crt_externs.h>
#include <optional>
#include <sstream>
#include "base/config_file_stream.h"
#include "base/hash.h"
#include "base/init_mozc.h"
#include "base/mac/mac_util.h"
#include "client/client.h"
#include "composer/english_input_exceptions.h"
#include "composer/key_parser.h"
#include "composer/key_event_util.h"
#include "gui/config_dialog/roman_table_rules.h"
#include "config/config_handler.h"
#include "config/external_dictionary_config.h"
#include "config/roman_table_presets.h"
#include "google/protobuf/json/json.h"
#include "google/protobuf/util/field_mask_util.h"
#include "session/keymap.h"
#include "session/zenz_feedback_store.h"

namespace {
using mozc::config::Config;
using google::protobuf::FieldDescriptor;
using google::protobuf::Message;
using Mask = google::protobuf::util::FieldMaskUtil;

NSString *Text(absl::string_view value) {
  return [[NSString alloc] initWithBytes:value.data() length:value.size()
                                encoding:NSUTF8StringEncoding] ?: @"";
}

NSDictionary *Object(const Message& message) {
  google::protobuf::json::PrintOptions options;
  options.preserve_proto_field_names = true;
  options.always_print_enums_as_ints = true;
  std::string json;
  if (!google::protobuf::json::MessageToJsonString(message, &json, options).ok()) return @{};
  return [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json.data() length:json.size()]
                                         options:0 error:nil];
}

id DefaultValue(const FieldDescriptor* field) {
  if (field->is_repeated()) return @[];
  switch (field->cpp_type()) {
    case FieldDescriptor::CPPTYPE_BOOL: return @(field->default_value_bool());
    case FieldDescriptor::CPPTYPE_ENUM: return @(field->default_value_enum()->number());
    case FieldDescriptor::CPPTYPE_INT32: return @(field->default_value_int32());
    case FieldDescriptor::CPPTYPE_UINT32: return @(field->default_value_uint32());
    case FieldDescriptor::CPPTYPE_INT64: return @(field->default_value_int64());
    case FieldDescriptor::CPPTYPE_UINT64: return @(field->default_value_uint64());
    case FieldDescriptor::CPPTYPE_STRING: return Text(field->default_value_string());
    case FieldDescriptor::CPPTYPE_DOUBLE: return @(field->default_value_double());
    case FieldDescriptor::CPPTYPE_FLOAT: return @(field->default_value_float());
    case FieldDescriptor::CPPTYPE_MESSAGE: return @{};
  }
}

// Flatten only the editor view. The original binary protobuf (including unknown
// fields and absent proto2 fields) remains the basis for every transaction.
void Flatten(const google::protobuf::Descriptor* descriptor, NSDictionary* values,
             NSString* prefix, NSMutableDictionary* result) {
  for (int i = 0; i < descriptor->field_count(); ++i) {
    auto* field = descriptor->field(i);
    NSString* name = Text(field->name());
    NSString* path = [prefix stringByAppendingString:name];
    if (!field->is_repeated() && field->cpp_type() == FieldDescriptor::CPPTYPE_MESSAGE) {
      Flatten(field->message_type(), values[name], [path stringByAppendingString:@"."], result);
    } else {
      result[path] = values[name] ?: DefaultValue(field);
    }
  }
}

NSDictionary* Values(const Config& config) {
  NSMutableDictionary* result = [NSMutableDictionary dictionary];
  Flatten(Config::descriptor(), Object(config), @"", result);
  NSMutableArray* sources = [NSMutableArray array];
  for (const auto& source : mozc::config::GetExternalDictionarySources(config)) {
    [sources addObject:Object(source)];
  }
  result[@"external_dictionary_source_options"] = sources;
  for (NSString* key in @[@"candidate_window_font_name", @"suggest_window_font_name", @"ruby_window_font_name"]) {
    auto* field = Config::descriptor()->FindFieldByName(key.UTF8String);
    if (!config.GetReflection()->HasField(config, field)) result[key] = Text(config.candidate_ruby_font_name());
  }
  if (!config.has_candidate_window_color_theme() && config.has_use_dark_mode_candidate_window()) {
    result[@"candidate_window_color_theme"] = @(config.use_dark_mode_candidate_window() ?
        Config::RENDERER_WINDOW_COLOR_DARK : Config::RENDERER_WINDOW_COLOR_LIGHT);
  }
  if (!config.character_form_rules_size()) {
    result[@"character_form_rules"] = Object(mozc::config::ConfigHandler::DefaultConfig())[@"character_form_rules"] ?: @[];
  }
  result[@"startup"] = @(mozc::MacUtil::CheckPrelauncherLoginItemStatus());
  return result;
}

NSString* ReadTable(const char* path) {
  auto stream = mozc::ConfigFileStream::LegacyOpen(path);
  if (!stream) return @"";
  std::ostringstream out;
  out << stream->rdbuf();
  return Text(out.str());
}
}  // namespace

void MKInitialize() {
  mozc::InitMozc((*_NSGetArgv())[0], _NSGetArgc(), _NSGetArgv());
}

@implementation MKSettingsClient {
  std::unique_ptr<mozc::client::ClientInterface> _client;
  std::optional<Config> _snapshot;
}
- (instancetype)init {
  if ((self = [super init])) _client = mozc::client::ClientFactory::NewClient();
  return self;
}
- (NSDictionary*)load {
  Config current;
  if (!_client->CheckVersionOrRestartServer() || !_client->GetConfig(&current)) {
    _snapshot.reset();
    return nil;
  }
  _snapshot = current;
  return Values(current);
}
- (NSDictionary*)values { return _snapshot ? Values(*_snapshot) : @{}; }
- (Config)resetConfig {
  Config defaults = mozc::config::ConfigHandler::GetProductDefaultConfig();
  if (_snapshot) *defaults.mutable_user_roman_table_presets() = _snapshot->user_roman_table_presets();
  return defaults;
}
- (NSDictionary*)appearanceDefaults { return Values(Config()); }
- (NSDictionary*)defaults { return Values([self resetConfig]); }
- (NSString*)save:(NSDictionary<NSString*,id>*)changes reset:(BOOL)reset {
  if (!_snapshot) return @"設定を再読み込みしてください。";
  Config next = reset ? [self resetConfig] : *_snapshot;
  NSMutableDictionary* document = [NSMutableDictionary dictionary];
  google::protobuf::FieldMask mask;
  for (NSString* path in changes) {
    if ([path isEqual:@"startup"]) continue;
    if (!Mask::IsValidPath<Config>(path.UTF8String)) return @"設定項目が見つかりません。";
    NSArray<NSString*>* parts = [path componentsSeparatedByString:@"."];
    NSMutableDictionary* node = document;
    for (NSUInteger i = 0; i + 1 < parts.count; ++i) {
      if (!node[parts[i]]) node[parts[i]] = [NSMutableDictionary dictionary];
      node = node[parts[i]];
    }
    node[parts.lastObject] = changes[path];
    mask.add_paths(path.UTF8String);
  }
  NSData* json = [NSJSONSerialization dataWithJSONObject:document options:0 error:nil];
  Config patch;
  if (!json || !google::protobuf::json::JsonStringToMessage(
          absl::string_view(static_cast<const char*>(json.bytes), json.length), &patch).ok()) {
    return @"設定値の形式を確認してください。";
  }
  Mask::MergeOptions options;
  options.set_replace_repeated_fields(true);
  Mask::MergeMessageTo(patch, mask, options, &next);
  if (next.zenz_deferred_presentation_timeout_msec() < 50)
    return @"Zenz 補正開始後の最大待機時間は50 ms以上にしてください。";
  if (changes[@"candidate_window_color_theme"]) {
    next.set_use_dark_mode_candidate_window(next.candidate_window_color_theme() == Config::RENDERER_WINDOW_COLOR_DARK);
  }
  if (changes[@"candidate_window_font_name"]) {
    // Pin inherited sibling fonts before updating the legacy shared value.
    if (!next.has_suggest_window_font_name()) next.set_suggest_window_font_name(next.candidate_ruby_font_name());
    if (!next.has_ruby_window_font_name()) next.set_ruby_window_font_name(next.candidate_ruby_font_name());
    if (next.candidate_window_font_name().empty()) next.clear_candidate_ruby_font_name();
    else next.set_candidate_ruby_font_name(next.candidate_window_font_name());
  }
  if (changes[@"external_dictionary_source_options"]) {
    std::vector<Config::ExternalDictionarySourceOptions> sources(
        next.external_dictionary_source_options().begin(), next.external_dictionary_source_options().end());
    mozc::config::SetExternalDictionarySources(sources, &next);
  }
  if (next.enable_external_dictionary() && mozc::config::GetExternalDictionarySources(next).empty())
    return @"外部辞書ファイルを追加してください。";
  if (next.session_keymap() == Config::CUSTOM && next.custom_keymap_table().empty())
    return @"カスタムのキー設定には割り当てが必要です。";
  if (changes[@"roman_table_preset_id"] || changes[@"custom_roman_table"]) {
    if (next.roman_table_preset_id().empty()) next.clear_roman_table_preset_snapshot_hash();
    else next.set_roman_table_preset_snapshot_hash(mozc::CityFingerprint(next.custom_roman_table()));
  }
  if (changes[@"english_input_exceptions"]) {
    absl::flat_hash_set<std::string> inputs;
    for (const auto& entry : next.english_input_exceptions()) {
      if (!mozc::composer::EnglishInputExceptions::IsValidEntry(entry) || !inputs.insert(entry.input()).second)
        return @"英字入力の例外に無効な値または重複があります。";
    }
  }
  if (!_client->CheckVersionOrRestartServer()) return @"設定サーバーに接続できませんでした。";
  Config committed;
  using Output = mozc::commands::Output;
  switch (_client->CompareAndSetConfig(*_snapshot, next, &committed)) {
    case Output::CONFIG_UPDATE_SUCCESS: _snapshot = committed; break;
    case Output::CONFIG_UPDATE_CONFLICT: return @"ほかで設定が変更されました。再読み込みしてから変更してください。";
    case Output::CONFIG_UPDATE_UNKNOWN: _snapshot.reset(); return @"保存結果が不明です。再読み込みしてください。";
    default: return @"設定サーバーに保存できませんでした。";
  }
  NSNumber* startup = changes[@"startup"];
  if (startup && startup.boolValue != mozc::MacUtil::CheckPrelauncherLoginItemStatus()) {
    if (startup.boolValue) mozc::MacUtil::AddPrelauncherLoginItem();
    else mozc::MacUtil::RemovePrelauncherLoginItem();
    if (startup.boolValue != mozc::MacUtil::CheckPrelauncherLoginItemStatus())
      return @"設定を保存しましたが、ログイン項目を変更できませんでした。";
  }
  return nil;
}
- (BOOL)performAction:(NSString*)action {
  if ([action isEqual:@"dictionary_tool"] || [action isEqual:@"dictionary_cost_inspector"])
    return _client->LaunchTool(action.UTF8String, "");
  if ([action isEqual:@"clearHistory"]) return _client->ClearUserHistory();
  if ([action isEqual:@"clearPrediction"]) return _client->ClearUserPrediction();
  if ([action isEqual:@"clearUnused"]) return _client->ClearUnusedUserPrediction();
  return NO;
}
- (NSString*)keymap:(NSInteger)preset {
  if (preset < 1 || preset > 3) return @"";
  return ReadTable(mozc::keymap::KeyMapManager::GetKeyMapFileName(static_cast<Config::SessionKeymap>(preset)));
}
- (NSString*)romanTable:(NSString*)preset {
  if (preset.length == 0) return ReadTable("system://romanji-hiragana.tsv");
  return Text(mozc::config::GetRomanTablePreset(preset.UTF8String));
}
- (NSArray*)commands {
  mozc::keymap::KeyMapManager manager;
  absl::flat_hash_set<std::string> names;
  manager.AppendAvailableCommandNameDirect(names);
  manager.AppendAvailableCommandNamePrecomposition(names);
  manager.AppendAvailableCommandNameComposition(names);
  manager.AppendAvailableCommandNameConversion(names);
  manager.AppendAvailableCommandNameZeroQuerySuggestion(names);
  manager.AppendAvailableCommandNameSuggestion(names);
  manager.AppendAvailableCommandNamePrediction(names);
  NSMutableArray* array = [NSMutableArray arrayWithObject:@"Delay"];
  for (const auto& name : names) if (name != "ReportBug" && name != "InsertCharacter") [array addObject:Text(name)];
  return [array sortedArrayUsingSelector:@selector(compare:)];
}
- (BOOL)validKey:(NSString*)key {
  mozc::commands::KeyEvent event;
  return mozc::KeyParser::ParseKey(key.UTF8String, &event);
}
- (BOOL)visibleKey:(NSString*)key {
  using Event = mozc::commands::KeyEvent;
  Event event;
  if (!mozc::KeyParser::ParseKey(key.UTF8String, &event)) return NO;
  for (auto modifier : event.modifier_keys())
    if (modifier == Event::KEY_DOWN || modifier == Event::KEY_UP) return NO;
  return event.special_key() != Event::KANJI && event.special_key() != Event::ON &&
         event.special_key() != Event::OFF && event.special_key() != Event::TEXT_INPUT;
}
- (BOOL)key:(NSString*)key overlaps:(NSString*)other {
  mozc::commands::KeyEvent a, b;
  return mozc::KeyParser::ParseKey(key.UTF8String, &a) && mozc::KeyParser::ParseKey(other.UTF8String, &b) &&
         mozc::KeyEventUtil::KeyBindingPatternsOverlap(a, b);
}
- (NSString*)romanError:(NSString*)text personal:(BOOL)personal {
  std::istringstream input(std::string(text.UTF8String, [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]));
  const int limit = personal ? 4000 : 10000;
  auto result = mozc::gui::roman_table_rules::Parse(input, limit);
  if (result.ok()) return nil;
  return [NSString stringWithFormat:@"ローマ字テーブルの %zu 行目を確認してください（最大%d行）。", result.error_line, limit];
}
- (BOOL)romanConflicts:(NSString*)text {
  std::istringstream input(text.UTF8String);
  return mozc::gui::roman_table_rules::HasConflictingInputKeys(mozc::gui::roman_table_rules::Parse(input, 10000).rules);
}
- (NSArray*)recommendedEnglish {
  NSMutableArray* rows = [NSMutableArray array];
  for (const auto& entry : mozc::config::ConfigHandler::RecommendedEnglishInputExceptions()) [rows addObject:Object(entry)];
  return rows;
}
- (NSArray*)feedback:(NSDictionary*)values {
  mozc::session::ZenzFeedbackStore store;
  mozc::session::ZenzFeedbackReusePolicy policy;
  policy.minimum_key_length_enabled = [values[@"use_zenz_feedback_min_key_length"] boolValue];
  policy.minimum_key_length = [values[@"zenz_feedback_min_key_length"] intValue];
  policy.auto_block_policy.enabled = [values[@"use_zenz_auto_block_rejected_correction"] boolValue];
  policy.auto_block_policy.minimum_reject_count = [values[@"zenz_auto_block_reject_threshold"] intValue];
  policy.auto_block_policy.minimum_reject_percentage = [values[@"zenz_auto_block_minimum_reject_percentage"] intValue];
  NSMutableArray* rows = [NSMutableArray array];
  for (const auto& r : store.ListEntries(policy)) {
    [rows addObject:@{@"key":Text(r.key), @"value":Text(r.value), @"context":Text(r.context_class), @"accepted":@(r.accepted_count),
      @"rejected":@(r.rejected_count), @"blocked":@(r.hard_rejected), @"automatic":@(r.auto_blocked), @"excluded":@(r.reuse_excluded),
      @"reason":Text(r.reason), @"rejectCount":@(r.auto_block_reject_count), @"rejectPercent":@(r.auto_block_reject_percentage)}];
  }
  return rows;
}
- (BOOL)feedbackAction:(NSString*)action row:(NSDictionary*)row path:(NSString*)path {
  mozc::session::ZenzFeedbackStore store;
  if ([action isEqual:@"export"]) return store.ExportToFile(path.UTF8String);
  if ([action isEqual:@"append"] || [action isEqual:@"replace"])
    return store.ImportFromFile(path.UTF8String, [action isEqual:@"append"] ? mozc::session::ZenzFeedbackImportMode::kAppend : mozc::session::ZenzFeedbackImportMode::kReplace);
  if ([action isEqual:@"clear"]) return store.ClearAll();
  if (!row[@"key"] || !row[@"context"] || !row[@"value"]) return NO;
  if ([action isEqual:@"block"]) return store.RecordManualBlock([row[@"key"] UTF8String], [row[@"context"] UTF8String], [row[@"value"] UTF8String]);
  if ([action isEqual:@"delete"]) return store.DeleteEntry([row[@"key"] UTF8String], [row[@"context"] UTF8String], [row[@"value"] UTF8String]);
  return NO;
}
@end
