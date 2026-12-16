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

// Receiver-side evidence for the last old prefix key only; no inputs or replies are supplied here.
struct TQStoryPrefixReadback {
  NSUInteger originalWrites = 0;
  NSUInteger beforeWrite = 0;
  NSUInteger afterWrite = 0;
  bool writeReturned = false;
  uint64_t revision = 0;
  NSUInteger revisionReadsAtReturn = 0;
  NSRange requested = NSMakeRange(NSNotFound, 0);
  NSRange actual = NSMakeRange(NSNotFound, 0);
  NSAttributedString* text = nil;
};

@interface TQStoryEditor : NSTextView <TQSwiftHostEvidence>
@property(nonatomic, readonly) NSUInteger initialWindowCommits;
@property(nonatomic, readonly) NSUInteger initialWindowMarkWrites;
@property(nonatomic, readonly) NSRange lastMarkReplacement;
@property(nonatomic, readonly) NSUInteger exactSubstringReads;
@property(nonatomic, readonly) NSUInteger ordinarySubstringReads;
@property(nonatomic, readonly) NSUInteger revisionReads;
- (void)tracePrefixReadback:(TQStoryPrefixReadback*)trace;
@end
@implementation TQStoryEditor {
  uint64_t _storyRevision;
  NSUInteger _initialWindowCommits;
  NSUInteger _initialWindowMarkWrites;
  NSRange _lastMarkReplacement;
  NSUInteger _exactSubstringReads;
  NSUInteger _ordinarySubstringReads;
  NSUInteger _revisionReads;
  TQStoryPrefixReadback* _prefixReadback;
}
- (NSUInteger)initialWindowCommits { return _initialWindowCommits; }
- (NSUInteger)initialWindowMarkWrites { return _initialWindowMarkWrites; }
- (NSRange)lastMarkReplacement { return _lastMarkReplacement; }
- (NSUInteger)exactSubstringReads { return _exactSubstringReads; }
- (NSUInteger)ordinarySubstringReads { return _ordinarySubstringReads; }
- (NSUInteger)revisionReads { return _revisionReads; }
- (void)tracePrefixReadback:(TQStoryPrefixReadback*)trace { _prefixReadback = trace; }
- (NSAttributedString*)attributedSubstringForProposedRange:(NSRange)range actualRange:(NSRangePointer)actual {
  ++_exactSubstringReads;
  const auto trace = _prefixReadback;
  const auto revision = _storyRevision;
  const auto writes = _initialWindowMarkWrites;
  const bool afterWrite = trace && trace->writeReturned && writes == trace->originalWrites+1;
  NSAttributedString* value = [super attributedSubstringForProposedRange:range actualRange:actual];
  if (trace && trace == _prefixReadback && writes == _initialWindowMarkWrites && revision == _storyRevision) {
    if (writes == trace->originalWrites) ++trace->beforeWrite;
    if (afterWrite) {
      ++trace->afterWrite;
      if (trace->afterWrite == 1) {
        trace->revision = revision;
        trace->revisionReadsAtReturn = _revisionReads;
        trace->requested = range;
        if (actual) trace->actual = *actual;
        trace->text = [value copy];
      }
    }
  }
  return value;
}
- (void)insertText:(id)value replacementRange:(NSRange)replacement {
  ++_initialWindowCommits;
  [super insertText:value replacementRange:replacement];
}
- (BOOL)titiqProtected { return NO; }
- (NSTextInputContext*)inputContext { return nil; }
- (void)setMarkedText:(id)text selectionRange:(NSRange)range replacementRange:(NSRange)replacement {
  ++_initialWindowMarkWrites;
  _lastMarkReplacement = replacement;
  if (range.location == NSNotFound) range = NSMakeRange([text length], 0);
  ++_storyRevision;
  [self setMarkedText:text selectedRange:range replacementRange:replacement];
  if (_prefixReadback) _prefixReadback->writeReturned = true;
}
- (NSNumber*)titiqRevision { ++_revisionReads; return @(_storyRevision); }
- (void)didChangeText { ++_storyRevision; [super didChangeText]; }
- (void)setSelectedRange:(NSRange)range {
  if (!NSEqualRanges(range, [super selectedRange])) ++_storyRevision;
  [super setSelectedRange:range];
}
- (NSInteger)length { return self.textStorage.length; }
- (NSAttributedString*)attributedSubstringFromRange:(NSRange)range {
  ++_ordinarySubstringReads;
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
  size_t selectionRequests = 0;
  size_t selectionMatchedSession = 0;
  size_t selectionReplies = 0;
  size_t selectionReflected = 0;
  size_t selectionTailShapeStops = 0;
  size_t endpointCalls = 0;
};

enum class SelectionReply { kStart, kReading, kRestore };

