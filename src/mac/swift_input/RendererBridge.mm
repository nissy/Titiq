// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/BridgeTypes.h"

#import <InputMethodKit/InputMethodKit.h>
#include <unistd.h>

#include <cmath>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>

#import "mac/renderer_receiver.h"
#include "mac/swift_input/RendererLayout.h"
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
std::optional<titiq::LineMeasure> MeasureLine(id client, int32_t position,
                                              std::optional<int32_t> left) {
  NSRect line = NSZeroRect;
  NSDictionary *attributes = [client attributesForCharacterIndex:position lineHeightRectangle:&line];
  NSValue *baseline = attributes[@"IMKBaseline"];
  NSPoint point;
  if (baseline) {
    point = baseline.pointValue;
  } else {
    NSScreen *screen = NSScreen.screens.firstObject;
    if (!screen || NSIsEmptyRect(line)) return std::nullopt;
    point = NSMakePoint(NSMinX(line), NSMaxY(screen.frame) - NSMinY(line));
  }
  const double x = left ? *left : point.x;
  const double y = point.y;
  const double width = NSWidth(line), height = NSHeight(line);
  if (!(width >= 0 && height >= 0 && x >= INT32_MIN && x + width <= INT32_MAX &&
        y <= INT32_MAX && y - height >= INT32_MIN)) return std::nullopt;
  titiq::LineMeasure measure;
  measure.box.set_left(x);
  measure.box.set_right(x + width);
  measure.box.set_top(y - height);
  measure.box.set_bottom(y);
  // YES for horizontal layout and NO for vertical layout. Absent means the
  // application did not say, and the renderer infers it from the shape.
  NSNumber *orientation = attributes[IMKTextOrientationName];
  if ([orientation isKindOfClass:NSNumber.class]) measure.vertical = !orientation.boolValue;
  return measure;
}

std::optional<uint64_t> EditNumber(NSNumber *edit) {
  if (!edit) return std::nullopt;
  return edit.unsignedLongLongValue;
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
std::optional<titiq::Rectangle> MeasureSpan(id client, NSRange mark, NSUInteger position,
                                            const titiq::Rectangle &anchor, const Current &current) {
  if (!mark.length || mark.length > 1024 || position >= mark.length) return std::nullopt;
  NSRect reference = [client firstRectForCharacterRange:NSMakeRange(mark.location + position, 1)
                                           actualRange:nullptr];
  if (!current() || NSIsEmptyRect(reference)) return std::nullopt;
  const NSUInteger end = NSMaxRange(mark);
  NSUInteger cursor = mark.location;
  NSRect total = NSZeroRect;
  for (int line = 0; cursor < end && line < 64; ++line) {
    NSRange actual = NSMakeRange(NSNotFound, 0);
    const NSRect part = [client firstRectForCharacterRange:NSMakeRange(cursor, end - cursor)
                                             actualRange:&actual];
    if (!current() || NSIsEmptyRect(part) || actual.location > cursor ||
        actual.length > end - actual.location || NSMaxRange(actual) <= cursor) return std::nullopt;
    total = cursor == mark.location ? part : NSUnionRect(total, part);
    cursor = NSMaxRange(actual);
  }
  if (cursor != end) return std::nullopt;
  RendererCommand::Rectangle bounds;
  if (!StoreBounds(total, anchor.left() - NSMinX(reference), anchor.top() + NSMaxY(reference),
                   &bounds)) return std::nullopt;
  return bounds;
}

template <typename Current>
std::optional<titiq::Rectangle> MeasureCorrection(id client, NSRange mark, NSUInteger held,
                                                  NSString *text, const Output &output,
                                                  const Current &current) {
  const auto *segment = mozc::renderer::mac::ActiveLiveCorrection(output);
  if (!segment) return std::nullopt;
  NSString *word = [NSString stringWithUTF8String:segment->value().c_str()];
  if (!word.length || ![text hasSuffix:word]) return std::nullopt;
  const NSUInteger start = text.length - word.length;
  const NSRange tail = [word rangeOfComposedCharacterSequenceAtIndex:word.length - 1];
  RendererCommand::Rectangle box;
  @try {
    NSRange target = NSMakeRange(mark.location + start, word.length);
    NSRange actual = NSMakeRange(NSNotFound, 0);
    NSRect rect = [client firstRectForCharacterRange:target actualRange:&actual];
    if (!current()) return std::nullopt;
    if (actual.location == target.location && actual.length && actual.length < target.length) {
      target = NSMakeRange(target.location + tail.location, tail.length);
      actual = NSMakeRange(NSNotFound, 0);
      rect = [client firstRectForCharacterRange:target actualRange:&actual];
      if (!current()) return std::nullopt;
    }
    NSScreen *screen = NSScreen.screens.firstObject;
    if (screen && NSEqualRanges(target, actual) && StoreBounds(rect, 0, NSMaxY(screen.frame), &box)) {
      return box;
    }
  } @catch (NSException *) {
    // The character-index API can still locate the word's last fragment.
  }
  // A character index counts from the start of the whole mark.
  if (!current() || held + start + tail.location > INT32_MAX) return std::nullopt;
  const auto line =
      MeasureLine(client, static_cast<int32_t>(held + start + tail.location), std::nullopt);
  if (!line) return std::nullopt;
  return line->box;
}

// A candidate position in UTF-16 units of the preedit, or the count itself
// when there is no preedit to convert it with.
uint64_t PreeditOffset(NSString *text, uint32_t points) {
  if (!text) return points;
  std::u16string units(text.length, u'\0');
  [text getCharacters:reinterpret_cast<unichar *>(units.data()) range:NSMakeRange(0, text.length)];
  return titiq::UTF16Offset(units, points);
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
  titiq::LayoutMemory layout_;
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
  [old forget];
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

- (void)invalidateList {
  ++revision_;
  list_.reset();
  rows_.reset();
  if (receiver.currentController == self) receiver.currentController = nil;
  // Keep the tool destination alive while rotating the candidate session UUID.
  if ([self current:client_]) receiver.currentController = self;
}

- (BOOL)withdraw {
  [self invalidateList];
  titiq::Withdraw(layout_);
  if (!visible_) return YES;
  RendererCommand hide;
  hide.set_type(RendererCommand::UPDATE);
  hide.set_visible(false);
  visible_ = NO;
  return renderer_ && renderer_->ExecCommand(hide);
}

// The field is left or another field takes over. Nothing measured in it
// applies to the next one.
- (void)forget {
  [self withdraw];
  layout_ = titiq::LayoutMemory();
}

- (void)deactivate:(id)client {
  if (client != client_) return;
  if (presenter == self) {
    presenter = nil;
    [self forget];
  }
  client_ = nil;
  sink_ = nil;
}

- (BOOL)verticalForEdit:(NSNumber *)edit {
  return titiq::IsVertical(layout_, EditNumber(edit));
}

- (BOOL)hide:(uint64_t)list edit:(NSNumber *)edit client:(id)client {
  if (![self current:client] || (list_ && *list_ != list)) return NO;
  titiq::FollowEdit(layout_, EditNumber(edit));
  return [self withdraw];
}

- (BOOL)show:(NSData *)data list:(uint64_t)list edit:(NSNumber *)edit held:(uint32_t)held
      client:(id)client suppressWindow:(BOOL)suppressWindow {
  if (![self current:client]) return NO;
  titiq::FollowEdit(layout_, EditNumber(edit), held);
  if (!data || IsSecureEventInputEnabled()) return [self withdraw];
  [self invalidateList];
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
    [weakSelf display:data revision:revision held:held suppressWindow:suppressWindow];
  });
  return YES;
}

