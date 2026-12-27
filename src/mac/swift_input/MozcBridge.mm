// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/BridgeTypes.h"

#import <Carbon/Carbon.h>

#include <cstdint>
#include <limits>
#include <memory>
#include <optional>
#include <string>

#include "absl/time/time.h"
#include "client/client.h"
#include "client/client_interface.h"
#include "client/start_record.h"
#include "client/wait_limits.h"
#import "mac/KeyCodeMap.h"
#include "mac/swift_input/BridgeNames.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "session/zenz_context_request.h"

namespace {

using mozc::commands::Context;
using mozc::commands::KeyEvent;
using mozc::commands::Output;
using mozc::commands::Preedit;
using mozc::commands::SessionCommand;

bool DecodeCommand(NSData *data, SessionCommand *command) {
  return data.length > 0 && data.length <= std::numeric_limits<int>::max() &&
         command->ParseFromArray(data.bytes, static_cast<int>(data.length));
}

std::string EncodeText(NSString *text) {
  return std::string(text.UTF8String, [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
}

NSString *DecodeText(const std::string &text) {
  return [[NSString alloc] initWithBytes:text.data()
                                 length:text.size()
                               encoding:NSUTF8StringEncoding];
}

NSString *WordEnds(const mozc::config::Config &config) {
  using mozc::config::Config;
  NSMutableString *ends = [NSMutableString string];
  if (!config.use_auto_conversion()) return ends;
  const uint32_t keys = config.auto_conversion_key();
  if (keys & Config::AUTO_CONVERSION_KUTEN) [ends appendString:@".。．"];
  if (keys & Config::AUTO_CONVERSION_TOUTEN) [ends appendString:@",、，"];
  if (keys & Config::AUTO_CONVERSION_QUESTION_MARK) [ends appendString:@"?？"];
  if (keys & Config::AUTO_CONVERSION_EXCLAMATION_MARK) [ends appendString:@"!！"];
  return ends;
}

// Preserve the renderer's native page data, including row annotations,
// shortcuts and nested pages. Commits and callbacks never enter this copy.
NSData *DisplayData(const Output &output) {
  if (!output.has_candidate_window() && !output.has_preedit()) return nil;
  Output display;
  if (output.has_candidate_window()) *display.mutable_candidate_window() = output.candidate_window();
  if (output.has_preedit()) *display.mutable_preedit() = output.preedit();
  if (output.has_live_conversion()) display.set_live_conversion(output.live_conversion());
  if (output.retry_whole_text()) display.set_retry_whole_text(true);
  if (output.has_live_conversion_pending()) {
    display.set_live_conversion_pending(output.live_conversion_pending());
  }
  if (output.has_pre_live_conversion_reading()) {
    display.set_pre_live_conversion_reading(output.pre_live_conversion_reading());
  }
  if (output.has_zenz_live_correction_pending()) {
    display.set_zenz_live_correction_pending(output.zenz_live_correction_pending());
  }
  std::string bytes;
  if (!display.SerializeToString(&bytes)) return nil;
  return [NSData dataWithBytes:bytes.data() length:bytes.size()];
}

TitiqKeyFamily Family(const KeyEvent &key, NSEventModifierFlags modifiers) {
  switch (key.special_key()) {
    case KeyEvent::SPACE: return TitiqKeyFamilySpace;
    case KeyEvent::ENTER: return TitiqKeyFamilyEnter;
    case KeyEvent::BACKSPACE:
    case KeyEvent::DEL: return TitiqKeyFamilyDelete;
    case KeyEvent::ESCAPE: return TitiqKeyFamilyEscape;
    case KeyEvent::TAB: return TitiqKeyFamilyTab;
    case KeyEvent::HOME:
    case KeyEvent::END:
    case KeyEvent::PAGE_UP:
    case KeyEvent::PAGE_DOWN:
    case KeyEvent::LEFT:
    case KeyEvent::RIGHT:
    case KeyEvent::UP:
    case KeyEvent::DOWN: return TitiqKeyFamilyArrow;
    default:
      if (key.has_special_key() || !key.has_key_code() ||
          (modifiers & (NSEventModifierFlagControl | NSEventModifierFlagCommand))) {
        return TitiqKeyFamilyOther;
      }
      return (modifiers & NSEventModifierFlagShift) ? TitiqKeyFamilyShiftCharacter
                                                    : TitiqKeyFamilyCharacter;
  }
}

// The only place that reads callback command types: by name, not number.
TitiqCallbackAction CallbackAction(SessionCommand::CommandType type) {
  switch (type) {
    case SessionCommand::APPLY_ZENZ_LIVE_CORRECTION: return TitiqCallbackActionCorrection;
    case SessionCommand::CONVERT_REVERSE: return TitiqCallbackActionReconvert;
    case SessionCommand::UNDO: return TitiqCallbackActionUndo;
    default: return TitiqCallbackActionOther;
  }
}

// Every ToolMode by name: one added to the protobuf fails this switch.
std::optional<TitiqTool> Tool(Output::ToolMode mode) {
  switch (mode) {
    case Output::NO_TOOL: return std::nullopt;
    case Output::CONFIG_DIALOG: return TitiqToolConfig;
    case Output::DICTIONARY_TOOL: return TitiqToolDictionary;
    case Output::WORD_REGISTER_DIALOG: return TitiqToolWordRegister;
  }
  return std::nullopt;
}

}  // namespace

@implementation TitiqStatus

- (instancetype)initWithStatus:(const mozc::commands::Status &)status {
  self = [super init];
  if (!self) return nil;
  if (status.has_activated()) _activated = @(status.activated());
  if (const auto mode = status.has_mode() ? titiq::names::InputMode(status.mode()) : std::nullopt) {
    _mode = @(*mode);
  }
  if (const auto mode = status.has_comeback_mode() ? titiq::names::InputMode(status.comeback_mode())
                                                   : std::nullopt) {
    _comebackMode = @(*mode);
  }
  if (status.has_undo_available()) _undoAvailable = @(status.undo_available());
  return self;
}

@end

@implementation TitiqPreeditSegment

- (instancetype)initWithSegment:(const Preedit::Segment &)segment {
  self = [super init];
  if (!self) return nil;
  _highlighted = segment.annotation() == Preedit::Segment::HIGHLIGHT;
  _value = DecodeText(segment.value());
  _valueLength = segment.value_length();
  if (segment.has_key()) _key = DecodeText(segment.key());
  if (segment.has_is_pending_roman()) _pendingRoman = @(segment.is_pending_roman());
  if (segment.has_corrected_reading()) _correctedReading = DecodeText(segment.corrected_reading());
  return self;
}

@end

@implementation TitiqCandidateRow

- (instancetype)initWithCandidate:(const mozc::commands::CandidateWindow::Candidate &)candidate {
  self = [super init];
  if (!self) return nil;
  _index = candidate.index();
  if (candidate.has_id()) _candidateID = @(candidate.id());
  _value = DecodeText(candidate.value());
  if (candidate.has_pinned()) _pinned = @(candidate.pinned());
  if (candidate.has_pin_eligible()) _pinEligible = @(candidate.pin_eligible());
  return self;
}

@end

@implementation TitiqCandidatePage

- (instancetype)initWithWindow:(const mozc::commands::CandidateWindow &)window {
  self = [super init];
  if (!self) return nil;
  if (const auto category =
          window.has_category() ? titiq::names::CandidateCategory(window.category()) : std::nullopt) {
    _category = @(*category);
  }
  if (window.has_focused_index()) _focusedIndex = @(window.focused_index());
  _size = window.size();
  _position = window.position();
  if (window.has_page_size()) _pageSize = @(window.page_size());
  NSMutableArray<TitiqCandidateRow *> *rows =
      [NSMutableArray arrayWithCapacity:window.candidate_size()];
  for (const auto &candidate : window.candidate()) {
    [rows addObject:[[TitiqCandidateRow alloc] initWithCandidate:candidate]];
  }
  _rows = [rows copy];
  return self;
}

@end

@implementation TitiqCallback

- (instancetype)initWithCallback:(const Output::Callback &)callback {
  self = [super init];
  if (!self) return nil;
  if (callback.has_automatic_live_correction()) {
    _automaticLiveCorrection = @(callback.automatic_live_correction());
  }
  if (callback.has_delay_millisec()) _delayMillisec = @(callback.delay_millisec());
  if (callback.has_session_command()) {
    const auto &command = callback.session_command();
    std::string bytes;
    if (!command.SerializeToString(&bytes)) return nil;
    _commandData = [NSData dataWithBytes:bytes.data() length:bytes.size()];
    _action = @(CallbackAction(command.type()));
    if (command.has_live_conversion_generation()) {
      _generation = @(command.live_conversion_generation());
    }
    if (command.has_live_conversion_key()) _reading = DecodeText(command.live_conversion_key());
  }
  return self;
}

@end

@implementation TitiqKeyReply

- (instancetype)initWithOutput:(const Output &)output sent:(BOOL)sent {
  self = [super init];
  if (!self) return nil;
  _sent = sent;
  _renderData = DisplayData(output);
  if (output.has_launch_tool_mode()) {
    if (const auto tool = Tool(output.launch_tool_mode())) _launchTool = @(*tool);
  }
  if (output.has_url()) _url = DecodeText(output.url());
  if (output.has_id()) _sessionID = @(output.id());
  if (const auto error = titiq::names::ReplyError(output)) _errorCode = @(*error);
  if (output.has_consumed()) _consumed = @(output.consumed());
  if (output.has_private_input()) _privateInput = @(output.private_input());
  if (const auto mode = output.has_mode() ? titiq::names::InputMode(output.mode()) : std::nullopt) {
    _mode = @(*mode);
  }
  if (output.has_status()) _status = [[TitiqStatus alloc] initWithStatus:output.status()];
  if (output.has_result()) {
    const auto &result = output.result();
    _result = DecodeText(result.value());
    if (result.has_key()) _resultKey = DecodeText(result.key());
    if (result.has_cursor_offset()) _resultCursorOffset = @(result.cursor_offset());
    if (result.has_undo_id()) _undoID = @(result.undo_id());
  }
  if (output.has_preedit()) {
    const auto &preedit = output.preedit();
    NSMutableArray<TitiqPreeditSegment *> *segments =
        [NSMutableArray arrayWithCapacity:preedit.segment_size()];
    for (const auto &segment : preedit.segment()) {
      [segments addObject:[[TitiqPreeditSegment alloc] initWithSegment:segment]];
    }
    _segments = [segments copy];
    if (preedit.has_cursor()) _cursor = @(preedit.cursor());
    if (preedit.has_highlighted_position()) _highlightedPosition = @(preedit.highlighted_position());
    if (preedit.has_is_toggleable()) _toggleable = @(preedit.is_toggleable());
  }
  if (output.has_replay_key_after_commit()) {
    _replayKeyAfterCommit = @(output.replay_key_after_commit());
  }
  _hasDeletion = output.has_deletion_range();
  if (_hasDeletion) {
    const auto &deletion = output.deletion_range();
    if (deletion.has_offset()) _deletionOffset = @(deletion.offset());
    if (deletion.has_length()) _deletionLength = @(deletion.length());
  }
  if (output.has_candidate_window()) {
    _candidates = [[TitiqCandidatePage alloc] initWithWindow:output.candidate_window()];
  }
  if (output.has_callback()) _callback = [[TitiqCallback alloc] initWithCallback:output.callback()];
  if (output.has_live_conversion()) _liveConversion = @(output.live_conversion());
  if (output.has_live_conversion_pending()) {
    _liveConversionPending = @(output.live_conversion_pending());
  }
  if (output.has_pre_live_conversion_reading()) {
    _preLiveConversionReading = @(output.pre_live_conversion_reading());
  }
  if (output.has_zenz_live_correction_pending()) {
    _zenzLiveCorrectionPending = @(output.zenz_live_correction_pending());
  }
  if (output.has_zenz_preceding_text_request_length()) {
    _zenzPrecedingTextRequestLength = @(output.zenz_preceding_text_request_length());
  }
  return self;
}

@end

@implementation TitiqMappedKey {
  KeyEvent key_;
}

- (instancetype)initWithKey:(const KeyEvent &)key family:(TitiqKeyFamily)family {
  return [self initWithKey:key kana:nil family:family];
}

- (instancetype)initWithKey:(const KeyEvent &)key
                       kana:(NSString *)kana
                     family:(TitiqKeyFamily)family {
  self = [super init];
  if (!self) return nil;
  key_ = key;
  _kana = [kana copy];
  _family = family;
  return self;
}

- (KeyEvent)nativeKey {
  return key_;
}

@end

@implementation TitiqKeyContext {
  Context context_;
}

- (instancetype)initWithRevision:(uint32_t)revision
         revisionAfterDelegation:(NSNumber *)revisionAfterDelegation
                          secure:(BOOL)secure
                       preceding:(NSString *)preceding
                      correction:(NSString *)correction
                    privateInput:(NSNumber *)privateInput
                        vertical:(BOOL)vertical
         immediateLiveConversion:(BOOL)immediateLiveConversion
              suppressSuggestion:(BOOL)suppressSuggestion {
  self = [super init];
  if (!self) return nil;
  context_.set_revision(static_cast<int32_t>(revision));
  if (revisionAfterDelegation) {
    context_.set_revision_after_delegation(
        static_cast<int32_t>(revisionAfterDelegation.unsignedIntValue));
  }
  if (privateInput) context_.set_is_private_input(privateInput.boolValue);
  if (immediateLiveConversion) context_.set_immediate_live_conversion(true);
  if (vertical) context_.set_vertical_writing(true);
  if (suppressSuggestion) context_.add_experimental_features("google_search_box");
  if (secure) {
    context_.set_input_field_type(Context::PASSWORD);
  } else {
    if (preceding) context_.set_preceding_text(EncodeText(preceding));
    if (correction) context_.set_zenz_preceding_text(EncodeText(correction));
  }
  return self;
}

- (Context)nativeContext {
  return context_;
}

@end

@implementation TitiqMozcBridge {
  std::unique_ptr<mozc::client::ClientInterface> client_;
  KeyCodeMap *keyCodeMap_;
}

- (instancetype)init {
  self = [super init];
  if (!self) return nil;
  client_ = mozc::client::ClientFactory::NewClient();
  _wordEnds = @"";
  if (client_) client_->SetProtectionProbe([] { return IsSecureEventInputEnabled() != 0; });
  keyCodeMap_ = [[KeyCodeMap alloc] init];
  return self;
}

+ (uint64_t)limit:(TitiqLimit)limit {
  const auto time = [limit] {
    switch (limit) {
      case TitiqLimitKey:
        return mozc::client::kKeyWait;
      case TitiqLimitBrief:
        return mozc::client::kBriefWait;
      case TitiqLimitEvent:
        return mozc::client::kEventWait;
      case TitiqLimitWrite:
        return mozc::client::kWriteStart;
      case TitiqLimitMarkedWrite:
        return mozc::client::kMarkedWriteStart;
      case TitiqLimitStart:
        return mozc::client::kStartWait;
      case TitiqLimitHold:
        return mozc::client::kHoldInterval;
    }
  };
  return absl::ToInt64Nanoseconds(time());
}

+ (uint64_t)converterTime {
  return absl::ToInt64Nanoseconds(mozc::client::ConverterTime::Now() - absl::UnixEpoch());
}

- (void)allow:(TitiqPatience)answer
         until:(uint64_t)deadline
      cutShort:(BOOL)cutShort
          full:(BOOL)full
         typed:(BOOL)typed
    newSession:(BOOL)newSession
      replaces:(BOOL)replaces {
  using mozc::client::Patience;
  if (!client_) return;
  Patience patience;
  switch (answer) {
    case TitiqPatienceWait:
      patience.answer = Patience::kWait;
      break;
    case TitiqPatienceAsk:
      patience.answer = Patience::kAsk;
      break;
    case TitiqPatienceLeave:
      patience.answer = Patience::kLeave;
      break;
  }
  patience.deadline = absl::UnixEpoch() + absl::Nanoseconds(deadline);
  patience.cut_short = cutShort;
  patience.full = full;
  patience.typed = typed;
  patience.new_session = newSession;
  patience.replaces = replaces;
  client_->SetPatience(patience);
}

- (BOOL)prepare {
  if (!client_) return NO;
  const auto method = keyCodeMap_.inputMode;
  keyCodeMap_ = [[KeyCodeMap alloc] init];
  keyCodeMap_.inputMode = method;
  client_->NotifyInputOwnerChanged();
  return YES;
}

- (BOOL)connect {
  return client_ && client_->EnsureConnection();
}

- (BOOL)mayAnswerLater {
  return client_ && client_->MayAnswerLater();
}

- (void)heldEditShown {
  if (client_) client_->HeldEditShown();
}

- (BOOL)configureDeletion:(BOOL)deletion suppressLive:(BOOL)suppress
                     bind:(BOOL (NS_NOESCAPE ^)(BOOL japaneseLayout))bind {
  using mozc::commands::Capability;
  using mozc::config::Config;
  // Binding can reenter IMK and install a newer configuration. Publish
  // nothing until the caller confirms it still owns the same operation.
  Config config;
  const bool loaded = client_ && (client_->GetConfig(&config) ||
                                  (client_->EnsureConnection() && client_->GetConfig(&config)));
  if (bind && !bind(loaded && config.use_japanese_layout())) return NO;
  if (!loaded) return NO;

  Capability capability;
  capability.set_text_deletion(deletion ? Capability::DELETE_PRECEDING_TEXT
                                        : Capability::NO_TEXT_DELETION_CAPABILITY);
  capability.set_suppress_live_conversion(suppress);
  client_->set_client_capability(capability);
  keyCodeMap_.inputMode = config.preedit_method() == Config::KANA ? KANA : ASCII;
  _liveConversion = config.use_live_conversion() && !suppress;
  _correctionContext = config.use_zenz_live_correction();
  _japaneseLayout = config.use_japanese_layout();
  _kanaInput = config.preedit_method() == Config::KANA;
  _wordEnds = WordEnds(config);
  _yenAsBackslash = config.yen_sign_character() == Config::BACKSLASH;
  _reconversionLength = mozc::session::GetZenzPrecedingTextRequestLength(
      config, Context::NORMAL, /*may_snapshot_client_context=*/true);
  return YES;
}

- (TitiqMappedKey *)mapEvent:(NSEvent *)event direct:(BOOL)direct {
  if (!client_ || (event.type != NSEventTypeKeyDown && event.type != NSEventTypeFlagsChanged)) {
    return nil;
  }
  KeyEvent key;
  if (event.type == NSEventTypeKeyDown && [keyCodeMap_ isModeSwitchingKey:event]) {
    if (event.modifierFlags & NSEventModifierFlagCommand) return nil;
    return [[TitiqMappedKey alloc] initWithKey:key family:event.keyCode == kVK_JIS_Kana
                                                        ? TitiqKeyFamilyKana : TitiqKeyFamilyEisu];
  }
  if (![keyCodeMap_ getMozcKeyCodeFromKeyEvent:event toMozcKeyEvent:&key] ||
      (!key.has_key_code() && !key.has_key_string() && !key.has_special_key() &&
       key.modifier_keys_size() == 0)) return nil;
  TitiqKeyFamily family = Family(key, event.modifierFlags);
  if (direct) {
    if (client_->IsDirectModeCommand(key)) {
      family = TitiqKeyFamilyDirectCommand;
    } else if (event.keyCode == kVK_JIS_Yen && event.modifierFlags == 0 && _yenAsBackslash) {
      family = TitiqKeyFamilyBackslash;
    } else {
      return nil;
    }
  }
  return [[TitiqMappedKey alloc] initWithKey:key kana:[self kanaFor:event key:key] family:family];
}

- (NSString *)kanaFor:(NSEvent *)event key:(const KeyEvent &)key {
  if (event.type != NSEventTypeKeyDown || key.has_special_key()) return nil;
  if (key.has_key_string()) return @(key.key_string().c_str());
  const auto method = keyCodeMap_.inputMode;
  KeyEvent kana;
  keyCodeMap_.inputMode = KANA;
  const bool mapped = [keyCodeMap_ getMozcKeyCodeFromKeyEvent:event toMozcKeyEvent:&kana];
  keyCodeMap_.inputMode = method;
  return mapped && kana.has_key_string() ? @(kana.key_string().c_str()) : nil;
}

- (TitiqMappedKey *)remap:(TitiqMappedKey *)mapped {
  KeyEvent key = [mapped nativeKey];
  if (!mapped.kana) return mapped;
  if (_kanaInput) {
    key.set_key_string(mapped.kana.UTF8String);
  } else {
    key.clear_key_string();
  }
  return [[TitiqMappedKey alloc] initWithKey:key kana:mapped.kana family:mapped.family];
}

// All SDK observations precede this last check. A change in either direction
// invalidates permission to send selected text. A normal key can continue
// without its prefix, but the read-only probe must not start in a password.
- (TitiqKeyReply *)dispatchKey:(const KeyEvent *)key test:(BOOL)test
                       command:(const SessionCommand *)command nativeContext:(Context &)context {
  if (!client_) return nil;
  const bool protectedRequest = context.input_field_type() == Context::PASSWORD;
  const bool secure = IsSecureEventInputEnabled();
  if (command && command->type() == SessionCommand::CONVERT_REVERSE && secure != protectedRequest) {
    return nil;
  }
  if (secure || protectedRequest) {
    if (test) return nil;
    context.clear_preceding_text();
    context.clear_zenz_preceding_text();
    context.set_input_field_type(Context::PASSWORD);
  }
  Output output;
  const bool sent = command ? client_->SendCommandWithContext(*command, context, &output)
                    : test  ? client_->TestSendKeyWithContext(*key, context, &output)
                            : client_->SendKeyWithContext(*key, context, &output);
  return [[TitiqKeyReply alloc] initWithOutput:output sent:sent];
}

- (TitiqKeyReply *)dispatchKey:(const KeyEvent *)key test:(BOOL)test
                       command:(const SessionCommand *)command context:(TitiqKeyContext *)request {
  if (!request) return nil;
  Context context = [request nativeContext];
  return [self dispatchKey:key test:test command:command nativeContext:context];
}

- (TitiqKeyReply *)key:(TitiqMappedKey *)mapped test:(BOOL)test mode:(TitiqInputMode)mode
                context:(TitiqKeyContext *)context {
  KeyEvent key = [mapped nativeKey];
  key.set_mode(titiq::names::CompositionMode(mode));
  return [self dispatchKey:&key test:test command:nullptr context:context];
}

- (TitiqKeyReply *)action:(TitiqAction)action mode:(TitiqInputMode)mode
                  context:(TitiqKeyContext *)context {
  if (action == TitiqActionTurnOn || action == TitiqActionTurnOff) {
    KeyEvent key;
    key.set_special_key(action == TitiqActionTurnOn ? KeyEvent::ON : KeyEvent::OFF);
    return [self dispatchKey:&key test:NO command:nullptr context:context];
  }
  SessionCommand command;
  switch (action) {
    case TitiqActionMode:
      // Direct input is turning off, never a composition mode.
      if (mode == TitiqInputModeDirect) return nil;
      command.set_type(SessionCommand::SWITCH_COMPOSITION_MODE);
      command.set_composition_mode(titiq::names::CompositionMode(mode));
      break;
    case TitiqActionStayOff:
      command.set_type(SessionCommand::TURN_OFF_IME);
      break;
    case TitiqActionCommitRaw: command.set_type(SessionCommand::COMMIT_RAW_TEXT); break;
    case TitiqActionToggleKana: command.set_type(SessionCommand::TOGGLE_HIRAGANA_KATAKANA); break;
    case TitiqActionSubmit: command.set_type(SessionCommand::SUBMIT); break;
    case TitiqActionReset: command.set_type(SessionCommand::RESET_CONTEXT); break;
    case TitiqActionTurnOn:
    case TitiqActionTurnOff: return nil;  // Sent as keys above.
  }
  return [self dispatchKey:nullptr test:NO command:&command context:context];
}

- (TitiqKeyReply *)candidate:(TitiqRowAction)action category:(TitiqCandidateCategory)category
                  identifier:(int32_t)identifier value:(NSString *)value
                     reading:(NSString *)reading context:(TitiqKeyContext *)context {
  if (!value.length) return nil;
  SessionCommand command;
  switch (action) {
    case TitiqRowActionSelect: command.set_type(SessionCommand::SELECT_CANDIDATE); break;
    case TitiqRowActionHighlight: command.set_type(SessionCommand::HIGHLIGHT_CANDIDATE); break;
    case TitiqRowActionSubmit: command.set_type(SessionCommand::SUBMIT_CANDIDATE); break;
    case TitiqRowActionPin:
    case TitiqRowActionUnpin:
      if (!reading.length || category != TitiqCandidateCategoryConversion) return nil;
      command.set_type(action == TitiqRowActionPin ? SessionCommand::PIN_CANDIDATE
                                                 : SessionCommand::UNPIN_CANDIDATE);
      command.set_pin_reading(EncodeText(reading));
      break;
  }
  if (!command.has_pin_reading()) {
    command.set_candidate_category(titiq::names::Category(category));
  }
  command.set_text(EncodeText(value));
  command.set_id(identifier);
  return [self dispatchKey:nullptr test:NO command:&command context:context];
}

- (TitiqKeyReply *)callback:(NSData *)data context:(TitiqKeyContext *)request {
  SessionCommand command;
  // Selection and undo need a freshly observed target and cannot be sent
  // directly from the server's callback.
  if (!request || !DecodeCommand(data, &command) ||
      command.type() == SessionCommand::CONVERT_REVERSE || command.type() == SessionCommand::UNDO) {
    return nil;
  }
  // Delayed bindings can edit a reading too. Forward only the policy and
  // protection, never the surrounding text or the original key's revision.
  const Context source = [request nativeContext];
  Context context;
  if (source.immediate_live_conversion()) context.set_immediate_live_conversion(true);
  if (source.input_field_type() == Context::PASSWORD) {
    context.set_input_field_type(Context::PASSWORD);
  }
  return [self dispatchKey:nullptr test:NO command:&command nativeContext:context];
}

- (TitiqKeyReply *)reconvert:(NSString *)text callback:(NSData *)data
                      context:(TitiqKeyContext *)context {
  SessionCommand command;
  const std::string selection = EncodeText(text);
  if (data && (!DecodeCommand(data, &command) || command.type() != SessionCommand::CONVERT_REVERSE ||
               (command.has_text() && command.text() != selection))) return nil;
  command.set_type(SessionCommand::CONVERT_REVERSE);
  command.set_text(selection);
  command.set_defer_reconversion(true);
  return [self dispatchKey:nullptr test:NO command:&command context:context];
}

- (TitiqKeyReply *)undo:(uint64_t)identifier prepare:(BOOL)prepare
                 context:(TitiqKeyContext *)context {
  SessionCommand command;
  command.set_type(prepare ? SessionCommand::PREPARE_UNDO : SessionCommand::UNDO);
  command.set_undo_id(identifier);
  return [self dispatchKey:nullptr test:NO command:&command context:context];
}

@end
