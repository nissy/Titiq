// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include "base/system_util.h"
#include "config/config_handler.h"
#include "data_manager/oss/oss_data_manager.h"
#include "engine/engine.h"
#include "mac/lifecycle_trial/WireFacts.h"
#include "mac/swift_input_candidate/Controller.h"
#include "renderer/mac/CandidateView.h"
#include "renderer/renderer_style_handler.h"
#include "session/session_handler.h"

using mozc::commands::Command;
using mozc::commands::Input;
using mozc::commands::KeyEvent;
using mozc::commands::Output;

@interface TQStoryEditor : NSTextView <TQSwiftHostEvidence>
@property(nonatomic, readonly) NSUInteger initialWindowCommits;
@property(nonatomic, readonly) NSUInteger initialWindowMarkWrites;
@end
@implementation TQStoryEditor {
  uint64_t _storyRevision;
  NSUInteger _initialWindowCommits;
  NSUInteger _initialWindowMarkWrites;
}
- (NSUInteger)initialWindowCommits { return _initialWindowCommits; }
- (NSUInteger)initialWindowMarkWrites { return _initialWindowMarkWrites; }
- (void)insertText:(id)value replacementRange:(NSRange)replacement {
  ++_initialWindowCommits;
  [super insertText:value replacementRange:replacement];
}
- (BOOL)titiqProtected { return NO; }
- (NSTextInputContext*)inputContext { return nil; }
- (void)setMarkedText:(id)text selectionRange:(NSRange)range replacementRange:(NSRange)replacement {
  ++_initialWindowMarkWrites;
  if (range.location == NSNotFound) range = NSMakeRange([text length], 0);
  ++_storyRevision;
  [self setMarkedText:text selectedRange:range replacementRange:replacement];
}
- (NSNumber*)titiqRevision { return @(_storyRevision); }
- (void)didChangeText { ++_storyRevision; [super didChangeText]; }
- (void)setSelectedRange:(NSRange)range {
  if (!NSEqualRanges(range, [super selectedRange])) ++_storyRevision;
  [super setSelectedRange:range];
}
- (NSInteger)length { return self.textStorage.length; }
- (NSAttributedString*)attributedSubstringFromRange:(NSRange)range {
  if (range.location > self.textStorage.length ||
      range.length > self.textStorage.length - range.location) return nil;
  return [self.textStorage attributedSubstringFromRange:range];
}
@end

@interface TQStoryDrawing : NSObject <TQSwiftCandidateDisplay>
@property(nonatomic, readonly) uint64_t visibleTicket;
@property(nonatomic, readonly) NSUInteger paintedPixels;
@property(nonatomic, readonly) NSBitmapImageRep* pixels;
@property(nonatomic, readonly) NSWindow* window;
- (void)exposePresentationTo:(Command&)observed;
@end
@implementation TQStoryDrawing {
  CandidateView* _view;
  NSBitmapImageRep* _pixels;
  uint64_t _visibleTicket;
  NSUInteger _paintedPixels;
  NSWindow* _window;
  mozc::commands::CandidateWindow _shownWindow;
}
- (uint64_t)visibleTicket { return _visibleTicket; }
- (NSUInteger)paintedPixels { return _paintedPixels; }
- (NSWindow*)window { return _window; }
- (void)exposePresentationTo:(Command&)observed {
  observed.Clear();
  if (_visibleTicket && _pixels && !_view.hiddenOrHasHiddenAncestor) {
    *observed.mutable_output()->mutable_candidate_window() = _shownWindow;
  }
}
- (NSBitmapImageRep*)pixels { return _pixels; }
- (BOOL)drawWindow:(const mozc::commands::CandidateWindow&)window ticket:(uint64_t)ticket {
  if (!ticket) return NO;
  if (!_view) {
    _view = [[CandidateView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
    _view.hidden = YES;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1, 1)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:YES];
    [_window.contentView addSubview:_view];
  }
  mozc::renderer::RendererStyle style;
  mozc::renderer::RendererStyleHandler::GetDefaultRendererStyle(&style);
  [_view setCandidateWindow:&window style:style cornerRadius:4];
  const NSSize size = [_view updateLayout];
  if (size.width <= 0 || size.height <= 0 || size.width > 4096 || size.height > 4096) return NO;
  _view.frameSize = size;
  NSBitmapImageRep* bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr
      pixelsWide:std::ceil(size.width) pixelsHigh:std::ceil(size.height) bitsPerSample:8
      samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
      bytesPerRow:0 bitsPerPixel:0];
  NSGraphicsContext* graphics = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
  if (!graphics || !bitmap.bitmapData) return NO;
  const auto length = bitmap.bytesPerRow * bitmap.pixelsHigh;
  std::fill(bitmap.bitmapData, bitmap.bitmapData + length, 0);
  [NSGraphicsContext saveGraphicsState];
  NSGraphicsContext.currentContext = graphics;
  [_view drawRect:_view.bounds];
  [NSGraphicsContext restoreGraphicsState];
  NSUInteger painted = 0;
  for (NSInteger y = 0; y < bitmap.pixelsHigh; ++y) {
    for (NSInteger x = 0; x < bitmap.pixelsWide; ++x) {
      const auto pixel = bitmap.bitmapData + y * bitmap.bytesPerRow + x * 4;
      if (pixel[0] || pixel[1] || pixel[2] || pixel[3]) ++painted;
    }
  }
  if (painted) {
    _pixels = bitmap;
    _paintedPixels = painted;
    _visibleTicket = ticket;
    _shownWindow = window;
    _view.hidden = NO;
  }
  return painted != 0;
}
- (void)hideTicket:(uint64_t)ticket {
  if (ticket == _visibleTicket) {
    _visibleTicket = 0;
    _paintedPixels = 0;
    _pixels = nil;
    _shownWindow.Clear();
    _view.hidden = YES;
  }
}
@end

