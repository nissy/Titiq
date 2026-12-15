// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>

#include "mac/KeyCodeMap.h"
#include "mac/lifecycle_trial/WireFacts.h"
#include "mac/lifecycle_trial_swift-Swift.h"

using mozc::commands::KeyEvent;
using mozc::commands::Output;
using mozc::commands::SessionCommand;

NSString* String(absl::string_view text) {
  return [[NSString alloc] initWithBytes:text.data() length:text.size()
                               encoding:NSUTF8StringEncoding];
}

NSUInteger UTF16Caret(NSString* text, NSUInteger points) {
  NSUInteger i = 0;
  while (i < text.length && points-- > 0) {
    const unichar lead = [text characterAtIndex:i++];
    if (CFStringIsSurrogateHighCharacter(lead) && i < text.length &&
        CFStringIsSurrogateLowCharacter([text characterAtIndex:i])) ++i;
  }
  return i;
}

@implementation TQCorrectionPacket
@end

TQTrialReply* ReplyFacts(bool ok, const Output& out, TQTrialList* list, TQTrialDelivery delivery) {
  NSString* result = out.has_result() ? String(out.result().value()) : nil;
  NSMutableArray<TQTrialSegment*>* preedit = nil;
  NSMutableString* joined = nil;
  bool valid = !out.has_result() || result != nil;
  if (out.preedit().segment_size() > 0) {
    preedit = [NSMutableArray array];
    joined = [NSMutableString string];
    for (const auto& seg : out.preedit().segment()) {
      NSString* part = String(seg.value());
      if (!part) { valid = false; break; }
      [preedit addObject:[[TQTrialSegment alloc] initWithText:part highlighted:
                         seg.annotation() == mozc::commands::Preedit::Segment::HIGHLIGHT]];
      [joined appendString:part];
    }
  }
  const auto& deletion = out.deletion_range();
  const bool undo = out.has_callback() &&
      out.callback().session_command().type() == SessionCommand::UNDO;
  TQTrialCorrection* correction = nil;
  if (out.has_callback() &&
      out.callback().session_command().type() == SessionCommand::APPLY_ZENZ_LIVE_CORRECTION) {
    TQCorrectionPacket* packet = [TQCorrectionPacket new];
    packet->command = out.callback().session_command();
    correction = [[TQTrialCorrection alloc] initWithPacket:packet
        delay:out.callback().has_delay_millisec() ? @(out.callback().delay_millisec()) : nil];
  }
  const bool other = !valid || out.has_url() || out.has_launch_tool_mode() ||
      (out.has_callback() && !undo && !correction) || (out.has_deletion_range() &&
      !(deletion.has_offset() && deletion.has_length()));
  TQTrialUndoFacts* facts = [[TQTrialUndoFacts alloc]
      initWithTag:out.result().has_undo_id() ? @(out.result().undo_id()) : nil
          callback:undo
            offset:deletion.has_offset() ? @(deletion.offset()) : nil
            length:deletion.has_length() ? @(deletion.length()) : nil
        textResult:out.has_result() && out.result().type() == mozc::commands::Result::STRING];
  const bool nonEditor = !out.unknown_fields().empty() || out.has_config() || out.has_key() ||
      out.has_engine_reload_response() || out.has_config_update_result() ||
      out.has_dictionary_cost_lookup_result() || out.has_command_sequence_resume_generation() ||
      out.replay_key_after_commit();
  return [[TQTrialReply alloc] initReceived:ok && valid consumed:out.consumed()
                               hasConsumption:out.has_consumed()
                                    effects:other result:result offset:out.result().cursor_offset()
                                   segments:preedit caret:UTF16Caret(joined, out.preedit().cursor())
                                       live:out.live_conversion() undo:facts
                                 correction:correction pending:out.zenz_live_correction_pending() list:list
                                      empty:out.preedit().segment_size() == 0 && !out.has_candidate_window() &&
                                            !out.has_config() && !out.replay_key_after_commit()
                                  activation:out.status().has_activated() ? @(out.status().activated()) : nil
                                     hiragana:out.status().has_mode() &&
                                              out.status().mode() == mozc::commands::HIRAGANA
                                       window:out.has_candidate_window() nonEditor:nonEditor
                                    delivery:delivery];
}
KeyEvent TrialModeKey(TQTrialInputMode mode) {
  KeyEvent key;
  if (mode == TQTrialInputModeDirect) {
    key.set_special_key(KeyEvent::OFF);
  } else {
    key.set_special_key(KeyEvent::ON);
    key.set_mode(mozc::commands::HIRAGANA);
  }
  return key;
}

@implementation TQKeyPacket
@end
TQKeyPacket* TrialKey(KeyCodeMap* map, NSEvent* event, TQTrialKeyIntent& intent) {
  if (event.type != NSEventTypeKeyDown) return nil;
  TQKeyPacket* packet = [TQKeyPacket new];
  const auto modifiers = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
  if (modifiers == 0 && (event.keyCode == kVK_JIS_Eisu || event.keyCode == kVK_JIS_Kana)) {
    intent = event.keyCode == kVK_JIS_Eisu ? TQTrialKeyIntentEisu : TQTrialKeyIntentKana;
    return packet;
  }
  const bool undo = event.keyCode == kVK_Delete && modifiers == NSEventModifierFlagControl;
  if (![map getMozcKeyCodeFromKeyEvent:event toMozcKeyEvent:&packet->key]) return nil;
  const bool escape = event.keyCode == kVK_Escape && modifiers == 0 &&
                      packet->key.special_key() == KeyEvent::ESCAPE;
  const bool deletion = event.keyCode == kVK_Delete && modifiers == 0 &&
                        packet->key.special_key() == KeyEvent::BACKSPACE;
  // Use KeyCodeMap's modifiers, not AppKit's unrelated keyboard flags.
  const bool candidate_down = event.keyCode == kVK_DownArrow &&
                              packet->key.special_key() == KeyEvent::DOWN &&
                              packet->key.modifier_keys_size() == 0;
  if (!(escape || undo || deletion || candidate_down || packet->key.special_key() == KeyEvent::ENTER ||
        packet->key.special_key() == KeyEvent::SPACE ||
        (packet->key.special_key() == KeyEvent::DOWN &&
         (event.modifierFlags & NSEventModifierFlagControl)) ||
        (packet->key.has_key_code() && packet->key.key_code() >= 'a' &&
         packet->key.key_code() <= 'z' && packet->key.modifier_keys_size() == 0))) {
    return nil;
  }
  if (undo) intent = TQTrialKeyIntentUndo;
  else if (escape) intent = TQTrialKeyIntentEscape;
  else if (deletion) intent = TQTrialKeyIntentBackspace;
  else if (candidate_down) intent = TQTrialKeyIntentCandidateDown;
  else intent = TQTrialKeyIntentOrdinary;
  packet->key.set_mode(mozc::commands::HIRAGANA);
  return packet;
}
