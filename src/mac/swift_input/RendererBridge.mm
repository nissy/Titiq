// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/BridgeTypes.h"

#import <InputMethodKit/InputMethodKit.h>
#include <unistd.h>

#include <cmath>
#include <cstdint>
#include <memory>
#include <optional>

#import "mac/renderer_receiver.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "protocol/renderer_command.pb.h"
#import "renderer/mac/live_reading.h"
#include "renderer/mac/mac_candidate_interaction.h"
#include "renderer/renderer_client.h"

namespace {

using mozc::commands::CandidateWindow;
using mozc::commands::Output;
using mozc::commands::RendererCommand;
using mozc::commands::SessionCommand;

// RendererReceiver is process-wide. Only one controller owns its windows.
// Keep the IMK participants weak across run loop turns.
RendererReceiver *receiver;
__weak id<TitiqRendererSink> activeSink;
__weak id activeClient;
__weak TitiqRendererBridge *presenter;

NSString *ModeIdentifier(int32_t mode) {
  switch (mode) {
    case mozc::commands::DIRECT:
    case mozc::commands::HALF_ASCII: return @"com.apple.inputmethod.Roman";
    case mozc::commands::HIRAGANA: return @"com.apple.inputmethod.Japanese";
    case mozc::commands::FULL_KATAKANA: return @"com.apple.inputmethod.Japanese.Katakana";
    case mozc::commands::HALF_KATAKANA: return @"com.apple.inputmethod.Japanese.HalfWidthKana";
    case mozc::commands::FULL_ASCII: return @"com.apple.inputmethod.Japanese.FullWidthRoman";
    default: return nil;
  }
}

// IMKBaseline uses the renderer's top-left coordinates. A line rectangle
// without a baseline is in Cocoa screen coordinates instead.
bool MeasureLine(id client, int32_t position, RendererCommand::Rectangle *box,
                 std::optional<int32_t> left, bool &vertical) {
  NSRect line = NSZeroRect;
  NSDictionary *attributes = [client attributesForCharacterIndex:position lineHeightRectangle:&line];
  NSValue *baseline = attributes[@"IMKBaseline"];
  NSPoint point;
  if (baseline) {
    point = baseline.pointValue;
  } else {
    NSScreen *screen = NSScreen.screens.firstObject;
    if (!screen || NSIsEmptyRect(line)) return false;
    point = NSMakePoint(NSMinX(line), NSMaxY(screen.frame) - NSMinY(line));
  }
  const double x = left ? *left : point.x;
  const double y = point.y;
  const double width = NSWidth(line), height = NSHeight(line);
  if (!(width >= 0 && height >= 0 && x >= INT32_MIN && x + width <= INT32_MAX &&
        y <= INT32_MAX && y - height >= INT32_MIN)) return false;
  box->set_left(x);
  box->set_right(x + width);
  box->set_top(y - height);
  box->set_bottom(y);
  NSNumber *orientation = attributes[IMKTextOrientationName];
  if ([orientation isKindOfClass:NSNumber.class]) vertical = !orientation.boolValue;
  return true;
}

bool StoreBounds(NSRect rect, double x, double y, RendererCommand::Rectangle *box) {
  const double left = x + NSMinX(rect), right = x + NSMaxX(rect);
  const double top = y - NSMaxY(rect), bottom = y - NSMinY(rect);
  if (!(INT32_MIN <= left && left < right && right <= INT32_MAX &&
        INT32_MIN <= top && top < bottom && bottom <= INT32_MAX)) return false;
  box->set_left(std::floor(left));
  box->set_right(std::ceil(right));
  box->set_top(std::floor(top));
  box->set_bottom(std::ceil(bottom));
  return true;
}

// Measure a whole marked span from its line fragments. Never carry a word's
// bounds over to a new spelling when an optional SDK query fails.
template <typename Current>
void MeasureSpan(id client, NSRange mark, NSUInteger position, RendererCommand &command,
                 const Current &current) {
  if (!mark.length || mark.length > 1024 || position >= mark.length) return;
  NSRect reference = [client firstRectForCharacterRange:NSMakeRange(mark.location + position, 1)
                                           actualRange:nullptr];
  if (!current() || NSIsEmptyRect(reference)) return;
  const NSUInteger end = NSMaxRange(mark);
  NSUInteger cursor = mark.location;
  NSRect total = NSZeroRect;
  for (int line = 0; cursor < end && line < 64; ++line) {
    NSRange actual = NSMakeRange(NSNotFound, 0);
    const NSRect part = [client firstRectForCharacterRange:NSMakeRange(cursor, end - cursor)
                                             actualRange:&actual];
    if (!current() || NSIsEmptyRect(part) || actual.location > cursor ||
        actual.length > end - actual.location || NSMaxRange(actual) <= cursor) return;
    total = cursor == mark.location ? part : NSUnionRect(total, part);
    cursor = NSMaxRange(actual);
  }
  if (cursor != end) return;
  const auto &anchor = command.preedit_rectangle();
  RendererCommand::Rectangle bounds;
  if (StoreBounds(total, anchor.left() - NSMinX(reference),
                  anchor.top() + NSMaxY(reference), &bounds)) {
    *command.mutable_conversion_status_preedit_bounds() = bounds;
  }
}

template <typename Current>
void MeasureCorrection(id client, NSRange mark, NSString *text, RendererCommand &command,
                       const Current &current) {
  const auto *segment = mozc::renderer::mac::ActiveLiveCorrection(command.output());
  if (!segment) return;
  NSString *word = [NSString stringWithUTF8String:segment->value().c_str()];
  if (!word.length || ![text hasSuffix:word]) return;
  const NSUInteger start = text.length - word.length;
  const NSRange tail = [word rangeOfComposedCharacterSequenceAtIndex:word.length - 1];
  RendererCommand::Rectangle box;
  @try {
    NSRange target = NSMakeRange(mark.location + start, word.length);
    NSRange actual = NSMakeRange(NSNotFound, 0);
    NSRect rect = [client firstRectForCharacterRange:target actualRange:&actual];
    if (!current()) return;
    if (actual.location == target.location && actual.length && actual.length < target.length) {
      target = NSMakeRange(target.location + tail.location, tail.length);
      actual = NSMakeRange(NSNotFound, 0);
      rect = [client firstRectForCharacterRange:target actualRange:&actual];
      if (!current()) return;
    }
    NSScreen *screen = NSScreen.screens.firstObject;
    if (screen && NSEqualRanges(target, actual) && StoreBounds(rect, 0, NSMaxY(screen.frame), &box)) {
      *command.mutable_correction_rectangle() = box;
      return;
    }
  } @catch (NSException *) {
    // The character-index API can still locate the word's last fragment.
  }
  bool ignored = false;
  if (current() && start + tail.location <= INT32_MAX &&
      MeasureLine(client, static_cast<int32_t>(start + tail.location), &box, std::nullopt, ignored)) {
    *command.mutable_correction_rectangle() = box;
  }
}

}  // namespace