namespace {
std::string Str(NSString* value) {
  const char* bytes = [value UTF8String];
  return bytes ? bytes : "";
}

void Log(NSDictionary* row) {
  NSData* data = [NSJSONSerialization dataWithJSONObject:row options:NSJSONWritingSortedKeys error:nullptr];
  if (!data) std::exit(2);
  std::fwrite(data.bytes, 1, data.length, stdout);
  std::fputc('\n', stdout);
  std::fflush(stdout);
}

struct Observation {
  Command last;
  size_t edits = 0;
  size_t replies = 0;
  size_t opens = 0;
  uint64_t session = 0;
};

// One isolated real Session evaluation per bridge request. We do not
// substitute output or run a separate Swift state for the verifier.
class IsolatedConnection final : public mozc::mac_candidate::Connection {
 public:
  IsolatedConnection(std::unique_ptr<mozc::Engine> engine, Observation& seen)
      : handler_(std::move(engine)), seen_(seen) {}

  uint64_t Open() override {
    Input create;
    create.set_type(Input::CREATE_SESSION);
    create.mutable_capability()->set_text_deletion(mozc::commands::Capability::DELETE_PRECEDING_TEXT);
    Output output;
    if (!Evaluate(create, output) || !output.has_id() || !output.id()) return 0;
    const auto id = output.id();
    Input on;
    on.set_type(Input::SEND_COMMAND);
    on.set_id(id);
    on.mutable_command()->set_type(mozc::commands::SessionCommand::TURN_ON_IME);
    on.mutable_command()->set_composition_mode(mozc::commands::HIRAGANA);
    if (!Evaluate(on, output) || output.id() != id || !output.has_consumed() || !output.consumed() ||
        !output.status().has_activated() || !output.status().activated() ||
        !output.status().has_mode() || output.status().mode() != mozc::commands::HIRAGANA) return 0;
    seen_.session = id;
    ++seen_.opens;
    return id;
  }

  TQTrialDelivery Send(const Input& input, Output& output) override {
    if (!seen_.session || input.id() != seen_.session || input.type() != Input::SEND_KEY) {
      return TQTrialDeliveryNotSent;
    }
    ++seen_.edits;
    if (!Evaluate(input, output) || !output.has_id() || output.id() != seen_.session ||
        !output.has_consumed()) return TQTrialDeliveryUnknown;
    ++seen_.replies;
    *seen_.last.mutable_input() = input;
    *seen_.last.mutable_output() = output;
    return TQTrialDeliveryReply;
  }

