// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "mac/settings/SettingsBridge.h"
#import "mac/KeyCodeMap.h"
#import <Carbon/Carbon.h>

#include <crt_externs.h>
#include <algorithm>
#include <map>
#include <optional>
#include <sstream>
#include <vector>
#include "base/config_file_stream.h"
#include "base/hash.h"
#include "base/init_mozc.h"
#include "base/mac/mac_util.h"
#include "base/util.h"
#include "client/client.h"
#include "composer/english_input_exceptions.h"
#include "composer/key_parser.h"
#include "composer/key_event_util.h"
#include "config/config_handler.h"
#include "config/external_dictionary_config.h"
#include "config/roman_table_presets.h"
#include "config/roman_table_rules.h"
#include "google/protobuf/json/json.h"
#include "google/protobuf/unknown_field_set.h"
#include "google/protobuf/util/field_mask_util.h"
#include "session/keymap.h"
#include "session/zenz_feedback_store.h"

namespace {
using mozc::config::Config;
using google::protobuf::FieldDescriptor;
using google::protobuf::Message;
using Mask = google::protobuf::util::FieldMaskUtil;

absl::string_view Utf8(NSString* text) {
  return {text.UTF8String, [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]};
}

bool ParseBindingKey(NSString* key, mozc::commands::KeyEvent* event) {
  const absl::string_view text = Utf8(key);
  // Literal control characters cannot represent a shortcut in a TSV field.
  return std::none_of(text.begin(), text.end(), [](unsigned char c) {
    return c < 0x20 || c == 0x7f;
  }) && mozc::KeyParser::ParseKey(text, event);
}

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

NSDictionary* Values(const Config& config, BOOL loginItemEnabled) {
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
  // The continuation window's font is the ruby window's until it has its own.
  if (!config.has_continuation_window_font_name()) {
    result[@"continuation_window_font_name"] = result[@"ruby_window_font_name"];
  }
  if (!config.has_candidate_window_color_theme() && config.has_use_dark_mode_candidate_window()) {
    result[@"candidate_window_color_theme"] = @(config.use_dark_mode_candidate_window() ?
        Config::RENDERER_WINDOW_COLOR_DARK : Config::RENDERER_WINDOW_COLOR_LIGHT);
  }
  if (!config.character_form_rules_size()) {
    result[@"character_form_rules"] = Object(mozc::config::ConfigHandler::DefaultConfig())[@"character_form_rules"] ?: @[];
  }
  result[@"startup"] = @(loginItemEnabled);
  return result;
}

// Repeated rows travel through JSON in the editor, which omits binary fields
// from newer versions. Match retained rows by identity even after reordering.
template <typename Row, typename Key>
void PreserveRowFields(const google::protobuf::RepeatedPtrField<Row>& original,
                       google::protobuf::RepeatedPtrField<Row>* edited, Key key,
                       NSDictionary<NSString*, NSString*>* sourceKeys = nil) {
  if (edited->empty() || original.empty()) return;
  std::multimap<absl::string_view, const Row*> rows;
  for (const Row& row : original) rows.emplace((row.*key)(), &row);
  for (Row& row : *edited) {
    absl::string_view source = (row.*key)();
    if (sourceKeys) {
      NSString* savedKey = sourceKeys[Text(source)];
      if (!savedKey) continue;  // The editor added this row.
      source = Utf8(savedKey);
    }
    const auto [it, end] = rows.equal_range(source);
    if (it == end) continue;
    const Row& old = *it->second;
    rows.erase(it);
    const auto* reflection = row.GetReflection();
    const auto& unknown = reflection->GetUnknownFields(old);
    for (int i = 0; i < unknown.field_count(); ++i) {
      const auto& field = unknown.field(i);
      const auto* known = row.GetDescriptor()->FindFieldByNumber(field.number());
      // A future enum value is stored as an unknown varint in proto2.
      // An explicit change to the displayed value supersedes that varint.
      if (known && known->cpp_type() == FieldDescriptor::CPPTYPE_ENUM &&
          field.type() == google::protobuf::UnknownField::TYPE_VARINT) {
        if (reflection->GetEnumValue(old, known) != reflection->GetEnumValue(row, known)) continue;
        if (!reflection->HasField(old, known)) reflection->ClearField(&row, known);
      }
      reflection->MutableUnknownFields(&row)->AddField(field);
    }
  }
}

void ClearSupersededEnum(Message* owner, const FieldDescriptor* field) {
  if (field->cpp_type() != FieldDescriptor::CPPTYPE_ENUM) return;
  auto* unknown = owner->GetReflection()->MutableUnknownFields(owner);
  for (int i = unknown->field_count() - 1; i >= 0; --i) {
    if (unknown->field(i).number() == field->number() &&
        unknown->field(i).type() == google::protobuf::UnknownField::TYPE_VARINT) {
      unknown->DeleteSubrange(i, 1);
    }
  }
}

NSString* ReadTable(const char* path) {
  auto stream = mozc::ConfigFileStream::LegacyOpen(path);
  if (!stream) return @"";
  std::ostringstream out;
  out << stream->rdbuf();
  return Text(out.str());
}
NSData* FieldBytes(const google::protobuf::UnknownFieldSet& fields) {
  std::string bytes;
  fields.SerializeToString(&bytes);
  return [NSData dataWithBytes:bytes.data() length:bytes.size()];
}
}  // namespace