@interface TitiqRendererBridge () <ControllerCallback>
- (BOOL)withdraw;
@end

@implementation TitiqRendererBridge {
  std::unique_ptr<mozc::renderer::RendererClient> renderer_;
  __weak id client_;
  __weak id<TitiqRendererSink> sink_;
  uint64_t revision_;
  std::optional<uint64_t> list_;
  std::optional<int32_t> readingLeft_;
  std::optional<CandidateWindow> rows_;
  BOOL visible_;
}

+ (void)setReceiver:(RendererReceiver *)value {
  receiver = value;
}

+ (void)activateSink:(id<TitiqRendererSink>)sink client:(id)client {
  if (activeSink == sink && activeClient == client) return;
  TitiqRendererBridge *old = presenter;
  presenter = nil;
  activeSink = sink;
  activeClient = client;
  [old withdraw];
}

+ (void)deactivateSink:(id<TitiqRendererSink>)sink client:(id)client {
  if (![self ownsClient:client sink:sink]) return;
  [self activateSink:nil client:nil];
}

+ (BOOL)ownsClient:(id)client sink:(id<TitiqRendererSink>)sink {
  return client && sink && client == activeClient && sink == activeSink;
}

+ (NSNumber *)modeForIdentifier:(id)value {
  if (![value isKindOfClass:NSString.class]) return nil;
  // A Roman request arrives as HALF_ASCII. The Core checks the mark to
  // decide whether this is a request for direct input.
  for (int32_t mode = mozc::commands::HIRAGANA; mode < mozc::commands::NUM_OF_COMPOSITIONS; ++mode) {
    if ([value isEqualToString:ModeIdentifier(mode)]) return @(mode);
  }
  return nil;
}

- (BOOL)current:(id)client {
  return presenter == self && client == client_ &&
         [TitiqRendererBridge ownsClient:client sink:sink_];
}