  // This fixture sends the same transaction that SettingsBridge's client
  // sends. It is handled in this actual SessionHandler, never a macOS
  // settings window, injected getter, or installed endpoint.
  bool ApplyFirstWindowForTrial(bool choice) {
    const auto requestConfig = [&](mozc::config::Config* value) {
      Input get;
      get.set_type(Input::GET_CONFIG);
      Output reply;
      if (!Evaluate(get, reply) || !reply.has_config() || reply.has_result() || reply.has_preedit()) return false;
      *value = reply.config();
      return true;
    };
    const auto configFlags = [](const mozc::config::Config& cfg) -> NSDictionary* {
      return @{@"live_conversion":cfg.has_use_live_conversion() ? (id)@(cfg.use_live_conversion()) : NSNull.null,
                @"auto_conversion":cfg.has_use_auto_conversion() ? (id)@(cfg.use_auto_conversion()) : NSNull.null,
                @"direct_commit":cfg.has_use_direct_commit() ? (id)@(cfg.use_direct_commit()) : NSNull.null,
                @"zenz_correction":cfg.has_use_zenz_live_correction() ? (id)@(cfg.use_zenz_live_correction()) : NSNull.null,
                @"history_suggest":cfg.has_use_history_suggest() ? (id)@(cfg.use_history_suggest()) : NSNull.null,
                @"dictionary_suggest":cfg.has_use_dictionary_suggest() ? (id)@(cfg.use_dictionary_suggest()) : NSNull.null,
                @"realtime_conversion":cfg.has_use_realtime_conversion() ? (id)@(cfg.use_realtime_conversion()) : NSNull.null,
                @"msime":cfg.has_session_keymap() && cfg.session_keymap() == mozc::config::Config::MSIME ? @YES : @NO};
    };
    const auto expected = [&](const mozc::config::Config& cfg, bool selected) {
      return cfg.has_show_candidate_window_on_initial_conversion() &&
          cfg.show_candidate_window_on_initial_conversion() == selected &&
          [configFlags(cfg) isEqualToDictionary:@{@"live_conversion":@NO, @"auto_conversion":@NO,
            @"direct_commit":@NO, @"zenz_correction":@NO, @"history_suggest":@NO,
            @"dictionary_suggest":@NO, @"realtime_conversion":@NO, @"msime":@YES}];
    };
    mozc::config::Config before;
    if (!requestConfig(&before) || !expected(before, !choice)) {
      Log(@{@"phase":@"setting_apply", @"status":@"HOLD_OPPOSITE_EXPLICIT_SEED_UNAVAILABLE",
            @"requested":@(choice), @"macOS_settings_UI_verified":@NO, @"notification_verified":@NO});
      return false;
    }
    Input apply;
    apply.set_type(Input::COMPARE_AND_SET_CONFIG);
    *apply.mutable_expected_config() = before;
    *apply.mutable_config() = before;
    apply.mutable_config()->set_show_candidate_window_on_initial_conversion(choice);
    Output reply;
    const bool handled = Evaluate(apply, reply);
    const bool observedAck = handled && reply.has_config_update_result() &&
        reply.config_update_result() == Output::CONFIG_UPDATE_SUCCESS && reply.has_config() &&
        !reply.has_preedit() && !reply.has_result();
    const bool ack = observedAck && expected(reply.config(), choice);
    mozc::config::Config effective;
    const bool checkedGet = ack && requestConfig(&effective);
    const bool readBack = checkedGet && expected(effective, choice);
    Log(@{@"phase":@"setting_apply", @"status":readBack ? @"ACK_AND_EFFECTIVE_READBACK_ONLY" : @"HOLD_APPLY_UNVERIFIED",
          @"scope":@"isolated_SessionHandler_COMPARE_AND_SET_CONFIG",
          @"seed_present":@YES, @"seed":@(!choice), @"requested":@(choice),
          @"explicit_config_ack":@(ack), @"effective_readback":@(readBack),
          @"effective_present":@(readBack && effective.has_show_candidate_window_on_initial_conversion()),
          @"effective":checkedGet && effective.has_show_candidate_window_on_initial_conversion() ?
              (id)@(effective.show_candidate_window_on_initial_conversion()) : NSNull.null,
          @"before_flags":configFlags(before),
          @"ack_flags":observedAck ? (id)configFlags(reply.config()) : NSNull.null,
          @"effective_flags":checkedGet ? (id)configFlags(effective) : NSNull.null,
          @"macOS_settings_UI_verified":@NO, @"notification_verified":@NO});
    return readBack;
  }

 private:
  bool Evaluate(const Input& input, Output& output) {
    Command command;
    *command.mutable_input() = input;
    if (!handler_.EvalCommand(&command)) return false;
    output = command.output();
    return output.error_code() == Output::SESSION_SUCCESS;
  }

