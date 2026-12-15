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
@end
@implementation TQStoryEditor {
  uint64_t _storyRevision;
}
- (BOOL)titiqProtected { return NO; }
- (NSTextInputContext*)inputContext { return nil; }
- (void)setMarkedText:(id)text selectionRange:(NSRange)range replacementRange:(NSRange)replacement {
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

int Run(NSDictionary* scenario, NSString* captureDir) {
  const auto cfg = scenario[@"config"];
  if (![cfg isKindOfClass:NSDictionary.class] ||
      ![cfg isEqualToDictionary:@{@"live_conversion":@NO, @"suggest":@NO}] ||
      ![scenario[@"steps"] isKindOfClass:NSArray.class] || scenario[@"known_issue"] ||
      scenario[@"user_words"] || scenario[@"script"] || scenario[@"variants"]) return 2;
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
  auto engine = mozc::Engine::CreateEngine(std::make_unique<const mozc::oss::OssDataManager>());
  if (!engine.ok()) return 2;

  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
  Result result;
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
  Log(@{@"fixture":@"space_with_live_conversion_off", @"controller":@"TQSwiftInputController",
        @"focus_source":@"published candidate packet", @"list_source":@"detached visible view tree",
        @"connection":@"isolated SessionHandler", @"os_posting":@NO,
        @"fixture_sha":String(kUnchangedFixtureSHA), @"case_sha":String(kUnchangedCaseSHA),
        @"matcher_sha":String(kUnchangedMatcherBodySHA)});
  TQSwiftInputController* entry = [TQSwiftInputController
      isolatedControllerWithClient:g_editor
      endpoint:std::make_unique<IsolatedConnection>(std::move(engine).value(), seen)
      display:g_drawing];
  if (!entry || entry.class != TQSwiftInputController.class) return 2;
  [entry activateServer:g_editor];
  if (!seen.session) return 2;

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
    if (argc != 3 || std::string_view(argv[2]) != "space_with_live_conversion_off") return 2;
    const char* profile = getenv("TITIQ_TRIAL_PROFILE");
    if (!profile || !std::filesystem::is_directory(profile) || !std::filesystem::is_empty(profile)) return 2;
    mozc::SystemUtil::SetUserProfileDirectory(profile);
    NSString* out = [NSString stringWithUTF8String:argv[1]];
    if (!out || !std::filesystem::is_directory(argv[1]) || !std::filesystem::is_empty(argv[1])) return 2;
    NSData* raw = [NSData dataWithBytes:kUnchangedScenario length:sizeof(kUnchangedScenario)-1];
    NSDictionary* scenario = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nullptr];
    if (![scenario isKindOfClass:NSDictionary.class] ||
        ![scenario[@"name"] isEqualToString:@"space_with_live_conversion_off"]) return 2;
    return Run(scenario,out);
  }
}