- (BOOL)bind:(id)client japaneseLayout:(BOOL)japaneseLayout {
  if (!activeSink || activeClient != client) return NO;
  presenter = self;
  client_ = client;
  sink_ = activeSink;
  // Tool results can arrive before any candidate window has been shown.
  receiver.currentController = self;
  if (japaneseLayout) {
    @try {
      [client overrideKeyboardWithKeyboardNamed:@"com.apple.keylayout.US"];
    } @catch (NSException *) {
      return NO;
    }
  }
  return [self current:client];
}

- (BOOL)selectMode:(int32_t)mode client:(id)client {
  NSString *identifier = ModeIdentifier(mode);
  if (!identifier || ![self current:client]) return NO;
  @try {
    [client selectInputMode:identifier];
    return [self current:client];
  } @catch (NSException *) {
    return NO;
  }
}

- (void)invalidateCandidateActions {
  rows_.reset();
  if (receiver.currentController == self) receiver.currentController = nil;
  // Keep the tool destination alive while rotating the candidate session UUID.
  if ([self current:client_]) receiver.currentController = self;
}

- (void)invalidateList {
  ++revision_;
  list_.reset();
  [self invalidateCandidateActions];
}

- (BOOL)withdraw {
  [self invalidateList];
  readingLeft_.reset();
  _vertical = NO;
  if (!visible_) return YES;
  RendererCommand hide;
  hide.set_type(RendererCommand::UPDATE);
  hide.set_visible(false);
  visible_ = NO;
  return renderer_ && renderer_->ExecCommand(hide);
}

- (void)deactivate:(id)client {
  if (client != client_) return;
  if (presenter == self) {
    presenter = nil;
    [self withdraw];
  }
  client_ = nil;
  sink_ = nil;
}

- (BOOL)hide:(uint64_t)list client:(id)client {
  if (![self current:client] || (list_ && *list_ != list)) return NO;
  return [self withdraw];
}

- (BOOL)show:(NSData *)data list:(uint64_t)list client:(id)client
      suppressWindow:(BOOL)suppressWindow {
  if (![self current:client]) return NO;
  if (!data || IsSecureEventInputEnabled()) return [self withdraw];
  // Only a redraw of the issued list can keep a pressed row or an in-flight
  // click. Even then, pending position queries belong to the old revision.
  const bool redraw = !suppressWindow && receiver.currentController == self &&
                      visible_ && renderer_ && list_ && *list_ == list && rows_ &&
                      rows_->has_category() && rows_->candidate_size() > 0 &&
                      !rows_->mac_input_session_id().empty();
  if (redraw) {
    ++revision_;
  } else {
    [self invalidateList];
  }
  if (!renderer_) {
    renderer_ = mozc::renderer::RendererClient::Create();
    if (!renderer_ || !renderer_->Activate()) {
      renderer_.reset();
      return NO;
    }
  }
  list_ = list;
  const uint64_t revision = revision_;
  // The host can report the previous cursor until the next run loop turn.
  // A successful return here means a display request was scheduled.
  __weak TitiqRendererBridge *weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    [weakSelf display:data revision:revision suppressWindow:suppressWindow];
  });
  return YES;
}