// Wire shape only: Swift still validates the exact current mark and the
// operation's expected return text before offering any AppKit write.
bool IsSelectionReply(const Output& out, SelectionReply kind) {
  const auto& status = out.status();
  const auto& preedit = out.preedit();
  if (!out.IsInitialized() || out.error_code() != Output::SESSION_SUCCESS || !out.unknown_fields().empty() ||
      !out.has_consumed() || !out.consumed() ||
      (out.has_mode() && out.mode() != mozc::commands::HIRAGANA) ||
      !status.unknown_fields().empty() ||
      (status.has_activated() && !status.activated()) ||
      (status.has_mode() && status.mode() != mozc::commands::HIRAGANA) ||
      status.undo_available() || out.has_deletion_range() || out.has_callback() ||
      out.has_candidate_window() || out.has_all_candidate_words() || out.has_incognito_candidate_words() ||
      out.removed_candidate_words_for_debug().ByteSizeLong() != 0 ||
      out.has_key() || out.has_url() || out.has_launch_tool_mode() || out.has_config() || out.has_server_version() ||
      out.has_config_update_result() || out.has_engine_reload_response() ||
      out.has_dictionary_cost_lookup_result() || out.has_command_sequence_resume_generation() ||
      out.replay_key_after_commit() || out.private_input() || out.live_conversion() ||
      out.live_conversion_pending() || out.pre_live_conversion_reading() || out.zenz_live_correction_pending() ||
      out.zenz_preceding_text_request_length() != 0 || out.has_zenz_live_correction_debug()) return false;
  if (kind == SelectionReply::kRestore) {
    const auto& result = out.result();
    return !out.has_preedit() && out.has_result() && result.type() == mozc::commands::Result::STRING &&
        result.unknown_fields().empty() && result.tokens_size() == 0 && !result.has_undo_id() &&
        result.cursor_offset() == 0 && !result.value().empty() && String(result.value()) &&
        (!result.has_key() || String(result.key()));
  }
  if (!out.has_preedit() || out.has_result() || preedit.segment_size() == 0 ||
      !preedit.has_cursor() || !preedit.unknown_fields().empty() ||
      preedit.has_highlighted_position() || preedit.is_toggleable()) return false;
  size_t scalars = 0;
  for (const auto& segment : preedit.segment()) {
    const auto& bytes = segment.value();
    if (!segment.unknown_fields().empty() || !segment.has_annotation() ||
        segment.annotation() != mozc::commands::Preedit::Segment::UNDERLINE ||
        !segment.has_value_length() || bytes.empty() || !String(bytes) ||
        (kind == SelectionReply::kStart && segment.is_pending_roman()) ||
        segment.has_corrected_reading() || segment.has_reading_correction_type() ||
        (segment.has_key() && !String(segment.key()))) return false;
    const auto count = std::count_if(bytes.begin(), bytes.end(),
        [](unsigned char byte) { return (byte & 0xc0) != 0x80; });
    if (static_cast<size_t>(count) != segment.value_length()) return false;
    scalars += count;
  }
  return preedit.cursor() <= scalars;
}

// One isolated real Session evaluation per bridge request. We do not
// substitute output or run a separate Swift state for the verifier.
class IsolatedConnection final : public mozc::mac_candidate::Connection,
                                 private mozc::mac_candidate::FixtureSelectionStart {
 public:
  IsolatedConnection(std::unique_ptr<mozc::Engine> engine, Observation& seen, bool selectionFixture)
      : handler_(std::move(engine)), seen_(seen), selection_fixture_(selectionFixture) {}

  mozc::mac_candidate::FixtureSelectionStart* SelectionFixture() override {
    return selection_fixture_ ? this : nullptr;
  }

  uint64_t Open() override {
    ++seen_.endpointCalls;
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
    ++seen_.endpointCalls;
    if (!seen_.session || input.id() != seen_.session || input.type() != Input::SEND_KEY) {
      return TQTrialDeliveryNotSent;
    }
    ++seen_.edits;
    if (!Evaluate(input, output) || !output.has_id() || output.id() != seen_.session) {
      return TQTrialDeliveryUnknown;
    }
    if (selection_fixture_) {
      const auto shape = input.key().special_key() == KeyEvent::ESCAPE ?
          SelectionReply::kRestore : SelectionReply::kReading;
      if (!IsSelectionReply(output, shape)) {
        ++seen_.selectionTailShapeStops;
        output.Clear();
        return TQTrialDeliveryUnknown;
      }
    }
    if (!output.has_consumed()) return TQTrialDeliveryUnknown;
    ++seen_.replies;
    *seen_.last.mutable_input() = input;
    *seen_.last.mutable_output() = output;
    return TQTrialDeliveryReply;
  }

  TQTrialDelivery Start(uint64_t id, std::string_view selection, Output& out) override {
    ++seen_.endpointCalls;
    out.Clear();
    if (!selection_fixture_ || !id || id != seen_.session || selection.empty()) return TQTrialDeliveryNotSent;
    Input input;
    input.set_id(id);
    input.set_type(Input::SEND_COMMAND);
    auto* command = input.mutable_command();
    command->set_type(mozc::commands::SessionCommand::CONVERT_REVERSE);
    command->set_text(selection.data(), selection.size());
    command->set_defer_reconversion(true);
    ++seen_.edits;
    ++seen_.selectionRequests;
    const bool matched = Evaluate(input, out) && out.has_id() && out.id() == id;
    if (matched) ++seen_.selectionMatchedSession;
    if (!matched || !IsSelectionReply(out, SelectionReply::kStart)) {
      out.Clear();
      return TQTrialDeliveryUnknown;
    }
    ++seen_.replies;
    ++seen_.selectionReplies;
    *seen_.last.mutable_input() = input;
    *seen_.last.mutable_output() = out;
    return TQTrialDeliveryReply;
  }

  void RecordReflection() override { ++seen_.selectionReflected; }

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
  const bool selection_fixture_;
};

