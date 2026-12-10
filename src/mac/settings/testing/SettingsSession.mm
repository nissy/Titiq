// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "mac/settings/testing/SettingsSession.h"

#include <memory>
#include "base/hash.h"
#include "base/file_util.h"
#include "base/system_util.h"
#include "client/client.h"
#include "composer/key_parser.h"
#include "config/config_handler.h"
#include "ipc/ipc_test_util.h"
#include "session/session_server.h"
#include "zenz/zenz_unix_socket_path.h"

namespace {
using namespace mozc;
class TestClients final : public client::ClientFactoryInterface {
 public:
  IPCClientFactoryOnMemory ipc;
  std::unique_ptr<client::ClientInterface> NewClient() override {
    auto client = std::make_unique<client::Client>();
    client->SetIPCClientFactory(&ipc);
    return client;
  }
};
}  // namespace

@implementation MKTestSession {
  TestClients _clients;
  std::unique_ptr<mozc::SessionServer> _server;
  std::unique_ptr<mozc::client::ClientInterface> _ime;
  mozc::commands::Output _output;
}
- (instancetype)initWithDirectory:(NSString*)directory {
  if (!(self = [super init])) return nil;
  mozc::SystemUtil::SetUserProfileDirectory(directory.fileSystemRepresentation);
  // Keep away from the installed IME's processes, as testing/gtest_main.cc
  // does: nothing installed can be launched, and the Zenz socket is not the
  // installed scorer's.
  const std::string root = directory.fileSystemRepresentation;
  mozc::SystemUtil::SetServerDirectoryForTesting(mozc::FileUtil::JoinPath(root, "not_installed"));
  mozc::zenz::SetZenzUnixSocketDirectoryForTesting(mozc::FileUtil::JoinPath(root, "zenz"));
  if (!mozc::zenz::GetZenzUnixSocketPath().starts_with(root + "/")) return nil;
  mozc::client::ClientFactory::SetClientFactory(&_clients);
  auto initial = mozc::config::ConfigHandler::GetCopiedConfig();
  initial.set_use_auto_conversion(false);
  initial.set_use_live_conversion(false);
  initial.set_use_zenz_live_correction(false);
  initial.set_learn_typing_corrections(false);
  initial.set_live_conversion_min_key_length(2);
  initial.set_punctuation_method(mozc::config::Config::COMMA_PERIOD);
  initial.GetReflection()->MutableUnknownFields(&initial)->AddVarint(20000, 42);
  mozc::config::ConfigHandler::SetConfig(initial);
  _server = std::make_unique<mozc::SessionServer>();
  _server->SetMachPortManager(_clients.ipc.OnMemoryPortManager());
  if (!_server->Connected()) return nil;
  _server->LoopAndReturn();
  _ime = _clients.NewClient();
  return self;
}
- (BOOL)key:(const char*)name {
  mozc::commands::KeyEvent event;
  return mozc::KeyParser::ParseKey(name, &event) && _ime->SendKey(event, &_output);
}
- (BOOL)type:(const char*)text {
  for (char c : std::string(text)) if (![self key:std::string(1, c).c_str()]) return NO;
  return YES;
}
- (BOOL)verifyOriginalSettings {
  return [self type:"ai"] && !_output.live_conversion() && !_output.live_conversion_pending() && [self key:"ESC"];
}
- (BOOL)verifyTypingCorrection {
  if (![self type:"kudasia"] || ![self key:"Backspace"] || ![self key:"Backspace"] ||
      ![self type:"sai"] || ![self key:"Space"] || ![self key:"Enter"] ||
      ![self type:"kudasia"] || ![self key:"Space"]) return NO;
  bool learned = false;
  for (const auto& c : _output.all_candidate_words().candidates())
    if (c.annotation().description().find("打ち間違え") != std::string::npos) learned = true;
  return [self key:"Enter"] && learned;
}
- (BOOL)verifyLiveConversion {
  if (![self type:"ai"]) return NO;
  if (_output.has_callback()) {
    auto command = _output.callback().session_command();
    // Live conversion runs at once; only a Zenz check may follow it.
    if (command.type() != mozc::commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION ||
        !_ime->SendCommand(command, &_output)) return NO;
  }
  return _output.live_conversion() && [self key:"ESC"];
}
- (BOOL)verifyHiraganaCommitWithKey:(NSString*)key {
  mozc::commands::SessionCommand reset;
  reset.set_type(mozc::commands::SessionCommand::RESET_CONTEXT);
  if (!_ime->SendCommand(reset, &_output)) return NO;
  if (![self type:"ai"] || ![self key:key.UTF8String]) return NO;
  if (!_output.has_result() && _output.has_callback()) {
    auto command = _output.callback().session_command();
    if (!_ime->SendCommand(command, &_output)) return NO;
  }
  if (_output.result().value() != "あい") {
    fprintf(stderr, "Hiragana assignment returned: %s\n", _output.DebugString().c_str());
    return NO;
  }
  return YES;
}
- (BOOL)markExternalSources {
  auto profile = mozc::config::ConfigHandler::GetCopiedConfig();
  if (profile.external_dictionary_source_options_size() != 2) return NO;
  for (int i = 0; i < 2; ++i) {
    auto* row = profile.mutable_external_dictionary_source_options(i);
    row->clear_display_name();
    row->clear_match_mode();
    auto* fields = row->GetReflection()->MutableUnknownFields(row);
    fields->Clear();
    fields->AddVarint(17000, i + 1);
    if (i == 0) fields->AddVarint(row->kMatchModeFieldNumber, 42);
  }
  return mozc::config::ConfigHandler::SetConfig(profile);
}
- (BOOL)markEnglishRule:(NSString*)input value:(int)value {
  auto profile = mozc::config::ConfigHandler::GetCopiedConfig();
  for (auto& rule : *profile.mutable_english_input_exceptions()) {
    if (rule.input() == input.UTF8String) {
      rule.GetReflection()->MutableUnknownFields(&rule)->AddVarint(17000, value);
      return mozc::config::ConfigHandler::SetConfig(profile);
    }
  }
  return NO;
}
- (BOOL)installLegacyRomanPreset:(NSData*)table {
  auto profile = mozc::config::ConfigHandler::GetCopiedConfig();
  profile.clear_user_roman_table_presets();
  auto* preset = profile.add_user_roman_table_presets();
  preset->set_id("legacy");
  preset->set_name("Legacy");
  preset->set_table(static_cast<const char*>(table.bytes), table.length);
  profile.set_roman_table_preset_id("user:legacy");
  profile.set_custom_roman_table(preset->table());
  profile.set_roman_table_preset_snapshot_hash(mozc::CityFingerprint(preset->table()));
  return mozc::config::ConfigHandler::SetConfig(profile);
}
- (BOOL)installEmptyProfile {
  return mozc::config::ConfigHandler::SetConfig(mozc::config::Config());
}
- (BOOL)installRomanSearchScopeProfile {
  mozc::config::Config profile;
  profile.set_custom_roman_table("ka\tか");
  profile.set_roman_editor_search_scope(mozc::config::Config::ROMAN_SEARCH_OUTPUT);
  return mozc::config::ConfigHandler::SetConfig(profile);
}
- (void)reloadProfile {
  mozc::config::ConfigHandler::Reload();
}
- (BOOL)installLegacyAppearanceStyle {
  mozc::config::Config profile;
  profile.set_candidate_ruby_font_name("Inherited");
  auto* style = profile.mutable_ruby_window_custom_color_palette();
  style->set_background_color(999);
  style->GetReflection()->MutableUnknownFields(style)->AddVarint(19000, 42);
  return mozc::config::ConfigHandler::SetConfig(profile);
}
- (BOOL)verifyPersistedSettings {
  mozc::config::ConfigHandler::Reload();
  mozc::config::Config config;
  return _ime->GetConfig(&config) && config.use_live_conversion() && config.learn_typing_corrections() &&
         config.punctuation_method() == mozc::config::Config::COMMA_PERIOD && [&config] {
           const auto& fields = config.GetReflection()->GetUnknownFields(config);
           for (int i = 0; i < fields.field_count(); ++i) {
             const auto& field = fields.field(i);
             if (field.number() == 20000 && field.varint() == 42) return true;
           }
           return false;
         }();
}
- (void)shutdown {
  _ime.reset();
  mozc::commands::Input shutdown;
  shutdown.set_type(mozc::commands::Input::SHUTDOWN);
  std::string response;
  _clients.ipc.NewClient("session")->Call(shutdown.SerializeAsString(), &response, absl::Seconds(3));
  _server->Wait();
  _server.reset();
  mozc::client::ClientFactory::SetClientFactory(nullptr);
}
@end