- (void)display:(NSData *)data revision:(uint64_t)revision suppressWindow:(BOOL)suppressWindow {
  id client = client_;
  const auto current = [&] {
    return revision == revision_ && [self current:client];
  };
  if (!current()) return;
  RendererCommand command;
  command.set_type(RendererCommand::UPDATE);
  command.set_visible(true);
  auto *app = command.mutable_application_info();
  app->set_process_id(getpid());
  app->set_thread_id(0);
  app->set_receiver_handle(0);
  Output &output = *command.mutable_output();
  if (IsSecureEventInputEnabled() || data.length > INT32_MAX ||
      !output.ParseFromArray(data.bytes, static_cast<int>(data.length))) {
    if (current()) [self withdraw];
    return;
  }
  if (!current()) return;
  if (suppressWindow) output.clear_candidate_window();
  const bool hasRows = output.has_candidate_window() && output.candidate_window().candidate_size() > 0;
  // An output can still draw the reading or correction without offering
  // any rows. Retire only the action identity, not this display revision.
  if (!hasRows && rows_) [self invalidateCandidateActions];
  const uint32_t position = output.candidate_window().position();
  const bool reading = output.live_conversion() || output.pre_live_conversion_reading();
  bool vertical = false;
  @try {
    if (position > INT32_MAX || !MeasureLine(client, position, command.mutable_preedit_rectangle(),
                                            reading ? readingLeft_ : std::nullopt, vertical)) {
      if (current()) [self withdraw];
      return;
    }
    if (!current()) return;
    if (reading) {
      RendererCommand::Rectangle ruby;
      if (position == 0) {
        *command.mutable_ruby_preedit_rectangle() = command.preedit_rectangle();
      } else if (MeasureLine(client, 0, &ruby, std::nullopt, vertical)) {
        *command.mutable_ruby_preedit_rectangle() = ruby;
      }
      if (!current()) return;
    }
    if (output.has_preedit()) {
      NSMutableString *text = [NSMutableString string];
      for (const auto &segment : output.preedit().segment()) {
        [text appendString:[NSString stringWithUTF8String:segment.value().c_str()]];
      }
      const NSRange mark = [client markedRange];
      if (!current()) return;
      if (mark.location == NSNotFound && mark.length == 0 && text.length) {
        [self withdraw];
        return;
      }
      if (mark.length == text.length && mark.location < NSNotFound - text.length) {
        @try {
          MeasureSpan(client, mark, position, command, current);
        } @catch (NSException *) {
          // Bounds are optional. The line rectangle remains valid.
        }
        if (!current()) return;
        MeasureCorrection(client, mark, text, command, current);
      }
    }
  } @catch (NSException *) {
    if (current()) [self withdraw];
    return;
  }
  if (!current()) return;
  if (IsSecureEventInputEnabled()) {
    [self withdraw];
    return;
  }
  app->mutable_composition_target()->set_vertical_writing(vertical);
  _vertical = vertical;
  if (reading) readingLeft_ = command.preedit_rectangle().left();
  else readingLeft_.reset();
  if (output.has_candidate_window()) {
    // A new list uses the rotated UUID. A redraw of the issued list keeps it.
    [receiver bindCandidateWindow:output.mutable_candidate_window()];
    if (hasRows) rows_ = output.candidate_window();
  }
  visible_ = YES;
  if (!renderer_->ExecCommand(command) && current()) [self withdraw];
}

- (NSString *)pinReading:(uint64_t)list {
  if (!list_ || *list_ != list || !rows_ || !rows_->has_pin_reading() ||
      ![self current:client_]) return nil;
  return [NSString stringWithUTF8String:rows_->pin_reading().c_str()];
}

- (void)sendCommand:(const SessionCommand &)command {
  id client = client_;
  if (![self current:client] || !rows_ || !list_ || !command.has_id() || !command.has_text()) return;
  TitiqRowAction action;
  switch (command.type()) {
    case SessionCommand::SELECT_CANDIDATE: action = TitiqRowActionSelect; break;
    case SessionCommand::HIGHLIGHT_CANDIDATE: action = TitiqRowActionHighlight; break;
    case SessionCommand::SUBMIT_CANDIDATE: action = TitiqRowActionSubmit; break;
    case SessionCommand::PIN_CANDIDATE: action = TitiqRowActionPin; break;
    case SessionCommand::UNPIN_CANDIDATE: action = TitiqRowActionUnpin; break;
    default: return;
  }
  // RendererReceiver verified and stripped the UUID. Only the local match
  // uses it. The driver forwards the list number and the visible row.
  SessionCommand click = command;
  click.set_mac_input_session_id(rows_->mac_input_session_id());
  if (action == TitiqRowActionHighlight) {
    if (!click.has_candidate_category() || click.candidate_category() != rows_->category()) return;
  } else if (!mozc::renderer::mac::MatchesCandidateClick(*rows_, click)) {
    return;
  }
  NSString *value = [[NSString alloc] initWithBytes:command.text().data()
                                            length:command.text().size()
                                          encoding:NSUTF8StringEncoding];
  if (!value) return;
  [sink_ receiveList:*list_ action:action category:static_cast<int32_t>(rows_->category())
           identifier:command.id() value:value client:client];
}

- (void)outputResult:(const Output &)result {
  id client = client_;
  if (![self current:client] || !result.has_result()) return;
  // Only forward a result. A tool cannot request another action or change
  // the input mode by attaching unrelated fields to its output.
  Output commit;
  *commit.mutable_result() = result.result();
  if (result.has_private_input()) commit.set_private_input(result.private_input());
  TitiqKeyReply *reply = [[TitiqKeyReply alloc] initWithOutput:commit sent:YES];
  if (reply && [self current:client]) [sink_ receiveToolResult:reply client:client];
}

@end