struct Result {
  bool success = true;
  size_t checks = 0;
  size_t keys = 0;
  size_t deliveries = 0;
  size_t renderKey = 0;
  bool metadataOnly = false;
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
  if (g_result->metadataOnly) {
    Log(@{@"checkpoint":String(label)});
    return;
  }
  Log(@{@"checkpoint":String(label), @"host":g_editor.string,
        @"view_installed":@(g_drawing.window != nil), @"visible_ticket":@(g_drawing.visibleTicket)});
}

void Expect(bool pass, const std::string& expectation, const std::string& observed = "") {
  ++g_result->checks;
  g_result->success = g_result->success && pass;
  if (g_result->metadataOnly) {
    Log(@{@"check_index":@(g_result->checks), @"pass":@(pass)});
    return;
  }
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
  if (g_result->metadataOnly) {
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

constexpr char kReconversionCaseSHA[] = "395994aa7f5b2b8b89bf45ac2d9748bcd13d5ea0f03c536478e4fd7e57e78118";
constexpr char kReconversionCase[] = R"TQ_RECONV({
    "name": "reconversion_edit_live_off",
    "description": "With live conversion off, editing a selection and typing after Escape both keep kana until conversion is requested.",
    "config": {"live_conversion": false, "suggest": false, "zenz": false},
    "steps": [
      {"insert": "前たべる後"},
      {"key": "Left"},
      {"select": 3},
      {"key": "Kana", "repeat": 2},
      {"check": {"text": "前たべる後", "marked": "たべる", "list": false}, "label": "the original kana"},
      {"key": "Backspace"},
      {"check": {"text": "前たべ後", "marked": "たべ", "list": false}, "label": "delete the final kana"},
      {"type": "ta"},
      {"check": {"text": "前たべた後", "marked": "たべた", "list": false}, "label": "append a different ending"},
      {"key": "Escape"},
      {"check": {"text": "前たべる後", "marked": "", "list": false}, "label": "discard the edits and restore the original"},
      {"type": "yamada"},
      {"check": {"text": "前たべるやまだ後", "marked": "やまだ"}, "label": "ordinary typing still shows kana"}
    ]
  })TQ_RECONV";

// Facts read from the native, detached fixture host, not from the pending Swift edit.
struct ObservedReconversionMark {
  NSRange range;
  NSRange caret;
  uint64_t revision;
  NSString* document;
  NSAttributedString* markedText;
};

std::optional<ObservedReconversionMark> ReadReconversionMark(TQStoryEditor* editor) {
  @try {
    if (editor.titiqProtected || !editor.hasMarkedText) return std::nullopt;
    const auto revision = editor.titiqRevision;
    const auto range = editor.markedRange;
    const auto caret = editor.selectedRange;
    NSString* document = [editor.string copy];
    if (!revision || !document || range.location == NSNotFound || range.length == 0 ||
        range.location > document.length || range.length > document.length - range.location) {
      return std::nullopt;
    }
    NSRange actual = NSMakeRange(NSNotFound, 0);
    NSAttributedString* mark = [editor attributedSubstringForProposedRange:range actualRange:&actual];
    if (!mark || !NSEqualRanges(actual, range) || mark.length != range.length ||
        [mark.string compare:[document substringWithRange:range] options:NSLiteralSearch] != NSOrderedSame ||
        editor.titiqProtected || !editor.hasMarkedText || ![revision isEqualToNumber:editor.titiqRevision] ||
        !NSEqualRanges(range, editor.markedRange) || !NSEqualRanges(caret, editor.selectedRange)) {
      return std::nullopt;
    }
    return ObservedReconversionMark{range, caret, revision.unsignedLongLongValue, document, [mark copy]};
  } @catch (NSException* exception) {
    return std::nullopt;
  }
}

bool SameReconversionMark(const ObservedReconversionMark& a, const ObservedReconversionMark& b) {
  return NSEqualRanges(a.range, b.range) &&
      [a.document compare:b.document options:NSLiteralSearch] == NSOrderedSame &&
      [a.markedText isEqualToAttributedString:b.markedText];
}