NSData* MKExternalFieldsWithoutMatchMode(NSData* data) {
  google::protobuf::UnknownFieldSet fields;
  if (!fields.ParseFromArray(data.bytes, data.length)) return data;
  fields.DeleteByNumber(Config::ExternalDictionarySourceOptions::kMatchModeFieldNumber);
  return FieldBytes(fields);
}

void MKInitialize() {
  mozc::InitMozc((*_NSGetArgv())[0], _NSGetArgc(), _NSGetArgv());
}

@implementation MKKeyRecorder {
  KeyCodeMap* _keyMap;
}
- (instancetype)init {
  if ((self = [super init])) _keyMap = [[KeyCodeMap alloc] init];
  return self;
}
- (NSString*)bindingForEvent:(NSEvent*)event distinguishSides:(BOOL)distinguish {
  using Key = mozc::commands::KeyEvent;
  _canAccept = NO;
  const bool flagsChanged = event.type == NSEventTypeFlagsChanged;
  Key key;
  const bool mapped = [_keyMap getMozcKeyCodeFromKeyEvent:event toMozcKeyEvent:&key];
  if (!flagsChanged && [_keyMap isModeSwitchingKey:event]) {
    _canAccept = YES;
    return event.keyCode == kVK_JIS_Kana ? @"Hiragana" : @"Eisu";
  }
  if (!mapped) return nil;
  uint32_t mods = mozc::KeyEventUtil::GetModifiers(key);
  NSString* token = nil;
  bool needsModifier = false;
  if (!flagsChanged) {
    // The runtime folds Shift into printable characters. The editor needs the
    // physical Shift to validate the shortcut and to show its modifier tokens.
    if (event.modifierFlags & NSEventModifierFlagShift) mods |= Key::SHIFT;
    NSString* raw = event.charactersIgnoringModifiers;
    unichar ch = raw.length == 1 ? [raw characterAtIndex:0] : 0;
    if (ch == NSInsertFunctionKey) {
      token = @"Insert";
    } else if (ch >= NSF1FunctionKey && ch <= NSF24FunctionKey) {
      token = [NSString stringWithFormat:@"F%d", ch - NSF1FunctionKey + 1];
    } else if (key.has_special_key() && key.special_key() != Key::COMMA) {
      if (key.special_key() == Key::PAGE_UP) token = @"PageUp";
      else if (key.special_key() == Key::PAGE_DOWN) token = @"PageDown";
      else token = Text(mozc::KeyParser::GetSpecialKeyString(key.special_key())).capitalizedString;
    } else if (ch == 0xa5) {
      token = @"\\";
    } else {
      if ((mods & Key::SHIFT) && !(mods & (Key::CTRL | Key::ALT))) {
        NSString* shifted = event.characters;
        if (shifted.length == 1) ch = [shifted characterAtIndex:0];
      }
      if (ch >= 0x21 && ch <= 0x7e) {
        token = [NSString stringWithCharacters:&ch length:1].lowercaseString;
        needsModifier = true;
      }
    }
  }
  NSMutableArray<NSString*>* parts = [NSMutableArray array];
  auto add = [&](NSString* name, uint32_t generic, uint32_t left, uint32_t right) {
    if (!(mods & generic)) return;
    if (distinguish && (mods & (left | right))) {
      if (mods & left) [parts addObject:[@"Left" stringByAppendingString:name]];
      if (mods & right) [parts addObject:[@"Right" stringByAppendingString:name]];
    } else {
      [parts addObject:generic == Key::ALT ? @"Option" : name];
    }
  };
  add(@"Ctrl", Key::CTRL, Key::LEFT_CTRL, Key::RIGHT_CTRL);
  add(@"Shift", Key::SHIFT, Key::LEFT_SHIFT, Key::RIGHT_SHIFT);
  add(@"Alt", Key::ALT, Key::LEFT_ALT, Key::RIGHT_ALT);
  if (token) {
    _canAccept = YES;
    if (needsModifier) {
      unichar ch = [token characterAtIndex:0];
      _canAccept = (mods & (Key::CTRL | Key::ALT)) && (!(mods & Key::SHIFT) || (ch >= 'a' && ch <= 'z'));
    }
    [parts addObject:token];
  } else if (flagsChanged) {
    _canAccept = distinguish && parts.count == 1 &&
        (mods & (Key::LEFT_CTRL | Key::RIGHT_CTRL | Key::LEFT_SHIFT | Key::RIGHT_SHIFT));
  }
  return parts.count ? [parts componentsJoinedByString:@" "] : nil;
}
@end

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
  return Values(current, [self isLoginItemEnabled]);
}
- (NSDictionary*)values { return _snapshot ? Values(*_snapshot, [self isLoginItemEnabled]) : @{}; }
- (BOOL)englishRuleMetadataChangedForSources:(NSDictionary<NSString*, NSString*>*)sources {
  if (!_snapshot) return NO;
  for (const auto& row : _snapshot->english_input_exceptions()) {
    if (row.GetReflection()->GetUnknownFields(row).empty()) continue;
    NSString* input = Text(row.input());
    if (![sources[input] isEqualToString:input]) return YES;
  }
  return NO;
}
- (BOOL)hasSameExternalSourcesAs:(MKSettingsClient*)other {
  if (!_snapshot || !other->_snapshot) return NO;
  const auto& lhs = *_snapshot;
  const auto& rhs = *other->_snapshot;
  const auto& paths = lhs.external_dictionary_paths();
  const auto& otherPaths = rhs.external_dictionary_paths();
  const auto& rows = lhs.external_dictionary_source_options();
  const auto& otherRows = rhs.external_dictionary_source_options();
  return lhs.external_dictionary_path() == rhs.external_dictionary_path() &&
      std::equal(paths.begin(), paths.end(), otherPaths.begin(), otherPaths.end()) &&
      std::equal(rows.begin(), rows.end(), otherRows.begin(), otherRows.end(), [](const auto& a, const auto& b) {
        return a.SerializeAsString() == b.SerializeAsString();
      });
}
- (NSArray<NSData*>*)externalSourceUnknownFields {
  NSMutableArray* fields = [NSMutableArray array];
  if (_snapshot) {
    for (const auto& row : mozc::config::GetExternalDictionarySources(*_snapshot)) {
      [fields addObject:FieldBytes(row.GetReflection()->GetUnknownFields(row))];
    }
  }
  return fields;
}
- (Config)resetConfig {
  Config defaults = mozc::config::ConfigHandler::GetProductDefaultConfig();
  if (_snapshot) *defaults.mutable_user_roman_table_presets() = _snapshot->user_roman_table_presets();
  return defaults;
}
- (NSDictionary*)appearanceDefaults { return Values(Config(), [self isLoginItemEnabled]); }
- (NSDictionary*)defaults { return Values([self resetConfig], [self isLoginItemEnabled]); }
- (NSString*)save:(NSDictionary<NSString*,id>*)changes reset:(BOOL)reset {
  return [self save:changes reset:reset englishRuleSources:nil];
}
- (NSString*)save:(NSDictionary<NSString*,id>*)changes reset:(BOOL)reset
    englishRuleSources:(NSDictionary<NSString*, NSString*>*)sources {
  return [self save:changes reset:reset englishRuleSources:sources externalSourceUnknownFields:nil];
}
- (NSString*)buildConfig:(Config&)next changes:(NSDictionary<NSString*,id>*)changes reset:(BOOL)reset
       englishRuleSources:(NSDictionary<NSString*, NSString*>*)sources
       externalSourceUnknownFields:(NSArray<NSData*>*)unknownFields {
  if (!_snapshot) return @"設定を再読み込みしてください。";
  next = reset ? [self resetConfig] : *_snapshot;
  NSMutableDictionary* document = [NSMutableDictionary dictionary];
  google::protobuf::FieldMask mask;
  for (NSString* path in changes) {
    if ([path isEqual:@"startup"]) continue;
    std::vector<const FieldDescriptor*> fields;
    if (!Mask::GetFieldDescriptors(Config::descriptor(), Utf8(path), &fields)) return @"設定項目が見つかりません。";
    NSArray<NSString*>* parts = [path componentsSeparatedByString:@"."];
    NSMutableDictionary* node = document;
    Message* owner = &next;
    for (NSUInteger i = 0; i + 1 < parts.count; ++i) {
      if (!node[parts[i]]) node[parts[i]] = [NSMutableDictionary dictionary];
      node = node[parts[i]];
      owner = owner->GetReflection()->MutableMessage(owner, fields[i]);
    }
    ClearSupersededEnum(owner, fields.back());
    node[parts.lastObject] = changes[path];
    // Apply source edits to the original registration below, including legacy
    // path-only profiles and metadata not displayed in the editor.
    if (![path isEqual:@"external_dictionary_source_options"]) mask.add_paths(path.UTF8String);
  }
  NSData* json = [NSJSONSerialization dataWithJSONObject:document options:0 error:nil];
  Config patch;
  if (!json || !google::protobuf::json::JsonStringToMessage(
          absl::string_view(static_cast<const char*>(json.bytes), json.length), &patch).ok()) {
    return @"設定値の形式を確認してください。";
  }
  PreserveRowFields(next.character_form_rules(), patch.mutable_character_form_rules(),
                    &Config::CharacterFormRule::group);
  PreserveRowFields(next.english_input_exceptions(), patch.mutable_english_input_exceptions(),
                    &Config::EnglishInputException::input, sources);
  PreserveRowFields(next.user_roman_table_presets(), patch.mutable_user_roman_table_presets(),
                    &Config::UserRomanTablePreset::id);
  if (changes[@"external_dictionary_source_options"] && unknownFields) {
    if (patch.external_dictionary_source_options_size() != unknownFields.count)
      return @"外部辞書の登録情報を確認してください。";
    for (int i = 0; i < patch.external_dictionary_source_options_size(); ++i) {
      auto* row = patch.mutable_external_dictionary_source_options(i);
      NSData* bytes = unknownFields[i];
      if (!row->GetReflection()->MutableUnknownFields(row)->ParseFromArray(bytes.bytes, bytes.length))
        return @"外部辞書の登録情報を確認してください。";
    }
  } else {
    PreserveRowFields(next.external_dictionary_source_options(),
                      patch.mutable_external_dictionary_source_options(),
                      &Config::ExternalDictionarySourceOptions::path);
  }
  Mask::MergeOptions options;
  options.set_replace_repeated_fields(true);
  Mask::MergeMessageTo(patch, mask, options, &next);
  if (changes[@"zenz_deferred_presentation_timeout_msec"] &&
      (next.zenz_deferred_presentation_timeout_msec() < 50 ||
       next.zenz_deferred_presentation_timeout_msec() > 3000))
    return @"Zenz 補正開始後の最大待機時間は50〜3000 msにしてください。";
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
        patch.external_dictionary_source_options().begin(), patch.external_dictionary_source_options().end());
    mozc::config::SetExternalDictionarySources(sources, &next);
    if (mozc::config::GetExternalDictionarySources(next).size() != sources.size())
      return @"外部辞書は32個までです。空のパスや重複するパスがないか確認してください。";
  }
  if ((changes[@"enable_external_dictionary"] || changes[@"external_dictionary_source_options"] ||
       changes[@"external_dictionary_paths"] || changes[@"external_dictionary_path"]) &&
      next.enable_external_dictionary() && mozc::config::GetExternalDictionarySources(next).empty())
    return @"外部辞書ファイルを追加してください。";
  if ((changes[@"session_keymap"] || changes[@"custom_keymap_table"]) &&
      next.session_keymap() == Config::CUSTOM && next.custom_keymap_table().empty())
    return @"カスタムのキー設定には割り当てが必要です。";
  const bool roman_selection_changed = changes[@"roman_table_preset_id"] || changes[@"custom_roman_table"];
  if (!next.roman_table_preset_id().empty() &&
      (roman_selection_changed || changes[@"user_roman_table_presets"])) {
    const absl::string_view id = next.roman_table_preset_id();
    const auto rules = mozc::config::ResolveRomanTablePreset(next, id);
    const auto previous = mozc::config::ResolveRomanTablePreset(*_snapshot, id);
    if (rules.empty()) {
      // Deleting the active preset detaches its snapshot. Replacing its table
      // with an unreadable one must preserve the saved selection and contents.
      const auto& presets = next.user_roman_table_presets();
      if (roman_selection_changed || (!previous.empty() && id.starts_with("user:") &&
          std::any_of(presets.begin(), presets.end(), [&](const auto& preset) {
            return absl::string_view(preset.id()) == id.substr(5);
          }))) return @"このローマ字プリセットのテーブルを読み込めませんでした。";
    } else if (roman_selection_changed || rules != previous) {
      NSString* error = [self romanError:Text(rules) personal:id.starts_with("user:")];
      if (error) return error;
    }
  }
  if (roman_selection_changed) {
    // Removing a preset reference keeps the existing table, even if it was
    // written by a version with different validation rules.
    const bool detaching = next.roman_table_preset_id().empty() &&
        !_snapshot->roman_table_preset_id().empty() &&
        next.custom_roman_table() == _snapshot->custom_roman_table();
    if (!detaching && !next.custom_roman_table().empty()) {
      NSString* error = [self romanError:Text(next.custom_roman_table()) personal:NO];
      if (error) return error;
    }
    if (next.roman_table_preset_id().empty()) next.clear_roman_table_preset_snapshot_hash();
    else next.set_roman_table_preset_snapshot_hash(mozc::CityFingerprint(next.custom_roman_table()));
  }
  if (changes[@"english_input_exceptions"]) {
    if (next.english_input_exceptions_size() > 4096) return @"英字入力の例外は4096件まで登録できます。";
    absl::flat_hash_set<std::string> inputs;
    for (const auto& entry : next.english_input_exceptions()) {
      if (!mozc::composer::EnglishInputExceptions::IsValidEntry(entry) || !inputs.insert(entry.input()).second)
        return @"英字入力の例外に無効な値または重複があります。";
    }
  }
  return nil;
}
- (NSData*)projectedConfig:(NSDictionary<NSString*,id>*)changes reset:(BOOL)reset
        englishRuleSources:(NSDictionary<NSString*, NSString*>*)sources
        externalSourceUnknownFields:(NSArray<NSData*>*)unknownFields {
  Config next;
  if ([self buildConfig:next changes:changes reset:reset englishRuleSources:sources
      externalSourceUnknownFields:unknownFields]) return nil;
  const std::string bytes = next.SerializeAsString();
  return [NSData dataWithBytes:bytes.data() length:bytes.size()];
}
- (NSString*)save:(NSDictionary<NSString*,id>*)changes reset:(BOOL)reset
    englishRuleSources:(NSDictionary<NSString*, NSString*>*)sources
    externalSourceUnknownFields:(NSArray<NSData*>*)unknownFields {
  _lastSaveCommittedConfig = NO;
  Config next;
  NSString* error = [self buildConfig:next changes:changes reset:reset englishRuleSources:sources
      externalSourceUnknownFields:unknownFields];
  if (error) return error;
  if (!_client->CheckVersionOrRestartServer()) return @"設定サーバーに接続できませんでした。";
  Config committed;
  using Output = mozc::commands::Output;
  switch (_client->CompareAndSetConfig(*_snapshot, next, &committed)) {
    case Output::CONFIG_UPDATE_SUCCESS:
      _snapshot = committed;
      _lastSaveCommittedConfig = YES;
      break;
    case Output::CONFIG_UPDATE_CONFLICT: return @"ほかで設定が変更されました。再読み込みしてから変更してください。";
    case Output::CONFIG_UPDATE_UNKNOWN: _snapshot.reset(); return @"保存結果が不明です。再読み込みしてください。";
    default: return @"設定サーバーに保存できませんでした。";
  }
  NSNumber* startup = changes[@"startup"];
  if (startup && startup.boolValue != [self isLoginItemEnabled]) {
    if (![self setLoginItemEnabled:startup.boolValue])
      return @"設定を保存しましたが、ログイン項目を変更できませんでした。";
  }
  return nil;
}
- (BOOL)isLoginItemEnabled { return mozc::MacUtil::CheckPrelauncherLoginItemStatus(); }
- (BOOL)setLoginItemEnabled:(BOOL)enabled {
  if (enabled) mozc::MacUtil::AddPrelauncherLoginItem();
  else mozc::MacUtil::RemovePrelauncherLoginItem();
  return enabled == [self isLoginItemEnabled];
}
- (BOOL)performAction:(NSString*)action {
  if ([action isEqual:@"dictionary_tool"] || [action isEqual:@"dictionary_cost_inspector"])
    return _client->LaunchTool(action.UTF8String, "");
  if ([action isEqual:@"clearHistory"]) {
    _client->CheckVersionOrRestartServer();
    return _client->ClearUserHistory();
  }
  if ([action isEqual:@"clearPrediction"]) {
    _client->CheckVersionOrRestartServer();
    return _client->ClearUserPrediction();
  }
  if ([action isEqual:@"clearUnused"]) {
    _client->CheckVersionOrRestartServer();
    return _client->ClearUnusedUserPrediction();
  }
  return NO;
}
- (NSString*)keymap:(NSInteger)preset {
  if (preset < Config::ATOK || preset > Config::MACOS) return @"";
  return ReadTable(mozc::keymap::KeyMapManager::GetKeyMapFileName(static_cast<Config::SessionKeymap>(preset)));
}
- (NSString*)romanTable:(NSString*)preset {
  if (preset.length == 0) return ReadTable("system://romanji-hiragana.tsv");
  return Text(mozc::config::GetRomanTablePreset(Utf8(preset)));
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
  return ParseBindingKey(key, &event);
}
- (NSString*)canonicalCommand:(NSString*)command {
  return Text(mozc::keymap::KeyMapManager::CanonicalCommandName(Utf8(command)));
}
- (NSArray<NSString*>*)parseCommandSequence:(NSString*)text {
  NSMutableArray* commands = [NSMutableArray array];
  for (const auto& name : mozc::keymap::KeyMapManager::ParseCommandSequence(Utf8(text))) {
    [commands addObject:Text(name)];
  }
  return commands;
}
- (BOOL)mode:(NSString*)mode acceptsCommand:(NSString*)command {
  using namespace mozc::keymap;
  static const KeyMapManager manager;
  const std::string name(Utf8(command));
  if ([mode isEqual:@"DirectInput"] || [mode isEqual:@"Direct"]) {
    DirectInputState::Commands result;
    return manager.ResolveDirectCommandName(name, &result);
  }
  if ([mode isEqual:@"Precomposition"] || [mode isEqual:@"ZeroQuerySuggestion"]) {
    PrecompositionState::Commands result;
    return manager.ResolvePrecompositionCommandName(name, &result);
  }
  if ([mode isEqual:@"Composition"] || [mode isEqual:@"Suggestion"]) {
    CompositionState::Commands result;
    return manager.ResolveCompositionCommandName(name, &result);
  }
  if ([mode isEqual:@"Conversion"] || [mode isEqual:@"LiveConversion"] ||
      [mode isEqual:@"ZenzConversion"] || [mode isEqual:@"Prediction"]) {
    ConversionState::Commands result;
    return manager.ResolveConversionCommandName(name, &result);
  }
  return NO;
}
- (BOOL)visibleKey:(NSString*)key {
  using Event = mozc::commands::KeyEvent;
  Event event;
  if (!ParseBindingKey(key, &event)) return NO;
  for (auto modifier : event.modifier_keys())
    if (modifier == Event::KEY_DOWN || modifier == Event::KEY_UP) return NO;
  return event.special_key() != Event::KANJI && event.special_key() != Event::ON &&
         event.special_key() != Event::OFF && event.special_key() != Event::TEXT_INPUT;
}
- (BOOL)key:(NSString*)key overlaps:(NSString*)other {
  mozc::commands::KeyEvent a, b;
  return ParseBindingKey(key, &a) && ParseBindingKey(other, &b) &&
         mozc::KeyEventUtil::KeyBindingPatternsOverlap(a, b);
}
- (NSString*)romanError:(NSString*)text personal:(BOOL)personal {
  if (personal && Utf8(text).size() > 64 * 1024) return @"プリセットは64 KB以内にしてください。";
  std::istringstream input{std::string(Utf8(text))};
  const int limit = personal ? mozc::roman_table_rules::kMaxPersonalRules : 10000;
  auto result = mozc::roman_table_rules::Parse(input, limit);
  if (result.ok()) return nil;
  using mozc::roman_table_rules::ParseError;
  if (result.error == ParseError::kUnusableRule)
    return [NSString stringWithFormat:@"%zu行目を変換に使えません。入力・出力の長さと、次の入力が循環していないかを確認してください。", result.error_line];
  if (result.error == ParseError::kTooManyRules)
    return [NSString stringWithFormat:@"ローマ字テーブルには%d件まで登録できます。", limit];
  if (result.error == ParseError::kNoRules) return @"ローマ字テーブルに規則を追加してください。";
  return [NSString stringWithFormat:@"ローマ字テーブルの%zu行目の形式を確認してください。", result.error_line];
}
- (NSUInteger)personalRuleCount:(NSData*)table {
  std::istringstream input{std::string(static_cast<const char*>(table.bytes) ?: "", table.length)};
  return mozc::roman_table_rules::Parse(input, mozc::roman_table_rules::kMaxPersonalRules).rules.size();
}
- (BOOL)romanConflicts:(NSString*)text {
  std::istringstream input{std::string(Utf8(text))};
  return mozc::roman_table_rules::HasConflictingInputKeys(mozc::roman_table_rules::Parse(input, 10000).rules);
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