  mozc::SessionHandler handler_;
  Observation& seen_;
};

struct Result {
  bool success = true;
  size_t checks = 0;
  size_t keys = 0;
  size_t deliveries = 0;
  size_t renderKey = 0;
  bool initialWindowMetadataOnly = false;
  bool shown = false;
  bool active = false;
  bool became_key = false;
};

Result* g_result = nullptr;
TQStoryEditor* g_editor;
TQStoryDrawing* g_drawing;
NSWindow* g_host;
Command g_last;
NSMutableArray<NSDictionary*>* g_checks;
NSMutableArray<NSString*>* g_files;

NSArray<NSWindow*>* DrawnWindows() {
  return g_drawing.window ? @[g_host,g_drawing.window] : @[g_host];
}
void ObserveSafety() {
  g_result->active |= NSApp.isActive;
  g_result->became_key |= NSApp.keyWindow != nil;
  for (NSWindow* window in DrawnWindows()) g_result->shown |= window.isVisible;
}

// Synchronous captured endpoint/sink. No OS queue, wall-clock sleep or event posting.
void Settle() {}
void Describe(const std::string& label) {
  Log(@{@"checkpoint":String(label), @"host":g_editor.string,
        @"view_installed":@(g_drawing.window != nil), @"visible_ticket":@(g_drawing.visibleTicket)});
}

void Expect(bool pass, const std::string& expectation, const std::string& observed = "") {
  ++g_result->checks;
  g_result->success = g_result->success && pass;
  [g_checks addObject:@{@"what":String(expectation), @"ok":@(pass), @"detail":String(observed)}];
  Log(@{@"check":String(expectation), @"observed":String(observed), @"pass":@(pass)});
}

namespace look { NSString* const kCandidateView = @"CandidateView"; }

#include "mac/swift_input_candidate/LiveEditorChecks.inc"

bool Press(TQSwiftInputController* entry, TQStoryEditor* editor,
           Observation& seen, NSString* name, unsigned short code, NSString* chars) {
  NSEvent* event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0
      timestamp:0 windowNumber:0 context:nil characters:chars charactersIgnoringModifiers:chars
      isARepeat:NO keyCode:code];
  const auto old = seen.edits;
  const auto oldReply = seen.replies;
  const auto oldTicket = g_drawing.visibleTicket;
  seen.last.Clear();
  ++g_result->keys;
  const BOOL handled = [entry handleEvent:event client:editor];
  ++g_result->deliveries;
  if (g_drawing.visibleTicket && oldTicket != g_drawing.visibleTicket) g_result->renderKey = g_result->keys;
  if (!g_drawing.visibleTicket) g_result->renderKey = 0;
  [g_drawing exposePresentationTo:g_last];
  ObserveSafety();
  if (g_result->initialWindowMetadataOnly) {
    Log(@{@"entry":@"TQSwiftInputController.handleEvent", @"event_index":@(g_result->keys),
          @"synthetic_key_code":@(code), @"handled":@(handled), @"wire":@(seen.edits-old),
          @"wire_reply":@(seen.replies-oldReply), @"session":String(std::to_string(seen.session)), @"opens":@(seen.opens),
          @"ticket":@(g_drawing.visibleTicket), @"paint_pixels":@(g_drawing.paintedPixels)});
    return seen.session && handled && seen.edits == old+1 && seen.replies == oldReply+1;
  }
  const auto& output = seen.last.output();
  const auto& wire = output.candidate_window();
  NSString* rawFocus = @"";
  for (const auto& row : wire.candidate()) {
    if (wire.has_focused_index() && row.index() == wire.focused_index()) rawFocus = String(row.value());
  }
  NSDictionary* render = @{@"focus_source":@"renderer_publish_snapshot", @"list_source":@"original_view_shown",
      @"shown":@(ViewShown(look::kCandidateView)), @"rendered_focus":String(FocusedCandidate()),
      @"raw_session_focus":rawFocus, @"render_key_index":@(g_result->renderKey),
      @"ticket":@(g_drawing.visibleTicket), @"paint_pixels":@(g_drawing.paintedPixels)};
  Log(@{@"entry":@"TQSwiftInputController.handleEvent", @"render":render, @"key":name, @"key_code":@(code), @"handled":@(handled), @"wire":@(seen.edits-old),
        @"session":String(std::to_string(seen.session)), @"text":editor.string,
        @"focused":String(FocusedCandidate()), @"shown":@(ViewShown(look::kCandidateView)),
        @"painted_ticket":@(g_drawing.visibleTicket),
        @"painted_changed":@(oldTicket != g_drawing.visibleTicket), @"wire_reply":@(seen.replies-oldReply),
        @"raw_window":@(seen.replies == oldReply+1 && output.has_candidate_window()),
        @"raw_focused":@(seen.replies == oldReply+1 && output.candidate_window().has_focused_index()),
        @"raw_segments":@(seen.replies == oldReply+1 ? output.preedit().segment_size() : 0)});
  return seen.session && handled && seen.edits == old+1 && seen.replies == oldReply+1;
}

const std::map<char, int>& LetterKeys() {
  static const std::map<char, int> keys = {
      {'a', kVK_ANSI_A}, {'b', kVK_ANSI_B}, {'c', kVK_ANSI_C}, {'d', kVK_ANSI_D}, {'e', kVK_ANSI_E},
      {'f', kVK_ANSI_F}, {'g', kVK_ANSI_G}, {'h', kVK_ANSI_H}, {'i', kVK_ANSI_I}, {'j', kVK_ANSI_J},
      {'k', kVK_ANSI_K}, {'l', kVK_ANSI_L}, {'m', kVK_ANSI_M}, {'n', kVK_ANSI_N}, {'o', kVK_ANSI_O},
      {'p', kVK_ANSI_P}, {'q', kVK_ANSI_Q}, {'r', kVK_ANSI_R}, {'s', kVK_ANSI_S}, {'t', kVK_ANSI_T},
      {'u', kVK_ANSI_U}, {'v', kVK_ANSI_V}, {'w', kVK_ANSI_W}, {'x', kVK_ANSI_X}, {'y', kVK_ANSI_Y},
      {'z', kVK_ANSI_Z}};
  return keys;
}