int RunReconversionEdit(NSDictionary* stepsCase, TQSwiftInputController* entry,
                        Observation& seen, NSString* destination, bool staleEscape) {
  constexpr size_t kOldChecks = 14;
  const auto session = seen.session;
  NSUInteger seedInserts = 0;
  // Unrecognized raw shape is HOLD only if the same host did not change.
  bool unchangedTailShapeStop = false;
  auto safe = [] {
    ObserveSafety();
    return NSApp && NSApp.activationPolicy == NSApplicationActivationPolicyProhibited &&
        !g_result->active && !g_result->shown && !g_result->became_key;
  };
  auto finish = [&](int code, NSString* reason) {
    bool unsafe = !safe();
    [entry deactivateServer:g_editor];
    unsafe |= !safe();
    if (unsafe) {
      if (g_host.isVisible) [g_host orderOut:nil];
      if (g_drawing.window.isVisible) [g_drawing.window orderOut:nil];
      [[NSFileManager defaultManager] createDirectoryAtPath:
          [destination stringByAppendingPathComponent:@".safety-stop"]
          withIntermediateDirectories:NO attributes:nil error:nullptr];
    }
    Log(@{@"phase":@"reconversion_end", @"status":unsafe ? @"SAFETY_STOP" :
          code == 0 ? (staleEscape ? @"OFFSCREEN_CHANGED_REVISION_REJECTS_ESCAPE" :
                                     @"OFFSCREEN_RECONVERSION_ONLY") :
          code == 1 ? @"FAIL_OFFSCREEN" : @"HOLD_OFFSCREEN",
          @"reason":unsafe ? @"nonactivation_unverified" : reason,
          @"checks":@(g_result->checks), @"keys":@(g_result->keys), @"native_ime_verified":@NO});
    return unsafe ? 4 : code;
  };

  // This old fixture uses two queued Kana strokes, not a wall-clock wait.
  // The one unmarked Left stroke belongs to AppKit if Swift delegates it;
  // it sets up the original selection, not segment-arrow navigation.
  // A value is set only after the real Swift SDK entry returned. The separate
  // verdict checks the counters around that call, not later fixture reads.
  std::optional<bool> staleEscapeNoEffects;
  bool staleEscapeObservedMetadata = false;
  bool staleEscapeHandled = false;
  NSNumber* editedRevision = nil;
  auto key = [&](unsigned short code, NSString* chars, bool checkStaleEscape = false) {
    NSEvent* event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:0 timestamp:(++g_result->keys)*0.01 windowNumber:0 context:nil
        characters:chars charactersIgnoringModifiers:chars isARepeat:NO keyCode:code];
    if (!event || !safe()) return false;
    const auto old = seen.edits, oldReply = seen.replies;
    const auto oldStart = seen.selectionRequests, oldStartReply = seen.selectionReplies;
    const auto oldMatch = seen.selectionMatchedSession, oldReflection = seen.selectionReflected;
    const auto oldShapeStops = seen.selectionTailShapeStops;
    const auto oldMarks = g_editor.initialWindowMarkWrites, oldInserts = g_editor.initialWindowCommits;
    const auto oldRevision = g_editor.titiqRevision;
    unchangedTailShapeStop = false;
    seen.last.Clear();
    const bool lastPrefixKey = staleEscape && g_result->keys == 6 && code == kVK_ANSI_A;
    const auto oldCalls = checkStaleEscape ? seen.endpointCalls : 0;
    const auto oldExact = checkStaleEscape ? g_editor.exactSubstringReads : 0;
    const auto oldOrdinary = checkStaleEscape ? g_editor.ordinarySubstringReads : 0;
    const auto oldRevisionReads = checkStaleEscape ? g_editor.revisionReads : 0;
    const auto oldMark = lastPrefixKey ? g_editor.markedRange : NSMakeRange(NSNotFound, 0);
    const auto oldLength = lastPrefixKey ? g_editor.length : 0;
    TQStoryPrefixReadback readback;
    BOOL handled;
    if (lastPrefixKey) {
      readback.originalWrites = oldMarks;
      [g_editor tracePrefixReadback:&readback];
      @try {
        handled = [entry handleEvent:event client:g_editor];
      } @finally {
        [g_editor tracePrefixReadback:nullptr];
      }
    } else {
      handled = [entry handleEvent:event client:g_editor];
    }
    if (checkStaleEscape) {
      const auto calls = seen.endpointCalls - oldCalls;
      const auto exact = g_editor.exactSubstringReads - oldExact;
      const auto ordinary = g_editor.ordinarySubstringReads - oldOrdinary;
      const auto revisionReads = g_editor.revisionReads - oldRevisionReads;
      staleEscapeObservedMetadata = revisionReads >= 2;
      staleEscapeHandled = handled;
      const auto marks = g_editor.initialWindowMarkWrites - oldMarks;
      const auto inserts = g_editor.initialWindowCommits - oldInserts;
      const bool sameSession = seen.session == session && seen.opens == 1;
      staleEscapeNoEffects = sameSession && !calls && !exact && !ordinary &&
          seen.edits == old && seen.replies == oldReply && !marks && !inserts;
      Log(@{@"phase":@"changed_revision_escape_entry", @"handled":@(handled), @"same_session":@(sameSession),
            @"endpoint_calls":@(calls), @"exact_body_reads":@(exact), @"ordinary_body_reads":@(ordinary),
            @"revision_reads":@(revisionReads),
            @"sent":@(seen.edits-old), @"reply":@(seen.replies-oldReply),
            @"mark_writes":@(marks), @"insert_writes":@(inserts)});
    } else if (lastPrefixKey) {
      // Forwarded native readback after the actual mark writer returned.
      // Require a further bridge metadata read; taking our own revision
      // snapshot below must not fill in a missing post-write observation.
      const bool rechecked = readback.afterWrite == 1 &&
          g_editor.revisionReads - readback.revisionReadsAtReturn >= 2;
      NSString* expected = nil;
      if (handled && seen.session == session && seen.opens == 1 && seen.edits == old+1 && seen.replies == oldReply+1 &&
          seen.last.output().has_preedit()) {
        std::string reading;
        for (const auto& segment : seen.last.output().preedit().segment()) reading += segment.value();
        expected = String(reading);
      }
      const auto revision = g_editor.titiqRevision;
      const auto mark = g_editor.markedRange;
      const bool observed = rechecked && readback.beforeWrite >= 2 && expected.length > 0 && readback.text &&
          [readback.text.string compare:expected options:NSLiteralSearch] == NSOrderedSame &&
          readback.revision == revision.unsignedLongLongValue && ![oldRevision isEqualToNumber:revision] &&
          !g_editor.titiqProtected && g_editor.hasMarkedText && oldMark.location != NSNotFound &&
          oldLength >= 0 && oldMark.length <= static_cast<NSUInteger>(oldLength) &&
          g_editor.length >= 0 && static_cast<NSUInteger>(g_editor.length) ==
              static_cast<NSUInteger>(oldLength) - oldMark.length + expected.length &&
          NSEqualRanges(mark, NSMakeRange(oldMark.location, expected.length)) &&
          NSEqualRanges(mark, readback.requested) && NSEqualRanges(mark, readback.actual) &&
          NSEqualRanges(g_editor.selectedRange, NSMakeRange(NSMaxRange(mark), 0)) &&
          g_editor.initialWindowMarkWrites == oldMarks+1 && g_editor.initialWindowCommits == oldInserts;
      if (observed) editedRevision = revision;
      Log(@{@"phase":@"changed_revision_prefix_readback", @"before_write_exact":@(readback.beforeWrite),
            @"after_write_exact":@(readback.afterWrite), @"metadata_rechecked":@(rechecked),
            @"matched_real_reply_and_mark":@(observed)});
    }
    if (!safe()) return false;
    const bool delegated = code == kVK_LeftArrow && !handled;
    if (delegated) [g_editor keyDown:event];
    if (!safe()) return false;
    [g_drawing exposePresentationTo:g_last];
    Log(@{@"phase":@"reconversion_key", @"code":@(code), @"handled":@(handled),
          @"appkit_caret_setup":@(delegated), @"sent":@(seen.edits-old), @"reply":@(seen.replies-oldReply),
          @"selection_sent":@(seen.selectionRequests-oldStart),
          @"selection_reply":@(seen.selectionReplies-oldStartReply),
          @"selection_matched_session":@(seen.selectionMatchedSession-oldMatch),
          @"selection_swift_reflected":@(seen.selectionReflected-oldReflection),
          @"tail_shape_stops":@(seen.selectionTailShapeStops-oldShapeStops),
          @"mark_writes":@(g_editor.initialWindowMarkWrites-oldMarks),
          @"insert_writes":@(g_editor.initialWindowCommits-oldInserts),
          @"session":String(std::to_string(seen.session)), @"opens":@(seen.opens),
          @"mark_location":@(g_editor.markedRange.location), @"mark_length":@(g_editor.markedRange.length),
          @"selection_location":@(g_editor.selectedRange.location), @"selection_length":@(g_editor.selectedRange.length),
          @"ime_commit_calls":@(g_editor.initialWindowCommits-seedInserts),
          @"raw_list":@(seen.replies == oldReply+1 && seen.last.output().has_candidate_window()),
          @"rendered_list":@(ViewShown(look::kCandidateView))});
    if (!safe() || !session || seen.session != session || seen.opens != 1) return false;
    if (checkStaleEscape) return true;  // Scored separately from the old successful restoration.
    unchangedTailShapeStop = handled && seen.selectionTailShapeStops == oldShapeStops+1 &&
        seen.edits == old+1 && seen.replies == oldReply &&
        g_editor.initialWindowMarkWrites == oldMarks && g_editor.initialWindowCommits == oldInserts &&
        [oldRevision isEqualToNumber:g_editor.titiqRevision];
    if (code == kVK_LeftArrow) return delegated && seen.edits == old && seen.replies == oldReply;
    // The old contract is about the resulting mark, not how many requests a
    // Kana tap itself emits. Observe both taps, then evaluate the first mark
    // checkpoint without forcing a mark or a response through this driver.
    if (code == kVK_JIS_Kana) return true;
    return handled && seen.edits == old+1 && seen.replies == oldReply+1;
  };

  // Use the old fixture through its non-original edited mark, then make one
  // real AppKit caret round trip. Do not restore a mark that the host erased.
  const auto checkChangedRevisionEscape = [&] {
    if (!safe() || g_result->keys != 6 || g_result->checks != 9 || !g_result->success ||
        seen.selectionReflected != 1 || seen.session != session || seen.opens != 1) {
      return finish(2, @"changed_revision_prefix_unverified");
    }
    const auto before = ReadReconversionMark(g_editor);
    if (!before || !editedRevision || before->revision != editedRevision.unsignedLongLongValue ||
        before->range.length < 2 ||
        !NSEqualRanges(before->caret, NSMakeRange(NSMaxRange(before->range), 0))) {
      return finish(2, @"changed_revision_initial_mark_unverified");
    }
    const auto calls = seen.endpointCalls;
    const auto writes = g_editor.initialWindowMarkWrites;
    const auto inserts = g_editor.initialWindowCommits;
    const auto moveAndObserve = [&](NSRange target) -> std::optional<ObservedReconversionMark> {
      @try {
        if (!safe() || g_editor.titiqProtected) return std::nullopt;
        g_editor.selectedRange = target;
        if (!safe()) return std::nullopt;
        const auto observed = ReadReconversionMark(g_editor);
        if (!safe() || !observed || !NSEqualRanges(observed->caret, target) ||
            !SameReconversionMark(*before, *observed) || seen.session != session || seen.opens != 1 ||
            seen.endpointCalls != calls || g_editor.initialWindowMarkWrites != writes ||
            g_editor.initialWindowCommits != inserts) return std::nullopt;
        return observed;
      } @catch (NSException* exception) {
        return std::nullopt;
      }
    };
    const auto away = moveAndObserve(NSMakeRange(before->range.location + 1, 0));
    if (!away || away->revision <= before->revision) return finish(2, @"changed_revision_caret_away_unverified");
    const auto back = moveAndObserve(before->caret);
    if (!back || back->revision <= away->revision) return finish(2, @"changed_revision_caret_return_unverified");
    Log(@{@"phase":@"changed_revision_precondition", @"same_document_and_mark":@YES,
          @"caret_round_trip":@YES, @"revision_before":@(before->revision),
          @"revision_away":@(away->revision), @"revision_return":@(back->revision)});

    const bool delivered = key(kVK_Escape, @"\x1b", true);
    if (!staleEscapeNoEffects.has_value()) return finish(2, @"changed_revision_escape_not_delivered");
    if (!delivered || !*staleEscapeNoEffects || !g_editor.hasMarkedText || g_editor.titiqProtected ||
        !NSEqualRanges(g_editor.markedRange, back->range) || !NSEqualRanges(g_editor.selectedRange, back->caret) ||
        ![g_editor.titiqRevision isEqualToNumber:@(back->revision)] ||
        [g_editor.string compare:back->document options:NSLiteralSearch] != NSOrderedSame) {
      return finish(1, @"changed_revision_escape_had_effect");
    }
    // On this pinned controller, an already retired or busy edit cannot
    // enter the selected-Escape metadata probe. A blind swallow is not proof.
    if (!staleEscapeObservedMetadata) return finish(2, @"changed_revision_escape_metadata_unverified");
    if (!staleEscapeHandled) return finish(1, @"changed_revision_escape_delegated");
    const auto after = ReadReconversionMark(g_editor);
    if (!after) return finish(2, @"changed_revision_after_unverified");
    if (!SameReconversionMark(*back, *after) || !NSEqualRanges(back->caret, after->caret) ||
        back->revision != after->revision) return finish(1, @"changed_revision_document_changed");
    return finish(0, @"stale_escape_blocked_before_body");
  };

  if (!safe() || !session || seen.opens != 1 || g_editor.length || g_editor.hasMarkedText) {
    return finish(2, @"empty_same_host_precondition");
  }
  for (NSDictionary* step in stepsCase[@"steps"]) {
    if (NSString* text = step[@"insert"]; text && step.count == 1) {
      [g_editor insertText:text replacementRange:g_editor.selectedRange];
      seedInserts = g_editor.initialWindowCommits;
      if (seedInserts != 1 || ![g_editor.string isEqualToString:text] || g_editor.hasMarkedText) {
        return finish(2, @"old_document_setup_unavailable");
      }
    } else if (NSNumber* length = step[@"select"]; length && step.count == 1) {
      // Same fixture operation as legacy LiveEditor: select N UTF-16 units
      // immediately before the *observed* caret, not a hard-coded location.
      const NSUInteger caret = g_editor.selectedRange.location;
      const NSUInteger size = length.unsignedIntegerValue;
      if (caret == NSNotFound || caret < size || g_editor.hasMarkedText) {
        return finish(2, @"old_selection_setup_unavailable");
      }
      g_editor.selectedRange = NSMakeRange(caret-size, size);
      if (!NSEqualRanges(g_editor.selectedRange, NSMakeRange(1, 3)) ||
          ![[g_editor.string substringWithRange:g_editor.selectedRange] isEqualToString:@"たべる"]) {
        return finish(2, @"old_selection_setup_unavailable");
      }
    } else if (NSString* name = step[@"key"]; name) {
      BOOL ok = NO;
      if ([name isEqualToString:@"Left"] && step.count == 1) ok = key(kVK_LeftArrow, @"\uf702");
      else if ([name isEqualToString:@"Kana"] && step.count == 2 && [step[@"repeat"] isEqual:@2]) {
        ok = key(kVK_JIS_Kana, @" ") && seen.selectionRequests == 0 && seen.selectionReplies == 0 &&
             !seen.edits && !seen.replies && !seen.selectionReflected &&
             !g_editor.initialWindowMarkWrites && g_editor.initialWindowCommits == seedInserts &&
             key(kVK_JIS_Kana, @" ");
      } else if ([name isEqualToString:@"Backspace"] && step.count == 1) ok = key(kVK_Delete, @"\x7f");
      else if ([name isEqualToString:@"Escape"] && step.count == 1) {
        if (staleEscape) return checkChangedRevisionEscape();
        ok = key(kVK_Escape, @"\x1b");
      } else return finish(2, @"unexpected_old_key");
      if (!ok) {
        if (unchangedTailShapeStop) return finish(2, @"selection_tail_shape_unverified");
        return finish([name isEqualToString:@"Left"] ? 2 : 1, @"old_key_not_delivered");
      }
    } else if (NSString* text = step[@"type"]; text && step.count == 1) {
      for (char letter : Str(text)) {
        const auto it = LetterKeys().find(letter);
        if (it == LetterKeys().end()) return finish(2, @"old_keyboard_mapping_unavailable");
        if (!key(it->second, [NSString stringWithFormat:@"%c", letter])) {
          return unchangedTailShapeStop ? finish(2, @"selection_tail_shape_unverified") :
                                          finish(1, @"old_reading_key_not_delivered");
        }
      }
    } else if (NSDictionary* checks = step[@"check"]; checks && step.count == 2) {
      if (!safe()) return finish(1, @"unsafe");
      const NSRange mark = g_editor.markedRange;
      const NSUInteger extent = g_editor.string.length;
      if (mark.location == NSNotFound ? mark.length != 0 :
          mark.location > extent || mark.length > extent - mark.location) {
        return finish(1, @"invalid_observed_mark");
      }
      const auto label = Str(step[@"label"]);
      NSMutableDictionary* remaining = [checks mutableCopy];
      const auto text = Str(g_editor.string);
      const auto expected = Str(checks[@"text"]);
      remaining[@"text"] = nil;
      Expect(text == expected, label + ": text is " + expected, text); // Old text predicate.
      RunChecks(remaining, label); // Original marked/visible-list predicates.
      if (!g_result->success) {
        // A precondition never joined the current Swift path: no request and
        // no mutation on either Kana, with the original selection intact.
        // Preserve the failed old mark predicate rather than injecting it.
        const bool originalSelection = g_result->keys == 3 && !g_editor.hasMarkedText &&
            !g_editor.initialWindowMarkWrites && g_editor.initialWindowCommits == seedInserts &&
            NSEqualRanges(g_editor.selectedRange, NSMakeRange(1, 3)) &&
            [g_editor.string isEqualToString:@"前たべる後"];
        if (originalSelection && !seen.edits && !seen.replies) {
          return finish(2, @"selection_reconversion_entry_not_reached");
        }
        if (originalSelection && seen.edits == 1 && seen.selectionRequests == 1 &&
            seen.selectionMatchedSession == 1 && !seen.replies && !seen.selectionReplies &&
            !seen.selectionReflected) {
          return finish(2, @"selection_reply_shape_unverified");
        }
        return finish(1, @"old_checkpoint_failed");
      }
      if (g_result->keys == 3 && g_result->checks == 3) {
        const bool started = seen.selectionRequests == 1 && seen.selectionMatchedSession == 1 &&
            seen.selectionReplies == 1 && seen.selectionReflected == 1 &&
            seen.edits == 1 && seen.replies == 1 && g_editor.initialWindowMarkWrites == 1 &&
            NSEqualRanges(g_editor.lastMarkReplacement, NSMakeRange(1, 3)) &&
            g_editor.initialWindowCommits == seedInserts;
        Log(@{@"phase":@"selection_start_checkpoint", @"reflected":@(started),
              @"old_predicates_reached":@(g_result->checks), @"tail_reached":@NO});
        if (!started) return finish(1, @"selection_start_evidence_missing");
      }
    } else {
      return finish(2, @"unexpected_old_step");
    }
  }
  // Legacy Escape can restore the existing selection through insertText.
  // Host insertion count is diagnostic, not part of the old result.
  if (staleEscape) return finish(2, @"changed_revision_case_not_reached");
  const bool matches = g_result->checks == kOldChecks && g_result->keys == 13;
  return finish(matches ? 0 : 1, matches ? @"old_full_case" : @"wrong_case_cardinality");
}