- (void)display:(NSData *)data revision:(uint64_t)revision held:(uint32_t)held
    suppressWindow:(BOOL)suppressWindow {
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
    [self withdraw];
    return;
  }
  if (suppressWindow) output.clear_candidate_window();
  NSString *text = nil;
  if (output.has_preedit()) {
    NSMutableString *joined = [NSMutableString string];
    for (const auto &segment : output.preedit().segment()) {
      NSString *value = [NSString stringWithUTF8String:segment.value().c_str()];
      if (!value) {
        [self withdraw];
        return;
      }
      [joined appendString:value];
    }
    text = joined;
  }
  // The converter counts the position in code points; the client counts
  // UTF-16 units of the whole mark, held prefix included (#211).
  const uint64_t position =
      uint64_t{held} + PreeditOffset(text, output.candidate_window().position());
  const bool reading = output.live_conversion() || output.pre_live_conversion_reading();
  titiq::LayoutMeasures measures;
  // Each query may throw while the application relays out its text. A line
  // it cannot give now leaves a shown window at its last line (#260), but
  // nothing skips the check that the mark still exists.
  @try {
    if (position <= INT32_MAX) {
      measures.line = MeasureLine(client, static_cast<int32_t>(position),
                                  reading ? layout_.readingLeft : std::nullopt);
    }
  } @catch (NSException *) {
    measures.line.reset();
  }
  if (!current()) return;
  // Only a line measured now anchors the ruby, the word and the correction.
  if (measures.line && reading) {
    @try {
      measures.ruby = position == held ? measures.line
                                       : MeasureLine(client, static_cast<int32_t>(held), std::nullopt);
    } @catch (NSException *) {
      measures.ruby.reset();
    }
    if (!current()) return;
  }
  if (text) {
    NSRange mark;
    @try {
      mark = [client markedRange];
    } @catch (NSException *) {
      // The mark cannot be confirmed. Never show an old list over it.
      if (current()) [self withdraw];
      return;
    }
    if (!current()) return;
    if (mark.location == NSNotFound && mark.length == 0 && text.length) {
      [self withdraw];
      return;
    }
    // The preedit is the part of the mark after the held prefix.
    if (measures.line && mark.length >= held && mark.length - held == text.length &&
        mark.location < NSNotFound - mark.length && position >= held) {
      const NSRange preedit = NSMakeRange(mark.location + held, text.length);
      @try {
        measures.span = MeasureSpan(client, preedit, position - held, measures.line->box, current);
      } @catch (NSException *) {
        // Bounds are optional. The line rectangle remains valid.
      }
      if (!current()) return;
      @try {
        measures.correction = MeasureCorrection(client, preedit, held, text, output, current);
      } @catch (NSException *) {
        // The correction is optional too.
      }
    }
  }
  if (!current()) return;
  if (IsSecureEventInputEnabled()) {
    [self withdraw];
    return;
  }
  if (!titiq::ComposeLayout(measures, reading, command, layout_)) {
    [self withdraw];
    return;
  }
  if (output.has_candidate_window()) {
    // Each new list rotates the receiver's session UUID, including for a
    // redraw with identical labels after a field switch.
    [receiver bindCandidateWindow:output.mutable_candidate_window()];
    rows_ = output.candidate_window();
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