bool Capture(NSString* name, NSString* directory) {
  if (![name isEqualToString:@"first_space"] && ![name isEqualToString:@"second_space"]) return false;
  const auto size = g_editor.bounds.size;
  NSBitmapImageRep* host = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr
      pixelsWide:size.width pixelsHigh:size.height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
      isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
  NSGraphicsContext* graphics = [NSGraphicsContext graphicsContextWithBitmapImageRep:host];
  if (!graphics) return false;
  [NSGraphicsContext saveGraphicsState];
  NSGraphicsContext.currentContext = graphics;
  [NSColor.textBackgroundColor setFill];
  NSRectFill(g_editor.bounds);
  [g_editor displayRectIgnoringOpacity:g_editor.bounds inContext:graphics];
  NSBitmapImageRep* candidate = g_drawing.pixels;
  if (candidate) [candidate drawInRect:NSMakeRect(8, 4, candidate.pixelsWide, candidate.pixelsHigh)];
  [NSGraphicsContext restoreGraphicsState];
  NSData* png = [host representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  NSString* basename = [name stringByAppendingString:@".png"];
  const BOOL captured = png && [png writeToFile:[directory stringByAppendingPathComponent:basename] atomically:YES];
  if (captured) [g_files addObject:basename];
  ObserveSafety();
  Log(@{@"capture":name, @"pass":@(captured), @"shown":@(ViewShown(look::kCandidateView))});
  return captured;
}

bool FirstWindowUncommittedField(const Output& output) {
  if (g_editor.titiqProtected || !g_editor.hasMarkedText ||
      g_editor.window != g_host || g_editor.superview != g_host.contentView ||
      output.has_result() || !output.has_preedit() || output.preedit().segment_size() != 1) return false;
  const NSRange mark = g_editor.markedRange;
  NSString* expected = String(output.preedit().segment(0).value());
  if (mark.location != 0 || !mark.length || mark.length != expected.length ||
      g_editor.length != static_cast<NSInteger>(mark.length) || g_editor.initialWindowCommits) return false;
  NSAttributedString* actual = [g_editor attributedSubstringFromRange:mark];
  return actual.length == mark.length && [expected compare:actual.string options:NSLiteralSearch] == NSOrderedSame;
}

bool FirstWindowEdge(Observation& seen, bool shouldShow, int expectedIndex, uint64_t previousTicket) {
  const auto& output = seen.last.output();
  const auto& raw = output.candidate_window();
  const bool rawWindow = output.has_candidate_window();
  const bool rawFocus = rawWindow && raw.has_focused_index();
  NSString* focused = nil;
  NSUInteger rawFocusMatches = 0;
  if (rawFocus) {
    for (const auto& row : raw.candidate()) {
      if (row.index() != raw.focused_index()) continue;
      focused = String(row.value());
      ++rawFocusMatches;
    }
  }
  const bool indexExpected = rawFocus && raw.focused_index() == expectedIndex &&
      rawFocusMatches == 1 && focused.length;
  const bool actualCandidateTextMatchesMark = indexExpected && output.preedit().segment_size() == 1 &&
      [focused isEqualToString:String(output.preedit().segment(0).value())];
  const auto& displayed = g_last.output().candidate_window();
  const bool sameCurrentView = g_editor.window == g_host && g_editor.superview == g_host.contentView;
  // The painted packet is independent of a raw Session candidate response.
  const bool painted = g_drawing.visibleTicket && g_drawing.visibleTicket != previousTicket &&
      ViewShown(look::kCandidateView) && g_drawing.paintedPixels &&
      g_result->renderKey == g_result->keys && sameCurrentView;
  const bool displayedSame = painted && g_last.output().has_candidate_window() &&
      displayed.has_focused_index() && rawFocus && displayed.focused_index() == raw.focused_index() &&
      displayed.SerializeAsString() == raw.SerializeAsString();
  const bool uncommitted = FirstWindowUncommittedField(output);
  const bool explicitConversion = output.preedit().segment_size() == 1 && !output.live_conversion() &&
      output.preedit().segment(0).annotation() == mozc::commands::Preedit::Segment::HIGHLIGHT;
  const bool noView = !g_drawing.visibleTicket && !g_drawing.paintedPixels &&
      !ViewShown(look::kCandidateView) && !g_last.output().has_candidate_window();
  Log(@{@"phase":@"initial_conversion_edge", @"key_index":@(g_result->keys),
        @"session":String(std::to_string(seen.session)), @"raw_list":@(rawWindow),
        @"raw_conversion_category":@(rawWindow && raw.has_category() && raw.category() == mozc::commands::CONVERSION),
        @"raw_focus":rawFocus ? (id)@(raw.focused_index()) : NSNull.null,
        @"raw_rows":@(raw.candidate_size()), @"focus_matches_own_mark":@(actualCandidateTextMatchesMark),
        @"raw_explicit_conversion_highlight":@(explicitConversion),
        @"uncommitted_in_original_field":@(uncommitted), @"commit_insertions":@(g_editor.initialWindowCommits),
        @"engine_result":@(output.has_result()), @"same_current_fixture_view":@(sameCurrentView),
        @"painted_ticket":@(g_drawing.visibleTicket), @"painted_pixels":@(g_drawing.paintedPixels),
        @"fresh_own_view_paint":@(painted), @"displayed_packet_matches_current_reply":@(displayedSame),
        @"render_key_index":@(g_result->renderKey), @"no_view":@(noView)});
  return uncommitted && explicitConversion && sameCurrentView &&
      (shouldShow ? raw.has_category() && raw.category() == mozc::commands::CONVERSION &&
                         actualCandidateTextMatchesMark && displayedSame
                   : !rawWindow && noView);
}

int InitialWindowSettingTrial(TQSwiftInputController* entry, IsolatedConnection& connection,
                              Observation& seen, NSString* outputDirectory, bool choice) {
  const auto unsafe = [] {
    ObserveSafety();
    return !NSApp || NSApp.activationPolicy != NSApplicationActivationPolicyProhibited ||
        g_result->active || g_result->became_key || g_result->shown;
  };
  const auto finish = [&](int code, NSString* reason) {
    bool visible = unsafe();
    [entry deactivateServer:g_editor];
    visible |= unsafe();
    if (visible) {
      if (g_host.isVisible) [g_host orderOut:nil];
      if (g_drawing.window.isVisible) [g_drawing.window orderOut:nil];
      [[NSFileManager defaultManager] createDirectoryAtPath:
          [outputDirectory stringByAppendingPathComponent:@".safety-stop"]
          withIntermediateDirectories:NO attributes:nil error:nullptr];
    }
    Log(@{@"phase":@"initial_window_end", @"status":visible ? @"SAFETY_STOP" :
          code == 0 ? @"OFFSCREEN_SETTING_APPLY_ONLY" : code == 1 ? @"FAIL_OFFSCREEN" : @"HOLD_OFFSCREEN",
          @"reason":visible ? @"nonactivation_unverified" : reason,
          @"requested":@(choice), @"native_IME_verified":@NO, @"macOS_settings_UI_verified":@NO,
          @"notification_verified":@NO, @"legacy_full_case_pass":@NO});
    return visible ? 4 : code;
  };
  const auto snapshot = [&]() -> NSDictionary* {
    return @{@"session":String(std::to_string(seen.session)), @"opens":@(seen.opens),
              @"wire_keys":@(seen.edits), @"wire_replies":@(seen.replies),
              @"host_insertions":@(g_editor.initialWindowCommits), @"host_mark_calls":@(g_editor.initialWindowMarkWrites),
              @"field_length":@(g_editor.length), @"has_mark":@(g_editor.hasMarkedText),
              @"selection_is_empty_at_start":@(NSEqualRanges(g_editor.selectedRange, NSMakeRange(0, 0))),
              @"same_fixture_field":@(!g_editor.titiqProtected && g_editor.window == g_host &&
                                        g_editor.superview == g_host.contentView),
              @"view_ticket":@(g_drawing.visibleTicket), @"view_pixels":@(g_drawing.paintedPixels)};
  };
  const auto isolateEmpty = [&](NSDictionary* state) {
    return seen.session && seen.opens == 1 && !seen.edits && !seen.replies &&
        !g_editor.initialWindowCommits && !g_editor.initialWindowMarkWrites &&
        !g_editor.length && !g_editor.hasMarkedText && !g_drawing.visibleTicket && !g_drawing.paintedPixels &&
        [state[@"same_fixture_field"] boolValue] && [state[@"selection_is_empty_at_start"] boolValue];
  };
  const auto session = seen.session;
  const auto revision = g_editor.titiqRevision;
  if (unsafe()) return finish(4, @"unsafe");
  // The snapshots are independent of the transaction ACK/readback. In this
  // fixture length zero identifies the empty field without copying its text.
  NSDictionary* beforeApply = snapshot();
  if (!isolateEmpty(beforeApply) || !revision) return finish(2, @"setting_empty_session_precondition_unproven");
  const bool applied = connection.ApplyFirstWindowForTrial(choice);
  if (unsafe()) return finish(4, @"unsafe");
  NSDictionary* afterApply = snapshot();
  const bool revisionUnchanged = [revision isEqualToNumber:g_editor.titiqRevision];
  Log(@{@"phase":@"setting_apply_context", @"requested":@(choice), @"before":beforeApply,
        @"after":afterApply, @"revision_unchanged":@(revisionUnchanged)});
  if (!isolateEmpty(afterApply) || ![beforeApply isEqualToDictionary:afterApply] || !revisionUnchanged) {
    return finish(1, @"setting_changed_editor_or_session_before_input");
  }
  if (!applied) return finish(2, @"settings_apply_not_proven");
  for (char letter : std::string_view("aiueo")) {
    auto it = LetterKeys().find(letter);
    if (it == LetterKeys().end()) return finish(2, @"legacy_key_missing");
    NSString* ch = [NSString stringWithFormat:@"%c", letter];
    if (!Press(entry, g_editor, seen, ch, it->second, ch)) return finish(1, @"legacy_reading_key_rejected");
    if (unsafe()) return finish(4, @"unsafe");
    if (seen.session != session || seen.opens != 1 || g_editor.initialWindowCommits) {
      return finish(1, @"changed_session_or_initially_committed");
    }
  }
  if (!FirstWindowUncommittedField(seen.last.output()) || g_drawing.visibleTicket ||
      seen.last.output().has_candidate_window() || seen.last.output().live_conversion() ||
      seen.last.output().preedit().segment(0).annotation() != mozc::commands::Preedit::Segment::UNDERLINE ||
      ![String(seen.last.output().preedit().segment(0).value()) isEqualToString:@"あいうえお"]) {
    return finish(2, @"legacy_plain_reading_precondition_not_joined");
  }
  if (!Press(entry, g_editor, seen, @"Space", kVK_Space, @" ")) {
    return finish(1, @"first_physical_space_not_delivered");
  }
  if (unsafe()) return finish(4, @"unsafe");
  // The old Mock made the first conversion a single real segment. Do not
  // treat a dictionary producing another shape as equivalent to that case.
  if (seen.last.output().preedit().segment_size() > 1 && !seen.last.output().has_result() &&
      !g_editor.initialWindowCommits && seen.session == session && seen.opens == 1) {
    return finish(2, @"genuine_dictionary_did_not_make_legacy_single_segment");
  }
  if (seen.session != session || seen.opens != 1 || !seen.last.output().consumed() ||
      !FirstWindowEdge(seen, choice, 0, 0)) return finish(1, @"first_conversion_contract_mismatch");

  if (!choice) return finish(0, @"OFF_initial_reply_has_no_window_and_did_not_commit");
  if (seen.last.output().candidate_window().candidate_size() < 2) {
    return finish(2, @"genuine_dictionary_lacks_visible_second_row");
  }
  const auto firstTicket = g_drawing.visibleTicket;
  if (!Press(entry, g_editor, seen, @"Space", kVK_Space, @" ")) {
    return finish(1, @"second_physical_space_not_delivered");
  }
  if (unsafe()) return finish(4, @"unsafe");
  if (seen.session != session || seen.opens != 1 || !seen.last.output().consumed() ||
      !FirstWindowEdge(seen, true, 1, firstTicket)) return finish(1, @"second_conversion_contract_mismatch");
  return finish(0, @"ON_first_row_stayed_focused_then_second_space_advanced_without_commit");
}

int Run(NSDictionary* scenario, NSString* captureDir, std::optional<bool> firstWindow = std::nullopt) {
  const bool initialSetting = firstWindow.has_value();
  const auto cfg = initialSetting ? @{@"live_conversion":@NO, @"suggest":@NO} : scenario[@"config"];
  if (!initialSetting && (![cfg isKindOfClass:NSDictionary.class] ||
      ![cfg isEqualToDictionary:@{@"live_conversion":@NO, @"suggest":@NO}] ||
      ![scenario[@"steps"] isKindOfClass:NSArray.class] || scenario[@"known_issue"] ||
      scenario[@"user_words"] || scenario[@"script"] || scenario[@"variants"])) return 2;
  mozc::config::Config config;
  mozc::config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion([cfg[@"live_conversion"] boolValue]);
  config.set_use_zenz_live_correction(false);
  config.set_use_spelling_correction(true);
  config.set_learn_typing_corrections(true);
  const bool suggest = [cfg[@"suggest"] boolValue];
  config.set_use_history_suggest(suggest);
  config.set_use_dictionary_suggest(suggest);
  config.set_use_realtime_conversion(suggest);
  // The legacy LiveEditor supplies this raw proto directly to Session, while
  // isolated SessionHandler reads a normalized copy from ConfigHandler.
  // Carry the effective legacy accessor value across that boundary without
  // changing the product default or the original fixture.
  if (initialSetting) {
    // Seed the opposite explicit value in the isolated profile. Only the
    // separate real compare-and-set can produce the tested setting.
    config.set_session_keymap(mozc::config::Config::MSIME);
    config.set_use_auto_conversion(false);
    config.set_use_direct_commit(false);
    config.set_show_candidate_window_on_initial_conversion(!*firstWindow);
    if (!mozc::config::ConfigHandler::SetConfig(config)) return 2;
  } else {
    const bool hasLegacyInitialWindow = config.has_show_candidate_window_on_initial_conversion();
    const bool legacyInitialWindow = config.show_candidate_window_on_initial_conversion();
    config.set_show_candidate_window_on_initial_conversion(legacyInitialWindow);
    mozc::config::ConfigHandler::SetConfig(config);
    const auto effective = mozc::config::ConfigHandler::GetCopiedConfig();
    Log(@{@"phase":@"isolated_config", @"accessor":@"show_candidate_window_on_initial_conversion",
          @"legacy_presence":@(hasLegacyInitialWindow), @"legacy_value":@(legacyInitialWindow),
          @"normalized_presence":@(effective.has_show_candidate_window_on_initial_conversion()),
          @"normalized_value":@(effective.show_candidate_window_on_initial_conversion())});
    if (!effective.has_show_candidate_window_on_initial_conversion() ||
        effective.show_candidate_window_on_initial_conversion() != legacyInitialWindow) return 2;
  }
  auto engine = mozc::Engine::CreateEngine(std::make_unique<const mozc::oss::OssDataManager>());
  if (!engine.ok()) return 2;

  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
  Result result;
  result.initialWindowMetadataOnly = initialSetting;
  g_result = &result;
  Observation seen;
  g_editor = [[TQStoryEditor alloc] initWithFrame:NSMakeRect(0, 0, 660, 260)];
  g_editor.richText = NO;
  g_editor.font = [NSFont fontWithName:@"HiraginoSans-W3" size:20];
  g_editor.automaticSpellingCorrectionEnabled = NO;
  g_editor.continuousSpellCheckingEnabled = NO;
  g_host = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 660, 260)
      styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:YES];
  [g_host.contentView addSubview:g_editor];
  g_drawing = [TQStoryDrawing new];
  g_checks = [NSMutableArray array];
  g_files = [NSMutableArray array];
  ObserveSafety();
  if (initialSetting) Log(@{@"phase":@"initial_window_fixture", @"source_release":@"1c4a350f674c69c24507f8bfa02efb18592bdbdf",
      @"source_on":@"InitialConversionCanOpenCandidateWindowWithoutMovingCandidate",
      @"source_off":@"InitialConversionOptionCanBeDisabled", @"requested":@(*firstWindow),
      @"scope":@"isolated_product_common_input", @"old_mock_used":@NO, @"live":@NO});
  else Log(@{@"fixture":@"space_with_live_conversion_off", @"controller":@"TQSwiftInputController",
        @"focus_source":@"published candidate packet", @"list_source":@"detached visible view tree",
        @"connection":@"isolated SessionHandler", @"os_posting":@NO,
        @"fixture_sha":String(kUnchangedFixtureSHA), @"case_sha":String(kUnchangedCaseSHA),
        @"matcher_sha":String(kUnchangedMatcherBodySHA)});
  auto endpoint = std::make_unique<IsolatedConnection>(std::move(engine).value(), seen);
  IsolatedConnection* testSettings = endpoint.get();
  TQSwiftInputController* entry = [TQSwiftInputController
      isolatedControllerWithClient:g_editor endpoint:std::move(endpoint) display:g_drawing];
  if (!entry || entry.class != TQSwiftInputController.class) return 2;
  [entry activateServer:g_editor];
  if (!seen.session) return 2;
  if (initialSetting) return InitialWindowSettingTrial(entry, *testSettings, seen, captureDir, *firstWindow);

  for (NSDictionary* step in scenario[@"steps"]) {
    if (step[@"type"] && step.count == 1) {
      for (char c : Str(step[@"type"])) {
        const auto it = LetterKeys().find(c);
        if (it == LetterKeys().end()) return 2;
        NSString* chars = [NSString stringWithFormat:@"%c", c];
        if (!Press(entry, g_editor, seen, chars, it->second, chars)) result.success = false;
      }
    } else if (NSString* desc = step[@"key"]; desc && step.count == 1) {
      BOOL ok = NO;
      if ([desc isEqualToString:@"Space"]) ok = Press(entry, g_editor, seen, desc, kVK_Space, @" ");
      else if ([desc isEqualToString:@"Down"]) ok = Press(entry, g_editor, seen, desc, kVK_DownArrow, @"\uf701");
      else return 2;
      if (!ok) result.success = false;
    } else if (step[@"check"] && step.count <= 2) {
      RunChecks(step[@"check"], step[@"label"] ? Str(step[@"label"]) : "check");
    } else if (step[@"capture"] && step.count == 1) {
      Expect(Capture(step[@"capture"],captureDir), "capture " + Str(step[@"capture"]) + ".png");
    } else {
      return 2;
    }
  }
  ObserveSafety();
  Expect(result.keys == result.deliveries, "every posted key reached the editor",
      std::to_string(result.deliveries) + "/" + std::to_string(result.keys));
  Expect(!result.became_key, "no window took the keyboard", "");
  Expect(!result.shown, "no window showed on the person's screens", "");
  Expect(!result.active, "the editor never became the active app", result.active ? "1 times" : "0 times");
  [entry deactivateServer:g_editor];
  const bool unsafe = result.became_key || result.shown || result.active;
  NSString* status = result.success ? @"PASS" : @"FAIL";
  NSData* report = [NSJSONSerialization dataWithJSONObject:@{
      @"name":@"space_with_live_conversion_off", @"status":status, @"reason":unsafe ? @"window safety stop" : @"",
      @"safety_stop":@(unsafe), @"keys_sent":@(result.keys), @"keys_delivered":@(result.deliveries),
      @"checks":g_checks, @"pngs":g_files} options:NSJSONWritingSortedKeys error:nullptr];
  if (!report || ![report writeToFile:[captureDir stringByAppendingPathComponent:@"result.json"] atomically:YES]) return 2;
  Log(@{@"done":@(result.success), @"checks":@(result.checks), @"keys":@(result.keys),
       @"controller":NSStringFromClass(entry.class), @"session":String(std::to_string(seen.session))});
  return result.success ? 0 : 1;
}
}  // namespace