int Run(NSDictionary* scenario, NSString* captureDir, std::optional<bool> firstWindow = std::nullopt,
        bool staleEscape = false) {
  const bool initialSetting = firstWindow.has_value();
  const bool reconversion = [scenario[@"name"] isEqualToString:@"reconversion_edit_live_off"];
  const auto cfg = initialSetting ? @{@"live_conversion":@NO, @"suggest":@NO} : scenario[@"config"];
  if (!initialSetting && (![cfg isKindOfClass:NSDictionary.class] ||
      ![cfg isEqualToDictionary:reconversion ?
          @{@"live_conversion":@NO, @"suggest":@NO, @"zenz":@NO} :
          @{@"live_conversion":@NO, @"suggest":@NO}] ||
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
    // The old QA passes the raw default; preserve that accessor only here.
    if (reconversion) config.set_enable_english_input_exceptions(config.enable_english_input_exceptions());
    const bool applied = mozc::config::ConfigHandler::SetConfig(config);
    if (reconversion && !applied) return 2;
    const auto effective = mozc::config::ConfigHandler::GetCopiedConfig();
    Log(@{@"phase":@"isolated_config", @"accessor":@"show_candidate_window_on_initial_conversion",
          @"legacy_presence":@(hasLegacyInitialWindow), @"legacy_value":@(legacyInitialWindow),
          @"normalized_presence":@(effective.has_show_candidate_window_on_initial_conversion()),
          @"normalized_value":@(effective.show_candidate_window_on_initial_conversion())});
    if (!effective.has_show_candidate_window_on_initial_conversion() ||
        effective.show_candidate_window_on_initial_conversion() != legacyInitialWindow) return 2;
    if (reconversion && (effective.use_live_conversion() || effective.use_zenz_live_correction() ||
        effective.use_history_suggest() || effective.use_dictionary_suggest() ||
        effective.use_realtime_conversion() ||
        effective.enable_english_input_exceptions() != config.enable_english_input_exceptions())) return 2;
  }
  auto engine = mozc::Engine::CreateEngine(std::make_unique<const mozc::oss::OssDataManager>());
  if (!engine.ok()) return 2;

  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
  Result result;
  result.metadataOnly = initialSetting || reconversion;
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
  else if (reconversion) Log(@{@"fixture":@"reconversion_edit_live_off", @"controller":@"TQSwiftInputController",
      @"fixture_sha":String(kUnchangedFixtureSHA), @"case_sha":String(kReconversionCaseSHA),
      @"live":@NO, @"zenz":@NO, @"suggest":@NO, @"os_posting":@NO});
  else Log(@{@"fixture":@"space_with_live_conversion_off", @"controller":@"TQSwiftInputController",
        @"focus_source":@"published candidate packet", @"list_source":@"detached visible view tree",
        @"connection":@"isolated SessionHandler", @"os_posting":@NO,
        @"fixture_sha":String(kUnchangedFixtureSHA), @"case_sha":String(kUnchangedCaseSHA),
        @"matcher_sha":String(kUnchangedMatcherBodySHA)});
  auto endpoint = std::make_unique<IsolatedConnection>(std::move(engine).value(), seen, reconversion);
  IsolatedConnection* testSettings = endpoint.get();
  TQSwiftInputController* entry = [TQSwiftInputController
      isolatedControllerWithClient:g_editor endpoint:std::move(endpoint) display:g_drawing];
  if (!entry || entry.class != TQSwiftInputController.class) return 2;
  [entry activateServer:g_editor];
  if (!seen.session) return 2;
  if (initialSetting) return InitialWindowSettingTrial(entry, *testSettings, seen, captureDir, *firstWindow);
  if (reconversion) return RunReconversionEdit(scenario, entry, seen, captureDir, staleEscape);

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
    const bool staleEscape = name == "reconversion_edit_live_off.stale_escape";
    const bool reconversion = staleEscape || name == "reconversion_edit_live_off";
    if (!firstWindowOn && !firstWindowOff && !reconversion && name != "space_with_live_conversion_off") return 2;
    const char* profile = getenv("TITIQ_TRIAL_PROFILE");
    if (!profile || !std::filesystem::is_directory(profile) || !std::filesystem::is_empty(profile)) return 2;
    mozc::SystemUtil::SetUserProfileDirectory(profile);
    NSString* out = [NSString stringWithUTF8String:argv[1]];
    if (!out || !std::filesystem::is_directory(argv[1]) || !std::filesystem::is_empty(argv[1])) return 2;
    if (firstWindowOn || firstWindowOff) return Run(nil, out, firstWindowOn);
    NSData* raw = reconversion ? [NSData dataWithBytes:kReconversionCase length:sizeof(kReconversionCase)-1] :
        [NSData dataWithBytes:kUnchangedScenario length:sizeof(kUnchangedScenario)-1];
    NSDictionary* scenario = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nullptr];
    if (![scenario isKindOfClass:NSDictionary.class] ||
        ![scenario[@"name"] isEqualToString:(reconversion ? @"reconversion_edit_live_off" :
                                                            @"space_with_live_conversion_off")]) return 2;
    return Run(scenario, out, std::nullopt, staleEscape);
  }
}