int main(int argc, char** argv) {
  @autoreleasepool {
    if (argc != 3) return 2;
    const std::string_view name = argv[2];
    const bool firstWindowOn = name == "initial-window.live_off.on";
    const bool firstWindowOff = name == "initial-window.live_off.off";
    if (!firstWindowOn && !firstWindowOff && name != "space_with_live_conversion_off") return 2;
    const char* profile = getenv("TITIQ_TRIAL_PROFILE");
    if (!profile || !std::filesystem::is_directory(profile) || !std::filesystem::is_empty(profile)) return 2;
    mozc::SystemUtil::SetUserProfileDirectory(profile);
    NSString* out = [NSString stringWithUTF8String:argv[1]];
    if (!out || !std::filesystem::is_directory(argv[1]) || !std::filesystem::is_empty(argv[1])) return 2;
    if (firstWindowOn || firstWindowOff) return Run(nil, out, firstWindowOn);
    NSData* raw = [NSData dataWithBytes:kUnchangedScenario length:sizeof(kUnchangedScenario)-1];
    NSDictionary* scenario = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nullptr];
    if (![scenario isKindOfClass:NSDictionary.class] ||
        ![scenario[@"name"] isEqualToString:@"space_with_live_conversion_off"]) return 2;
    return Run(scenario,out);
  }
}
