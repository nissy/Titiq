// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// LiveEditor: an NSTextView driven by the real Titiq input controller, a real
// engine and the real candidate/ruby renderer, all in this one process. Keys
// are posted to this process only (CGEventPostToPid), so no input source is
// selected, no permission is needed and the installed IME is never involved.
// Each scenario runs in its own process with an empty temporary profile.
//
//   live_editor_qa --scenarios=<file.json> --out=<dir> [--only=a,b]
//                  [--zenz_runtime=<dir with titiq_zenz_scorer>] [--trace=1]
//
// Writes <dir>/<scenario>/{result.log,result.json,<capture>.png,stderr.log}
// (and, for a scenario that requires Zenz, scorer.log, and with --trace=1
// zenz_trace.log) and prints one line per scenario. See docs/titiq_verification.md for the scenario format.

#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>

#include <objc/runtime.h>
#include <unistd.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <map>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "base/system_util.h"
#include "client/client.h"
#include "composer/table.h"
#include "config/config_handler.h"
#include "data_manager/oss/oss_data_manager.h"
#include "engine/engine.h"
#include "mac/mozc_imk_input_controller.h"
#include "protocol/renderer_command.pb.h"
#include "renderer/mac/CandidateController.h"
#include "renderer/mac/live_reading.h"
#include "renderer/renderer_style_config.h"
#include "protocol/user_dictionary_storage.pb.h"
#include "session/session.h"
#include "session/session_handler.h"
#include "zenz/zenz_unix_socket_path.h"

#ifndef TITIQ_VERIFY_INSTANCE
// Without the switch this process would share names with the installed IME
// (Zenz scorer socket and runtime, logs). Build it with
// --define=TITIQ_VERIFY_INSTANCE=1, as tools/titiq_verify/verify.zsh does.
#error live_editor_qa must be built with --define=TITIQ_VERIFY_INSTANCE=1
#endif  // TITIQ_VERIFY_INSTANCE

// CoreGraphics' virtual displays (SPI: not in the SDK headers, used by
// Electron's tests and by DeskPad). Only the parts used here. The classes are
// looked up at run time, so a macOS without them leaves the editor on the
// main screen.
@interface CGVirtualDisplayDescriptor : NSObject
@property(retain, nonatomic) dispatch_queue_t queue;
@property(retain, nonatomic) NSString *name;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int serialNum;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)width
                       height:(NSUInteger)height
                  refreshRate:(CGFloat)rate;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(retain, nonatomic) NSArray *modes;
@property(nonatomic) unsigned int hiDPI;
@end
@interface CGVirtualDisplay : NSObject
@property(readonly, nonatomic) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

namespace {

// Everything here that depends on how the renderer draws, in one place. The
// checks themselves read what the ruby means (BuildLiveReading) and what the
// session reports, so a change of colour, line style or wording of the
// display needs no change to the scenarios.
namespace look {
// Content view classes of the renderer's windows.
NSString *const kRubyView = @"RubyView";
NSString *const kCandidateView = @"CandidateView";
NSString *const kCorrectionView = @"TitiqCorrectionView";
NSString *const kStatusView = @"TitiqStatusView";
NSString *const kShadowView = @"MozcRendererShadowView";  // not content
// A visible mark changes at least this many pixels of the ruby window.
constexpr int kMinMarkPixels = 6;
// The ruby window is next to the composition: at most this far above or
// below its first line, and overlapping it horizontally (with this slack).
constexpr double kMaxRubyGap = 12;
constexpr double kRubySlack = 40;
}  // namespace look

using ::mozc::commands::RendererCommand;
namespace fs = std::filesystem;

std::ofstream g_log;
fs::path g_dir;
NSWindow *g_host;
int g_sent = 0, g_delivered = 0, g_renders = 0;
MozcImkInputController *g_controller;
RendererCommand g_last;
mozc::config::Config g_config;

struct Check {
  std::string what;
  bool ok;
  std::string detail;
};
std::vector<Check> g_checks;
std::vector<std::string> g_pngs;

// `what` states the expectation; `detail` is what was actually seen.
// --trace=1: a scenario that requires Zenz writes the session's Zenz trace
// (session/session.cc) to zenz_trace.log, and this process adds its own steps,
// checks and editor calls to the same file, as "[qa] ..." lines on the same
// clock, so the two can be read in one order. Like the session's lines, they
// carry no text: a check is its number in result.json.
bool g_trace = false;
// --display=<id>: the virtual display the parent made for the editor's windows
// (see MakeVirtualDisplay); 0 for none.
CGDirectDisplayID g_display = 0;
// Why this scenario's windows are not on that display (empty if they are).
std::string g_off_display;

void QaTrace(const std::string &line) {
  static FILE *const file = [] {
    const char *const path = std::getenv("TITIQ_VERIFY_ZENZ_TRACE");
    return path != nullptr && path[0] == '/' ? std::fopen(path, "a") : nullptr;
  }();
  if (file == nullptr) return;
  const long long usec = std::chrono::duration_cast<std::chrono::microseconds>(
                             std::chrono::steady_clock::now().time_since_epoch())
                             .count();
  std::fprintf(file, "%lld [qa] %s\n", usec, line.c_str());
  std::fflush(file);
}

void Expect(bool ok, const std::string &what, const std::string &detail = "") {
  QaTrace("check #" + std::to_string(g_checks.size()) + (ok ? " ok" : " FAIL"));
  g_checks.push_back({what, ok, detail});
  g_log << (ok ? "ok   " : "FAIL ") << what;
  if (!detail.empty()) g_log << "  [got: " << detail << "]";
  g_log << std::endl;
}

std::string Str(NSString *s) { return s ? std::string(s.UTF8String) : std::string(); }
NSString *NS(const std::string &s) { return [NSString stringWithUTF8String:s.c_str()]; }

}  // namespace

// The session is called directly: no IPC, no converter process.
// What Zenz has said about the text shown now: still asked (pending) or its
// answer (debug). Every key starts it anew from the session's output. A later
// Zenz callback updates it only when it carries something about Zenz: the
// session answers a callback that finds nothing pending (it came late, after
// a newer key was answered) by showing the same text again, with no Zenz
// fields, and that says nothing about whether Zenz answered.
struct ZenzState {
  bool pending = false;
  std::string debug;
};
ZenzState g_zenz;

void NoteZenz(const mozc::commands::Output &output, bool callback) {
  if (callback && !output.zenz_live_correction_pending() &&
      !output.has_zenz_live_correction_debug()) {
    g_log << "  (a late Zenz callback shows the same text; Zenz's answer stays)" << std::endl;
    return;
  }
  g_zenz.pending = output.zenz_live_correction_pending();
  g_zenz.debug = output.zenz_live_correction_debug();
}

class DirectClient : public mozc::client::Client {
 public:
  explicit DirectClient(std::unique_ptr<mozc::session::Session> s) : session_(std::move(s)) {}
  bool SendKeyWithContext(const mozc::commands::KeyEvent &key,
                          const mozc::commands::Context &context,
                          mozc::commands::Output *output) override {
    mozc::commands::Command c;
    c.mutable_input()->set_type(mozc::commands::Input::SEND_KEY);
    *c.mutable_input()->mutable_key() = key;
    *c.mutable_input()->mutable_context() = context;
    const bool ok = session_->SendKey(&c);
    *output = c.output();
    if (ok) NoteZenz(*output, false);
    return ok;
  }
  // The controller asks this before each key when Zenz is on. Without it the
  // base class looks for a server process, and waits for one that never comes.
  bool TestSendKeyWithContext(const mozc::commands::KeyEvent &key,
                              const mozc::commands::Context &context,
                              mozc::commands::Output *output) override {
    mozc::commands::Command c;
    c.mutable_input()->set_type(mozc::commands::Input::TEST_SEND_KEY);
    *c.mutable_input()->mutable_key() = key;
    *c.mutable_input()->mutable_context() = context;
    const bool ok = session_->TestSendKey(&c);
    *output = c.output();
    return ok;
  }
  bool SendCommandWithContext(const mozc::commands::SessionCommand &command,
                              const mozc::commands::Context &context,
                              mozc::commands::Output *output) override {
    mozc::commands::Command c;
    c.mutable_input()->set_type(mozc::commands::Input::SEND_COMMAND);
    *c.mutable_input()->mutable_command() = command;
    *c.mutable_input()->mutable_context() = context;
    const bool ok = session_->SendCommand(&c);
    *output = c.output();
    if (ok) NoteZenz(*output, command.type() ==
                          mozc::commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION);
    return ok;
  }
  bool GetConfig(mozc::config::Config *config) override {
    *config = g_config;
    return true;
  }
  // A new config ends any Zenz check in the session, and the session says so
  // in no output: the next callback finds nothing pending.
  void Apply() {
    session_->SetConfig(g_config);
    g_zenz = {};
  }

 private:
  std::unique_ptr<mozc::session::Session> session_;
};
static DirectClient *g_client;

// Records every command the controller sends to the renderer.
class ObservedRenderer : public mozc::renderer::mac::CandidateController {
 public:
  bool ExecCommand(const RendererCommand &command) override {
    g_last = command;
    ++g_renders;
    // As the renderer server does: the style follows the config and the
    // appearance (light or dark) at each update.
    if (command.type() == RendererCommand::UPDATE) {
      mozc::renderer::UpdateRendererStyleFromConfig();
    }
    return CandidateController::ExecCommand(command);
  }
};

// "silent_client" in a scenario's config: the editor answers as an app does
// that tells an input method nothing about its text (no length, no text
// before the cursor). Many apps are like this.
static bool g_silent_client = false;

// --manual: the editor takes the keys typed into it (see RunManual).
static bool g_manual = false;

// Every composition the app was given since the last check, to tell what
// was shown on the way and not only at the end.
std::vector<std::string> g_marked_seen;

@interface QAView : NSTextView
@end

@implementation QAView
- (void)keyDown:(NSEvent *)event {
  ++g_delivered;
  if (g_manual) g_log << "key " << event.keyCode << std::endl;
  if (![g_controller handleEvent:event client:self]) [super keyDown:event];
}
// The controller under test is this editor's only input method. Without
// this, a key the controller passes on (as it does after 英数) would reach
// the input source selected on the Mac, and the Titiq installed there would
// draw and learn from it.
- (NSTextInputContext *)inputContext {
  return nil;
}
- (NSString *)bundleIdentifier {
  return @"local.titiq.LiveEditor";
}
// In an app this switches the Mac's input source. The editor leaves the Mac's
// input sources alone and only notes the call.
- (void)selectInputMode:(NSString *)mode {
  g_log << "  > selectInputMode " << Str(mode) << std::endl;
}
- (NSUInteger)length {
  return g_silent_client ? 0 : self.string.length;
}
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
  return g_silent_client ? nil : [self.textStorage attributedSubstringFromRange:range];
}
- (void)setMarkedText:(id)text selectionRange:(NSRange)r replacementRange:(NSRange)replacement {
  if (r.location == NSNotFound) r = NSMakeRange([text length], 0);
  [self setMarkedText:text selectedRange:r replacementRange:replacement];
}
// The calls the input controller makes, as an app would receive them.
- (void)setMarkedText:(id)text selectedRange:(NSRange)r replacementRange:(NSRange)replacement {
  g_marked_seen.push_back(
      Str([text isKindOfClass:NSAttributedString.class] ? [text string] : text));
  QaTrace("setMarkedText chars=" + std::to_string([text length]));
  g_log << "  > setMarkedText \""
        << Str([text isKindOfClass:NSAttributedString.class] ? [text string] : text)
        << "\" replace=" << Str(NSStringFromRange(replacement))
        << " selected=" << Str(NSStringFromRange(r)) << std::endl;
  if ([text isKindOfClass:NSAttributedString.class]) {
    // How the marked text is underlined: style and color of each run.
    NSAttributedString *marked = text;
    [marked enumerateAttributesInRange:NSMakeRange(0, marked.length)
                               options:0
                            usingBlock:^(NSDictionary *a, NSRange range, BOOL *) {
                              g_log << "    underline " << Str(NSStringFromRange(range)) << " style="
                                    << [a[NSUnderlineStyleAttributeName] integerValue] << " color="
                                    << Str([a[NSUnderlineColorAttributeName] description])
                                    << std::endl;
                            }];
  }
  [super setMarkedText:text selectedRange:r replacementRange:replacement];
}
- (void)insertText:(id)text replacementRange:(NSRange)replacement {
  QaTrace("insertText chars=" + std::to_string([text length]));
  g_log << "  > insertText \""
        << Str([text isKindOfClass:NSAttributedString.class] ? [text string] : text)
        << "\" replace=" << Str(NSStringFromRange(replacement))
        << " marked=" << Str(NSStringFromRange(self.markedRange)) << std::endl;
  [super insertText:text replacementRange:replacement];
}
- (NSDictionary *)attributesForCharacterIndex:(NSInteger)index lineHeightRectangle:(NSRect *)rect {
  const NSRange mark = self.markedRange;
  const NSUInteger base = mark.location == NSNotFound ? self.selectedRange.location : mark.location;
  const NSUInteger at =
      std::min(self.string.length, base + (NSUInteger)std::max<NSInteger>(0, index));
  const NSRect r = [self firstRectForCharacterRange:NSMakeRange(at, at < self.string.length ? 1 : 0)
                                        actualRange:nullptr];
  if (rect) *rect = r;
  return @{
    @"IMKBaseline" :
        [NSValue valueWithPoint:NSMakePoint(NSMinX(r),
                                            NSMaxY(NSScreen.screens.firstObject.frame) - NSMinY(r))]
  };
}
@end

// The editor's window. In a scenario it never becomes key (see
// KeepKeyboardAway); with --manual it is an ordinary window.
@interface QAHostWindow : NSWindow
@end

@implementation QAHostWindow
- (BOOL)canBecomeKeyWindow {
  return g_manual && [super canBecomeKeyWindow];
}
@end

@interface MozcImkInputController (LiveEditor)
- (void)handleConfig;
@end

static QAView *g_editor;

namespace {

// Marks the key events this process posts to itself.
constexpr int64_t kOwnKeyTag = 0x4d6f7a63;  // "Mozc"

// The editor never activates itself and none of its windows becomes key, so
// it does not take the keyboard from whoever is using the Mac (see
// KeepKeyboardAway). Its own key events go straight to the editor, whichever
// window is key; anything else from the keyboard is dropped and counted.
int g_foreign_keys = 0;

// Windows of this process that became key during a scenario, by class, and
// the times it became the active app.
std::vector<std::string> g_became_key;
int g_became_active = 0;

BOOL NeverKey(id, SEL) { return NO; }

// The renderer's panels are nonactivating: one that becomes key takes the
// keyboard from the active app without activating this process, and when it
// is ordered out the key status moves to another of its windows (the editor).
// In the product the renderer is a process of its own; here it would leave
// every key the person types to this process, scenario after scenario. So no
// panel of this process may become key, and any window that does is noted.
// Only this test process is changed; the renderer's code is the product's.
void KeepKeyboardAway() {
  class_replaceMethod(NSPanel.class, @selector(canBecomeKeyWindow), (IMP)NeverKey, "B@:");
  [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidBecomeKeyNotification
                                                  object:nil
                                                   queue:nil
                                              usingBlock:^(NSNotification *n) {
                                                NSWindow *w = n.object;
                                                id shown = w.contentView ?: (id)w;
                                                g_became_key.push_back(
                                                    Str(NSStringFromClass([shown class])));
                                              }];
  [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidBecomeActiveNotification
                                                  object:nil
                                                   queue:nil
                                              usingBlock:^(NSNotification *) {
                                                ++g_became_active;
                                              }];
}
void Dispatch(NSEvent *e) {
  if (e.type != NSEventTypeKeyDown && e.type != NSEventTypeKeyUp &&
      e.type != NSEventTypeFlagsChanged) {
    [NSApp sendEvent:e];
    return;
  }
  if (CGEventGetIntegerValueField(e.CGEvent, kCGEventSourceUserData) != kOwnKeyTag) {
    ++g_foreign_keys;
    // Where it came from, to tell a person's typing from what the system
    // makes of this process's own keys. Not which key: it may be someone's
    // password.
    CGEventRef c = e.CGEvent;
    g_log << "  foreign key type=" << e.type
          << " pid=" << CGEventGetIntegerValueField(c, kCGEventSourceUnixProcessID)
          << " state=" << CGEventGetIntegerValueField(c, kCGEventSourceStateID)
          << " repeat=" << CGEventGetIntegerValueField(c, kCGKeyboardEventAutorepeat)
          << " window=" << e.windowNumber << " active=" << NSApp.isActive
          << " key=" << (NSApp.keyWindow ? Str(NSStringFromClass(NSApp.keyWindow.class)) : "none")
          << std::endl;
    return;
  }
  if (e.type == NSEventTypeKeyDown) [g_editor keyDown:e];
}

// Runs the event loop until the renderer has been quiet for `quiet` seconds
// (at least `min`, at most `max`).
void Settle(double min = .15, double quiet = .3, double max = 4) {
  NSDate *start = [NSDate date];
  NSDate *changed = start;
  int renders = g_renders;
  while (true) {
    NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                    untilDate:[NSDate dateWithTimeIntervalSinceNow:.005]
                                       inMode:NSDefaultRunLoopMode
                                      dequeue:YES];
    if (e) Dispatch(e);
    [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                           beforeDate:[NSDate dateWithTimeIntervalSinceNow:.001]];
    if (renders != g_renders) {
      renders = g_renders;
      changed = [NSDate date];
    }
    const double elapsed = -start.timeIntervalSinceNow;
    if (elapsed >= max || (elapsed >= min && -changed.timeIntervalSinceNow >= quiet)) return;
  }
}

const std::map<std::string, int> &KeyCodes() {
  static const auto *codes = new std::map<std::string, int>{
      {"Enter", 36}, {"Tab", 48},    {"Space", 49}, {"Backspace", 51}, {"Escape", 53},
      {"Left", 123}, {"Right", 124}, {"Down", 125}, {"Up", 126},
      {"Eisu", 102}, {"Kana", 104}, {"Delete", 117},  // The forward delete.
  };
  return *codes;
}

int CharCode(char c) {
  static const std::string keys = "asdfhgzxcv\x01"
                                  "bqweryt123465=97-80]ou[ip\x01lj'k;\\,/nm.";
  const size_t i = keys.find(c);
  return i == std::string::npos ? -1 : static_cast<int>(i);
}

void Post(int code, CGEventFlags flags = 0) {
  for (bool down : {true, false}) {
    CGEventRef e = CGEventCreateKeyboardEvent(nullptr, code, down);
    CGEventSetFlags(e, flags);
    CGEventSetIntegerValueField(e, kCGEventSourceUserData, kOwnKeyTag);
    CGEventPostToPid(getpid(), e);
    CFRelease(e);
  }
  ++g_sent;
  Settle(.02, .02, .2);
}

NSWindow *VisibleWindow(NSString *view_class) {
  for (NSWindow *w in NSApp.windows) {
    if (w.isVisible && w.alphaValue > 0 &&
        [NSStringFromClass(w.contentView.class) isEqual:view_class]) {
      // The panel's window holding only candidates shows no ruby.
      if ([view_class isEqual:look::kRubyView] &&
          [[w.contentView valueForKey:@"readingHidden"] boolValue])
        continue;
      return w;
    }
  }
  return nil;
}

// Whether a view of |view_class| is on screen: a window's own view, or one
// held inside another window (the suggestions in the panel).
bool ViewShown(NSString *view_class) {
  for (NSWindow *w in NSApp.windows) {
    if (!w.isVisible || w.alphaValue == 0) continue;
    NSMutableArray<NSView *> *views = [NSMutableArray arrayWithObject:w.contentView ?: [NSView new]];
    while (views.count) {
      NSView *view = views.lastObject;
      [views removeLastObject];
      if ([NSStringFromClass(view.class) isEqual:view_class] && !view.hiddenOrHasHiddenAncestor)
        return true;
      [views addObjectsFromArray:view.subviews];
    }
  }
  return false;
}

// The text that names the correction: the line under the reading in the
// panel, or the separate correction window.
NSString *CorrectionText() {
  if (NSWindow *ruby = VisibleWindow(look::kRubyView)) {
    NSAttributedString *detail = [ruby.contentView valueForKey:@"detail_"];
    if (detail.length) return detail.string;
  }
  NSWindow *window = VisibleWindow(look::kCorrectionView);
  if (!window) return @"";
  NSAttributedString *label = [window.contentView valueForKey:@"label"];
  return label.string ?: @"";
}

// Screen rectangles of the marked text, one per line, asked the way an input
// method asks an app (firstRectForCharacterRange).
std::vector<NSRect> MarkedLineRects() {
  std::vector<NSRect> rects;
  NSRange rest = g_editor.markedRange;
  if (rest.location == NSNotFound) return rects;
  while (rest.length > 0 && rects.size() < 64) {
    NSRange actual = NSMakeRange(NSNotFound, 0);
    const NSRect r = [g_editor firstRectForCharacterRange:rest actualRange:&actual];
    if (actual.location == NSNotFound || actual.length == 0) break;
    rects.push_back(r);
    const NSUInteger end = NSMaxRange(rest);
    rest = NSMakeRange(NSMaxRange(actual), end > NSMaxRange(actual) ? end - NSMaxRange(actual) : 0);
  }
  return rects;
}

NSAttributedString *RubyText(NSWindow *ruby) {
  return ruby ? [ruby.contentView valueForKey:@"text_"] : nil;
}

// What the ruby means, independent of how it is drawn: the reading, the kana
// marked as mistyped and the corrected kana shown with them.
mozc::renderer::mac::LiveReading Reading() {
  return mozc::renderer::mac::BuildLiveReading(g_last.output());
}

std::vector<std::string> Substrings(const std::string &text, const std::vector<NSRange> &ranges) {
  std::vector<std::string> out;
  NSString *s = NS(text);
  for (const NSRange &r : ranges) {
    if (NSMaxRange(r) <= s.length) out.push_back(Str([s substringWithRange:r]));
  }
  return out;
}

// Counts pixels that change when the marked kana are drawn like the rest of
// the ruby. Whatever the style (strikethrough, color, ...), a mark a person
// can see changes pixels.
int MarkPixels(NSWindow *ruby, const std::vector<NSRange> &marks) {
  NSView *view = ruby.contentView;
  NSAttributedString *text = RubyText(ruby);
  if (!text || text.length == 0 || view.bounds.size.width < 1) return 0;
  NSUInteger plain_at = NSNotFound;
  for (NSUInteger i = 0; i < text.length && plain_at == NSNotFound; ++i) {
    bool marked = false;
    for (const NSRange &r : marks) marked = marked || NSLocationInRange(i, r);
    if (!marked) plain_at = i;
  }
  if (plain_at == NSNotFound) return -1;
  NSDictionary *plain_attrs = [text attributesAtIndex:plain_at effectiveRange:nullptr];
  NSMutableAttributedString *plain = [text mutableCopy];
  for (const NSRange &r : marks) {
    if (NSMaxRange(r) <= plain.length) [plain setAttributes:plain_attrs range:r];
  }
  auto render = [&]() {
    NSBitmapImageRep *rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];
    return rep;
  };
  NSBitmapImageRep *with = render();
  [view setValue:plain forKey:@"text_"];
  NSBitmapImageRep *without = render();
  [view setValue:text forKey:@"text_"];
  [view setNeedsDisplay:YES];
  if (with.pixelsWide != without.pixelsWide || with.pixelsHigh != without.pixelsHigh) return -1;
  int changed = 0;
  for (NSInteger y = 0; y < with.pixelsHigh; ++y) {
    for (NSInteger x = 0; x < with.pixelsWide; ++x) {
      NSUInteger a[4] = {}, b[4] = {};
      [with getPixel:a atX:x y:y];
      [without getPixel:b atX:x y:y];
      int diff = 0;
      for (int c = 0; c < 3; ++c) diff += std::abs((int)a[c] - (int)b[c]);
      if (diff > 60) ++changed;
    }
  }
  return changed;
}

std::string Join(const std::vector<std::string> &v, const char *sep = "|") {
  std::string s;
  for (size_t i = 0; i < v.size(); ++i) s += (i ? sep : "") + v[i];
  return s;
}

std::vector<std::string> Strings(id value) {
  std::vector<std::string> out;
  if ([value isKindOfClass:NSString.class]) out.push_back(Str(value));
  if ([value isKindOfClass:NSArray.class])
    for (id v in value) out.push_back(Str([v description]));
  return out;
}

std::string RectText(NSRect r) { return Str(NSStringFromRect(r)); }

void Describe(const std::string &label) {
  QaTrace("--- " + label);
  g_log << "--- " << label << std::endl;
  g_log << "  text=" << Str(g_editor.string)
        << " marked=" << Str(NSStringFromRange(g_editor.markedRange)) << std::endl;
  NSWindow *ruby = VisibleWindow(look::kRubyView);
  const auto reading = Reading();
  g_log << "  ruby=" << (ruby ? Str(RubyText(ruby).string) : "-")
        << " mistyped=" << Join(Substrings(reading.text, reading.highlights))
        << " correction_window="
        << (VisibleWindow(look::kCorrectionView) ? Str(CorrectionText()) : "-")
        << " correction_rect="
        << (g_last.has_correction_rectangle()
                ? std::to_string(g_last.correction_rectangle().left()) + "," +
                      std::to_string(g_last.correction_rectangle().top()) + "," +
                      std::to_string(g_last.correction_rectangle().right()) + "," +
                      std::to_string(g_last.correction_rectangle().bottom())
                : "-")
        << std::endl;
  const auto &output = g_last.output();
  for (const auto &seg : output.preedit().segment()) {
    if (seg.has_corrected_reading()) {
      g_log << "  correction " << seg.key() << " -> " << seg.corrected_reading() << " ("
            << mozc::commands::CandidateAttribute_Name(seg.reading_correction_type()) << ")"
            << std::endl;
    }
  }
  if (g_zenz.pending || !g_zenz.debug.empty())
    g_log << "  zenz=" << (g_zenz.pending ? "pending " : "") << g_zenz.debug << std::endl;
  const auto &window = output.candidate_window();
  g_log << "  candidates(" << window.candidate_size() << ", focused="
        << (window.has_focused_index() ? std::to_string(window.focused_index()) : "-") << "):";
  for (int i = 0; i < window.candidate_size() && i < 6; ++i)
    g_log << " " << window.candidate(i).value();
  g_log << std::endl << "  windows:";
  for (NSWindow *w in NSApp.windows) {
    if (w.isVisible && w != g_host)
      g_log << " " << Str(NSStringFromClass(w.contentView.class)) << RectText(w.frame);
  }
  g_log << std::endl;
}

std::string FocusedCandidate() {
  const auto &w = g_last.output().candidate_window();
  for (const auto &c : w.candidate()) {
    if (w.has_focused_index() && c.index() == w.focused_index()) return c.value();
  }
  return "";
}

void RunChecks(NSDictionary *want, const std::string &label) {
  Settle();
  Describe(label);
  const std::string at = label + ": ";
  NSWindow *ruby = VisibleWindow(look::kRubyView);
  NSAttributedString *ruby_text = RubyText(ruby);
  const std::string text = Str(g_editor.string);
  const NSRange marked_range = g_editor.markedRange;
  const std::string marked = marked_range.location == NSNotFound
                                 ? ""
                                 : Str([g_editor.string substringWithRange:marked_range]);
  for (NSString *name in want) {
    id v = want[name];
    const std::string k = Str(name);
    if (k == "text") {
      Expect(text == Str(v), at + "text is " + Str(v), text);
    } else if (k == "text_suffix") {
      Expect(text.ends_with(Str(v)), at + "text ends with " + Str(v), text);
    } else if (k == "marked") {
      Expect(marked == Str(v), at + "composition shows " + Str(v), marked);
    } else if (k == "never_marked") {
      // No composition since the last check showed it.
      std::string seen;
      for (const std::string &s : g_marked_seen) {
        if (s == Str(v)) seen = s;
      }
      Expect(seen.empty(), at + "composition never showed " + Str(v), seen);
    } else if (k == "marked_seen") {
      // Some composition since the last check showed it.
      bool found = false;
      for (const std::string &s : g_marked_seen) found = found || s == Str(v);
      Expect(found, at + "composition showed " + Str(v), "");
    } else if (k == "focused") {
      Expect(FocusedCandidate() == Str(v), at + "focused candidate is " + Str(v),
             FocusedCandidate());
    } else if (k == "candidates_start") {
      const auto rows = Strings(v);
      const auto &w = g_last.output().candidate_window();
      std::vector<std::string> got;
      for (int i = 0; i < w.candidate_size() && got.size() < rows.size(); ++i)
        got.push_back(w.candidate(i).value());
      const bool shown = ViewShown(look::kCandidateView);
      Expect(shown && got == rows, at + "candidate window starts with " + Join(rows),
             (shown ? "" : "window hidden; ") + Join(got));
    } else if (k == "second_candidate") {
      // The second row of the visible window, where an offered correction sits.
      const auto &w = g_last.output().candidate_window();
      const std::string got = w.candidate_size() > 1 ? w.candidate(1).value() : "";
      const bool shown = ViewShown(look::kCandidateView);
      Expect(shown && got == Str(v), at + "second candidate is " + Str(v),
             (shown ? "" : "window hidden; ") + got);
    } else if (k == "ruby") {
      if (v == NSNull.null) {
        Expect(ruby == nil, at + "no ruby shown", ruby ? Str(ruby_text.string) : "");
      } else {
        Expect(ruby && Str(ruby_text.string) == Str(v), at + "ruby shows " + Str(v),
               ruby ? Str(ruby_text.string) : "no ruby window");
      }
    } else if (k == "reading_focus") {
      // The part of the reading on the band of the selected candidate: the
      // segment being converted. "" when there is none.
      NSMutableString *focused = [NSMutableString string];
      [ruby_text enumerateAttribute:mozc::renderer::mac::kReadingFocusAttributeName
                            inRange:NSMakeRange(0, ruby_text.length)
                            options:0
                         usingBlock:^(id color, NSRange range, BOOL *) {
                           if (color) [focused appendString:[ruby_text.string substringWithRange:range]];
                         }];
      const std::string got = Str(focused);
      Expect(ruby && got == Str(v), at + "reading marks " + Str(v),
             ruby ? got : "no ruby window");
    } else if (k == "reading_dividers") {
      // The reading with "|" where a line divides two segments: "" when the
      // reading is not divided.
      NSMutableString *divided = [NSMutableString string];
      __block NSUInteger lines = 0;
      [ruby_text enumerateAttribute:mozc::renderer::mac::kReadingDividerAttributeName
                            inRange:NSMakeRange(0, ruby_text.length)
                            options:0
                         usingBlock:^(id color, NSRange range, BOOL *) {
                           if (color) {
                             [divided appendString:@"|"];
                             ++lines;
                           }
                           [divided appendString:[ruby_text.string substringWithRange:range]];
                         }];
      const std::string got = lines ? Str(divided) : "";
      Expect(ruby && got == Str(v), at + "reading divided as " + Str(v),
             ruby ? got : "no ruby window");
    } else if (k == "list") {
      // The list under the reading (suggestions, or candidates being chosen).
      const bool shown = ViewShown(look::kCandidateView);
      Expect(shown == [v boolValue], at + ([v boolValue] ? "a list is shown" : "no list is shown"),
             shown ? "shown" : "hidden");
    } else if (k == "status_tag") {
      // The tag that told how the text was converted is gone: none may be on
      // screen (its view's class name, in case it ever comes back).
      Expect(![v boolValue], at + "status_tag takes false only", "true");
      NSWindow *tag = VisibleWindow(look::kStatusView);
      Expect(tag == nil, at + "no state tag", tag ? "shown" : "none");
    } else if (k == "correction_window") {
      // The line (or window) below the composition that names the correction.
      const std::string got = Str(CorrectionText());
      const bool shown = !got.empty();
      if (v == NSNull.null) {
        Expect(!shown, at + "no correction window", got);
      } else {
        Expect(shown && got == Str(v), at + "correction window shows " + Str(v),
               shown ? got : "window hidden");
      }
    } else if (k == "mistyped") {
      // Judged by meaning (which kana the ruby marks), not by the drawing
      // style, so a restyle needs no change here.
      const auto reading = Reading();
      const auto &ranges = reading.highlights;
      const auto got = Substrings(reading.text, ranges);
      const auto expected = Strings(v);
      Expect(ruby && got == expected,
             at + "ruby marks " + (expected.empty() ? std::string("nothing") : Join(expected)) +
                 " as " + k,
             ruby ? Join(got) : "no ruby window");
      if (ruby && !expected.empty()) {
        const bool same_text = Str(ruby_text.string) == reading.text;
        const int pixels = same_text ? MarkPixels(ruby, ranges) : -1;
        Expect(pixels >= look::kMinMarkPixels, at + "the mark is visible in the ruby window",
               same_text ? std::to_string(pixels) + " px differ" : "ruby window shows other text");
      }
    } else if (k == "correction") {
      std::vector<std::string> got;
      for (const auto &seg : g_last.output().preedit().segment()) {
        if (seg.has_corrected_reading())
          got.push_back(seg.key() + ">" + seg.corrected_reading() + ":" +
                        mozc::commands::CandidateAttribute_Name(seg.reading_correction_type()));
      }
      const auto expected = Strings(v);
      bool ok = expected.empty() ? got.empty() : true;
      for (const auto &e : expected) {
        ok = ok && std::any_of(got.begin(), got.end(), [&](const std::string &g) {
               return g.find(e) != std::string::npos;
             });
      }
      Expect(ok, at + "correction " + (expected.empty() ? std::string("none") : Join(expected)),
             Join(got));
    } else if (k == "wrapped") {
      const size_t lines = MarkedLineRects().size();
      Expect((lines > 1) == [v boolValue],
             at + ([v boolValue] ? "composition wraps" : "composition on one line"),
             std::to_string(lines) + " lines");
    } else if (k == "layout") {
      // What a person would see: every window on screen, the ruby next to the
      // composition and nothing on top of the composition itself.
      const auto lines = MarkedLineRects();
      Expect(!lines.empty(), at + "composition is on screen");
      for (NSWindow *w in NSApp.windows) {
        if (!w.isVisible || w == g_host || w.alphaValue == 0) continue;
        const std::string cls = Str(NSStringFromClass(w.contentView.class));
        if (NS(cls) == nil || [NS(cls) isEqualToString:look::kShadowView]) continue;
        // Within one screen: with more than one, the space between them is
        // not on screen either.
        bool inside = false;
        for (NSScreen *screen in NSScreen.screens)
          inside = inside || NSContainsRect(screen.frame, w.frame);
        Expect(inside, at + cls + " inside the screen", RectText(w.frame));
        bool covers = false;
        for (const NSRect &r : lines)
          covers = covers || NSIntersectsRect(NSInsetRect(r, 1, 1), w.frame);
        Expect(!covers, at + cls + " does not cover the composition", RectText(w.frame));
      }
      if (ruby && !lines.empty()) {
        // Above the first line, or below the last one (the panel).
        const NSRect first = lines.front();
        const NSRect last = lines.back();
        const double above = std::abs(NSMinY(ruby.frame) - NSMaxY(first));
        const double under = std::abs(NSMinY(last) - NSMaxY(ruby.frame));
        const NSRect line = under < above ? last : first;
        const double gap = std::min(above, under);
        const bool beside = NSMaxX(ruby.frame) > NSMinX(line) &&
                            NSMinX(ruby.frame) < NSMaxX(line) + look::kRubySlack;
        Expect(gap <= look::kMaxRubyGap && beside, at + "ruby sits next to the composition",
               "gap=" + std::to_string(gap) + " ruby=" + RectText(ruby.frame) +
                   " text=" + RectText(line));
      }
    } else if (k == "below") {
      // The one panel: every window of the input method is under the
      // composition, none above it (the screen's bottom edge aside).
      // Nothing may sit above the composition. With no composition (after
      // a commit or Escape) there is nothing to check.
      const auto lines = MarkedLineRects();
      if (!lines.empty()) {
        const NSRect last = lines.back();
        for (NSWindow *w in NSApp.windows) {
          if (!w.isVisible || w == g_host || w.alphaValue == 0) continue;
          const std::string cls = Str(NSStringFromClass(w.contentView.class));
          if (NS(cls) == nil || [NS(cls) isEqualToString:look::kShadowView]) continue;
          Expect(NSMaxY(w.frame) <= NSMinY(last) + 1, at + cls + " is under the composition",
                 RectText(w.frame) + " text=" + RectText(last));
        }
      }
    } else if (k == "zenz_settled") {
      // Transport outcomes (socket_*, scorer_*, ...) mean Zenz never ran.
      const std::string debug = g_zenz.debug;
      bool transport_failure = debug.empty();
      for (const char *prefix :
           {"socket_", "pipe_", "scorer_", "invalid_", "zenz_client_", "prompt_too_large"}) {
        transport_failure = transport_failure || debug.starts_with(prefix);
      }
      Expect(!g_zenz.pending && !transport_failure,
             at + "Zenz answered", debug.empty() ? "no answer" : debug);
    } else {
      Expect(false, at + "unknown check " + k);
    }
  }
  g_marked_seen.clear();
}

// Draws this process's own windows (editor, ruby, candidates, status) into one
// PNG at their screen positions. Nothing else on the screen is recorded, and
// no screen recording permission is needed.
void Capture(const std::string &name) {
  Settle();
  std::vector<NSWindow *> windows;
  NSRect box = NSZeroRect;
  for (NSWindow *w in NSApp.windows) {
    if (!w.isVisible || w.alphaValue == 0 ||
        [NSStringFromClass(w.contentView.class) isEqualToString:look::kShadowView])
      continue;
    windows.push_back(w);
    box = NSUnionRect(box, w.frame);
  }
  // Back to front: lower level first, then by stacking order.
  std::sort(windows.begin(), windows.end(), [](NSWindow *a, NSWindow *b) {
    if (a.level != b.level) return a.level < b.level;
    return a.orderedIndex > b.orderedIndex;
  });
  box = NSInsetRect(box, -8, -8);
  // At the scale of the screen the editor is on.
  const CGFloat scale =
      (g_host.screen ?: NSScreen.screens.firstObject).backingScaleFactor ?: 2;
  NSBitmapImageRep *canvas =
      [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr
                                              pixelsWide:(NSInteger)(NSWidth(box) * scale)
                                              pixelsHigh:(NSInteger)(NSHeight(box) * scale)
                                           bitsPerSample:8
                                         samplesPerPixel:4
                                                hasAlpha:YES
                                                isPlanar:NO
                                          colorSpaceName:NSDeviceRGBColorSpace
                                             bytesPerRow:0
                                            bitsPerPixel:0];
  canvas.size = box.size;
  [NSGraphicsContext saveGraphicsState];
  NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:canvas];
  [NSColor.windowBackgroundColor setFill];
  NSRectFill(NSMakeRect(0, 0, NSWidth(box), NSHeight(box)));
  for (NSWindow *w : windows) {
    NSView *view = w.contentView.superview ?: w.contentView;  // with the title bar
    NSBitmapImageRep *rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];
    const NSRect at = NSOffsetRect(w.frame, -NSMinX(box), -NSMinY(box));
    [rep drawInRect:at
              fromRect:NSZeroRect
             operation:NSCompositingOperationSourceOver
              fraction:1
        respectFlipped:YES
                 hints:nil];
  }
  [NSGraphicsContext restoreGraphicsState];
  const fs::path png = g_dir / (name + ".png");
  NSData *data = [canvas representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  const bool ok = [data writeToFile:NS(png.string()) atomically:YES];
  Expect(ok, "capture " + name + ".png");
  if (ok) g_pngs.push_back(png.filename().string());
}

void ApplyConfig(NSDictionary *c) {
  for (NSString *name in c) {
    const std::string k = Str(name);
    const bool on = [c[name] boolValue];
    if (k == "suggest") {
      g_config.set_use_history_suggest(on);
      g_config.set_use_dictionary_suggest(on);
      g_config.set_use_realtime_conversion(on);
    } else if (k == "history_suggest") {
      g_config.set_use_history_suggest(on);
    } else if (k == "dictionary_suggest") {
      g_config.set_use_dictionary_suggest(on);
    } else if (k == "realtime_conversion") {
      g_config.set_use_realtime_conversion(on);
    } else if (k == "zenz") {
      g_config.set_use_zenz_live_correction(on);
    } else if (k == "live_conversion") {
      g_config.set_use_live_conversion(on);
    } else if (k == "reading_alone") {
      g_config.set_show_reading_only_panel(on);
    } else if (k == "spelling_correction") {
      g_config.set_use_spelling_correction(on);
    } else if (k == "learn_typing_corrections") {
      g_config.set_learn_typing_corrections(on);
    } else if (k == "silent_client") {
      g_silent_client = on;
    } else if (k == "theme") {
      // auto, light or dark: the panel's color setting.
      static const std::map<std::string, mozc::config::Config::RendererWindowColorTheme> themes = {
          {"auto", mozc::config::Config::RENDERER_WINDOW_COLOR_AUTO},
          {"light", mozc::config::Config::RENDERER_WINDOW_COLOR_LIGHT},
          {"dark", mozc::config::Config::RENDERER_WINDOW_COLOR_DARK},
      };
      const auto it = themes.find(Str([c[name] description]));
      Expect(it != themes.end(), "unknown theme " + Str([c[name] description]));
      if (it != themes.end()) g_config.set_candidate_window_color_theme(it->second);
    } else if (k == "size") {
      // The panel's font size in points, one of the sizes the settings offer.
      const int points = [c[name] intValue];
      const bool offered = std::find(std::begin(mozc::renderer::kInputPanelFontSizes),
                                     std::end(mozc::renderer::kInputPanelFontSizes),
                                     points) != std::end(mozc::renderer::kInputPanelFontSizes);
      Expect(offered, "unknown size " + Str([c[name] description]));
      if (offered) g_config.set_input_panel_font_size(points);
    } else if (k == "number_keys") {
      // none, digits (1-9) or letters (A-L): the keys that pick a candidate.
      static const std::map<std::string, mozc::config::Config::SelectionShortcut> keys = {
          {"none", mozc::config::Config::NO_SHORTCUT},
          {"digits", mozc::config::Config::SHORTCUT_123456789},
          {"letters", mozc::config::Config::SHORTCUT_ASDFGHJKL},
      };
      const auto it = keys.find(Str([c[name] description]));
      Expect(it != keys.end(), "unknown number keys " + Str([c[name] description]));
      if (it != keys.end()) g_config.set_selection_shortcut(it->second);
    } else if (k == "font") {
      // A font family for the panel's text; "" is the system font.
      g_config.set_candidate_window_font_name(Str([c[name] description]));
    } else if (k == "dark") {
      // The editor and the panels follow the app's appearance.
      NSApp.appearance = [NSAppearance
          appearanceNamed:on ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    } else {
      Expect(false, "unknown config " + k);
    }
  }
  mozc::config::ConfigHandler::SetConfig(g_config);
  if (g_client) {
    g_client->Apply();
    [g_controller handleConfig];
  }
}

void RunSteps(NSArray *steps) {
  for (NSDictionary *step in steps) {
    // "fast": the next step follows at once, as when the next key is already
    // on its way. "pause" then waits exactly that long, whatever is drawn.
    const bool fast = [step[@"fast"] boolValue];
    if (step[@"type"]) {
      for (char ch : Str(step[@"type"])) {
        const int code = CharCode(ch);
        if (code < 0) {
          Expect(false, std::string("cannot type ") + ch);
          continue;
        }
        Post(code);
      }
      if (!fast) Settle();
    }
    if (step[@"key"]) {
      std::string name = Str(step[@"key"]);
      CGEventFlags flags = 0;
      for (bool modifier = true; modifier;) {
        modifier = false;
        if (name.starts_with("Shift+")) {
          flags |= kCGEventFlagMaskShift;
          name = name.substr(6);
          modifier = true;
        } else if (name.starts_with("Ctrl+")) {
          flags |= kCGEventFlagMaskControl;
          name = name.substr(5);
          modifier = true;
        }
      }
      const auto it = KeyCodes().find(name);
      // A single letter names its key, e.g. "Shift+t".
      const int code = it != KeyCodes().end() ? it->second
                       : name.size() == 1     ? CharCode(name[0])
                                              : -1;
      const int repeat = step[@"repeat"] ? [step[@"repeat"] intValue] : 1;
      for (int i = 0; i < repeat; ++i) {
        if (code < 0) {
          Expect(false, "unknown key " + name);
          break;
        }
        Post(code, flags);
      }
      if (!fast) Settle();
    }
    if (step[@"insert"]) {
      // Text already in the document, entered without the IME.
      [g_editor insertText:step[@"insert"] replacementRange:g_editor.selectedRange];
      Settle();
    }
    if (step[@"select"]) {
      // Selects that many characters before the caret, e.g. to reconvert.
      const NSUInteger caret = g_editor.selectedRange.location;
      const NSUInteger length =
          MIN((NSUInteger)[step[@"select"] integerValue], caret);
      g_editor.selectedRange = NSMakeRange(caret - length, length);
      Settle();
    }
    if (step[@"config"]) ApplyConfig(step[@"config"]);
    if (step[@"pause"]) Settle([step[@"pause"] doubleValue], 0, [step[@"pause"] doubleValue]);
    if (step[@"wait"]) Settle([step[@"wait"] doubleValue], .3, [step[@"wait"] doubleValue] + 4);
    if (step[@"wait_zenz"]) {
      NSDate *until = [NSDate dateWithTimeIntervalSinceNow:[step[@"wait_zenz"] doubleValue]];
      do Settle(.1, .1, .5);
      while (g_zenz.pending && until.timeIntervalSinceNow > 0);
      Settle();
    }
    if (step[@"times"]) {
      for (int i = 0; i < [step[@"times"] intValue]; ++i) RunSteps(step[@"steps"]);
    }
    if (step[@"check"]) {
      RunChecks(step[@"check"], step[@"label"] ? Str(step[@"label"]) : "check");
    }
    if (step[@"capture"]) Capture(Str(step[@"capture"]));
  }
}

// A Zenz runtime staged by verify.zsh from the build output (the scorer and
// the model in one folder). Nothing installed is used.
std::string g_zenz_runtime;
NSTask *g_scorer;

// The scorer serves one request per connection and stops on a connection that
// sends none, so readiness is read from its socket file, not by connecting.
bool SocketReadySince(fs::file_time_type since) {
  const std::string path = mozc::zenz::GetZenzUnixSocketPath();
  std::error_code ec;
  return !path.empty() && fs::is_socket(path, ec) && fs::last_write_time(path, ec) >= since;
}

// Starts the staged scorer and waits until it accepts connections. Returns
// the reason when Zenz cannot be used.
std::string StartScorer() {
  if (g_zenz_runtime.empty()) return "no Zenz runtime given (--zenz_runtime)";
  const fs::path scorer = fs::path(g_zenz_runtime) / "titiq_zenz_scorer";
  if (!fs::exists(scorer)) return "no scorer in " + g_zenz_runtime;
  const auto launched_at = fs::file_time_type::clock::now() - std::chrono::seconds(1);
  g_scorer = [NSTask new];
  g_scorer.executableURL = [NSURL fileURLWithPath:NS(scorer.string())];
  g_scorer.standardOutput = [NSFileHandle fileHandleWithNullDevice];
  // What the scorer reports (model load, Metal or CPU, failed requests) stays
  // beside the scenario's result, so a rare failure can be told apart later.
  const fs::path scorer_log = g_dir / "scorer.log";
  [NSFileManager.defaultManager createFileAtPath:NS(scorer_log.string()) contents:nil attributes:nil];
  g_scorer.standardError = [NSFileHandle fileHandleForWritingAtPath:NS(scorer_log.string())]
                               ?: [NSFileHandle fileHandleWithNullDevice];
  if (![g_scorer launchAndReturnError:nil]) return "the scorer did not start";
  for (int i = 0; i < 300 && g_scorer.isRunning; ++i) {
    if (SocketReadySince(launched_at)) return "";
    usleep(100 * 1000);
  }
  return g_scorer.isRunning ? "the scorer did not open its socket within 30 s"
                            : "the scorer exited (another checker's scorer may hold its lock)";
}

void StopScorer() {
  if (!g_scorer) return;
  [g_scorer terminate];
  [g_scorer waitUntilExit];
  g_scorer = nil;
}

void WriteJson(const std::string &name, const std::string &status, const std::string &reason) {
  NSMutableArray *checks = [NSMutableArray array];
  for (const auto &c : g_checks) {
    [checks addObject:@{@"what" : NS(c.what), @"ok" : @(c.ok), @"detail" : NS(c.detail)}];
  }
  NSMutableArray *pngs = [NSMutableArray array];
  for (const auto &p : g_pngs) [pngs addObject:NS(p)];
  NSDictionary *json = @{
    @"name" : NS(name),
    @"status" : NS(status),
    @"reason" : NS(reason),
    @"keys_sent" : @(g_sent),
    @"keys_delivered" : @(g_delivered),
    @"off_display" : NS(g_off_display),
    @"checks" : checks,
    @"pngs" : pngs,
  };
  NSData *data =
      [NSJSONSerialization dataWithJSONObject:json
                                      options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                        error:nil];
  [data writeToFile:NS((g_dir / "result.json").string()) atomically:YES];
}

// The screen of --display, if it is there and draws at the scale of the
// screen with the menu bar (the one the parent copied). Otherwise nil, and
// g_off_display says why; the parent reports it.
NSScreen *VirtualScreen() {
  if (!g_display) {
    g_off_display = "no virtual display";
    return nil;
  }
  for (NSScreen *screen in NSScreen.screens) {
    if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] != g_display) continue;
    if (screen.backingScaleFactor != NSScreen.screens.firstObject.backingScaleFactor) {
      g_off_display = "the virtual display draws at another scale";
      return nil;
    }
    return screen;
  }
  g_off_display = "the virtual display is gone";
  return nil;
}

// --manual: the editor becomes an ordinary app window that takes the keys
// typed into it, instead of running steps. Everything else is as in a
// scenario: the same controller, engine and renderer, an empty temporary
// profile, and no input source touched.
void RunManual() {
  NSMenu *bar = [NSMenu new];
  NSMenu *app = [NSMenu new];
  [app addItemWithTitle:@"LiveEditor を終了" action:@selector(terminate:) keyEquivalent:@"q"];
  [bar addItemWithTitle:@"" action:nil keyEquivalent:@""].submenu = app;
  NSMenu *edit = [[NSMenu alloc] initWithTitle:@"編集"];
  [edit addItemWithTitle:@"取り消す" action:@selector(undo:) keyEquivalent:@"z"];
  [edit addItemWithTitle:@"カット" action:@selector(cut:) keyEquivalent:@"x"];
  [edit addItemWithTitle:@"コピー" action:@selector(copy:) keyEquivalent:@"c"];
  [edit addItemWithTitle:@"ペースト" action:@selector(paste:) keyEquivalent:@"v"];
  [edit addItemWithTitle:@"すべてを選択" action:@selector(selectAll:) keyEquivalent:@"a"];
  [bar addItemWithTitle:@"" action:nil keyEquivalent:@""].submenu = edit;
  NSApp.mainMenu = bar;
  NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
  [center addObserverForName:NSWindowWillCloseNotification
                      object:g_host
                       queue:nil
                  usingBlock:^(NSNotification *) {
                    [NSApp terminate:nil];
                  }];
  [center addObserverForName:NSApplicationWillTerminateNotification
                      object:nil
                       queue:nil
                  usingBlock:^(NSNotification *) {
                    StopScorer();
                  }];
  // Ctrl-C in the terminal, or a kill, also ends through terminate:, so the
  // scorer never outlives the editor.
  static NSMutableArray *signals = [NSMutableArray array];
  for (int sig : {SIGINT, SIGTERM, SIGHUP}) {
    signal(sig, SIG_IGN);
    dispatch_source_t source =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, sig, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{
      [NSApp terminate:nil];
    });
    dispatch_resume(source);
    [signals addObject:source];
  }
  // The renderer's windows make themselves key when they are created. In the
  // product they belong to another process, which is never active; here they
  // would take the keyboard from the editor. So typed keys go to the editor
  // whichever window is key. Command shortcuts are left to the menu.
  [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                        handler:^NSEvent *(NSEvent *event) {
                                          if (event.modifierFlags & NSEventModifierFlagCommand)
                                            return event;
                                          if (!g_host.isKeyWindow) [g_host makeKeyWindow];
                                          [g_editor keyDown:event];
                                          return nil;
                                        }];
  [g_host makeKeyAndOrderFront:nil];
  [NSApp activateIgnoringOtherApps:YES];
  [NSApp run];
}

int RunScenario(NSDictionary *scenario, const fs::path &dir) {
  const std::string name = Str(scenario[@"name"]);
  g_dir = dir;
  std::error_code ec;
  const fs::path profile = dir / "profile";
  if (fs::exists(dir) || !fs::create_directories(profile, ec)) {
    std::cerr << "refusing to reuse " << dir << std::endl;
    return 2;
  }
  g_log.open(dir / "result.log");
  g_log << "scenario " << name << ": " << Str(scenario[@"description"]) << std::endl;
  // A scenario's own process writes its errors beside its result (the parent
  // starts it with no stderr). --manual's goes where verify.zsh sends it.
  if (!g_manual) std::freopen((dir / "stderr.log").c_str(), "w", stderr);

  std::string no_zenz;
  for (const auto &need : Strings(scenario[@"requires"])) {
    if (need != "zenz") continue;
    // The session's Zenz trace (session/session.cc, checker builds only): when
    // each check starts, what it is asked, what comes back and what is
    // dropped, with times and without the typed text. Read on the first line.
    if (g_trace)
      setenv("TITIQ_VERIFY_ZENZ_TRACE", fs::absolute(dir / "zenz_trace.log").c_str(), 1);
    const std::string reason = StartScorer();
    if (!reason.empty()) {
      StopScorer();
      if (g_manual) {
        no_zenz = reason;
        continue;
      }
      g_log << "SKIP " << reason << std::endl;
      WriteJson(name, "SKIP", reason);
      return 0;
    }
  }

  // Everything this process stores goes to the empty temporary profile.
  mozc::SystemUtil::SetUserProfileDirectory(profile.string());
  [NSApplication sharedApplication];
  if (!g_manual) {
    KeepKeyboardAway();
    // Nobody sees the editor, so macOS could put it to sleep (App Nap) and
    // stretch the waits the checks time. Held until the process ends.
    static id<NSObject> awake = [NSProcessInfo.processInfo
        beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical
                          reason:@"LiveEditor scenario"];
    (void)awake;
    // Ends with the parent: without it the virtual display is gone and this
    // scenario would go on on the person's screen.
    static dispatch_source_t parent = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_PROC, getppid(), DISPATCH_PROC_EXIT, dispatch_get_main_queue());
    dispatch_source_set_event_handler(parent, ^{
      _exit(3);
    });
    dispatch_resume(parent);
    if (getppid() == 1) _exit(3);  // The parent was already gone.
  }
  // A scenario's process may never be the active app: macOS can activate a
  // process it has just started, and then the keys typed in other apps come
  // here. --manual's is an ordinary app.
  [NSApp setActivationPolicy:g_manual ? NSApplicationActivationPolicyRegular
                                      : NSApplicationActivationPolicyProhibited];
  mozc::config::ConfigHandler::GetDefaultConfig(&g_config);
  g_config.set_use_live_conversion(true);
  g_config.set_use_zenz_live_correction(false);
  g_config.set_use_spelling_correction(true);
  g_config.set_learn_typing_corrections(true);
  if (scenario[@"config"]) ApplyConfig(scenario[@"config"]);
  if (g_manual) {
    for (const auto &c : g_checks) {
      if (c.ok) continue;
      std::cerr << c.what << std::endl;
      return 2;
    }
    if (!no_zenz.empty()) {
      std::cout << "Zenz is off: " << no_zenz << std::endl;
      g_config.set_use_zenz_live_correction(false);
    }
  }
  mozc::config::ConfigHandler::SetConfig(g_config);

  auto engine =
      mozc::Engine::CreateEngine(std::make_unique<const mozc::oss::OssDataManager>()).value();
  // "user_words": [[reading, word], ...] are in the user dictionary (nouns),
  // in this temporary profile only.
  if (NSArray *words = scenario[@"user_words"]) {
    auto &dictionary = engine->GetModulesForTesting().GetUserDictionary();
    dictionary.WaitForReloader();
    mozc::user_dictionary::UserDictionaryStorage storage;
    auto *registered = storage.add_dictionaries();
    registered->set_id(1);
    registered->set_name("LiveEditor");
    for (NSArray *word in words) {
      auto *entry = registered->add_entries();
      entry->set_key(Str(word[0]));
      entry->set_value(Str(word[1]));
      entry->set_pos(mozc::user_dictionary::UserDictionary::NOUN);
    }
    Expect(dictionary.Load(storage), "user words are in the user dictionary");
  }
  auto handler = std::make_unique<mozc::SessionHandler>(std::move(engine));
  auto session = handler->NewSession();
  auto table = std::make_shared<mozc::composer::Table>();
  table->InitializeWithRequestAndConfig({}, g_config);
  session->SetTable(table);
  session->SetConfig(g_config);

  const double width = scenario[@"width"] ? [scenario[@"width"] doubleValue] : 660;
  g_host = [[QAHostWindow alloc] initWithContentRect:NSMakeRect(0, 0, width + 40, 300)
                                           styleMask:g_manual ? NSWindowStyleMaskTitled |
                                                                    NSWindowStyleMaskClosable |
                                                                    NSWindowStyleMaskMiniaturizable |
                                                                    NSWindowStyleMaskResizable
                                                              : NSWindowStyleMaskTitled
                                             backing:NSBackingStoreBuffered
                                               defer:NO];
  if (g_manual) {
    [g_host center];
  } else if (NSScreen *screen = VirtualScreen()) {
    // On the virtual display nobody looks at: the person's screens show
    // nothing of the run.
    const NSRect visible = screen.visibleFrame;
    [g_host setFrameTopLeftPoint:NSMakePoint(NSMinX(visible) + 40, NSMaxY(visible) - 40)];
    g_log << "on the virtual display " << g_display << " " << RectText(screen.frame) << std::endl;
  } else {
    g_log << g_off_display << "; on the screen with the menu bar" << std::endl;
    // In the top-right corner of the screen with the menu bar, out of the
    // way of the work on the Mac. The top leaves room under the composition
    // for the panel.
    const NSRect visible = NSScreen.screens.firstObject.visibleFrame;
    [g_host setFrameTopLeftPoint:NSMakePoint(NSMaxX(visible) - NSWidth(g_host.frame),
                                             NSMaxY(visible))];
  }
  g_host.title = NS("LiveEditor: " + name);
  g_editor = [[QAView alloc] initWithFrame:NSMakeRect(20, 20, width, 260)];
  g_editor.font = [NSFont fontWithName:@"HiraginoSans-W3" size:20];
  g_editor.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  g_editor.richText = NO;
  g_editor.automaticSpellingCorrectionEnabled = NO;
  g_editor.continuousSpellCheckingEnabled = NO;
  [g_host.contentView addSubview:g_editor];
  g_controller = [[MozcImkInputController alloc] initWithServer:nil delegate:nil client:g_editor];
  auto client = std::make_unique<DirectClient>(std::move(session));
  g_client = client.get();
  [g_controller setMozcClient:std::move(client)];
  [g_controller setRenderer:std::make_unique<ObservedRenderer>()];
  g_controller.mode = mozc::commands::HIRAGANA;
  [g_controller handleConfig];
  [NSApp finishLaunching];
  if (g_manual) {
    RunManual();
    StopScorer();
    return 0;
  }
  // An ordinary window behind the other apps' windows: the screenshots draw
  // the windows themselves, so nothing needs to be in front. A scenario
  // reopens the editor each time, and bringing it forward would cover the
  // corner again and again.
  [g_host orderBack:nil];
  [g_host makeFirstResponder:g_editor];
  Settle(.4);

  @try {
    RunSteps(scenario[@"steps"]);
  } @catch (NSException *e) {
    Expect(false, "exception " + Str(e.description));
  }
  Expect(g_sent == g_delivered, "every posted key reached the editor",
         std::to_string(g_delivered) + "/" + std::to_string(g_sent));
  Expect(g_became_key.empty(), "no window took the keyboard", Join(g_became_key));
  Expect(g_became_active == 0, "the editor never became the active app",
         std::to_string(g_became_active) + " times");
  if (g_foreign_keys)
    g_log << "ignored " << g_foreign_keys << " key events from the keyboard" << std::endl;
  [g_host orderOut:nil];

  // "known_issue": the listed expectations are known to fail today. They are
  // reported as KNOWN, and as FIXED once they pass, so the entry can go.
  const auto known = Strings(scenario[@"known_issue"][@"checks"]);
  auto is_known = [&](const Check &c) {
    return std::any_of(known.begin(), known.end(),
                       [&](const std::string &k) { return c.what.find(k) != std::string::npos; });
  };
  bool failed = false, known_failed = false, known_seen = false;
  for (const auto &c : g_checks) {
    if (is_known(c)) {
      known_seen = true;
      known_failed = known_failed || !c.ok;
    } else {
      failed = failed || !c.ok;
    }
  }
  const std::string status = failed         ? "FAIL"
                             : known_failed ? "KNOWN"
                             : known_seen   ? "FIXED"
                                            : "PASS";
  StopScorer();
  g_log << "RESULT " << status << " keys=" << g_sent << std::endl;
  WriteJson(name, status, Str(scenario[@"known_issue"][@"why"]));
  return failed ? 1 : 0;
}

std::string Flag(int argc, char **argv, const std::string &name) {
  const std::string prefix = "--" + name + "=";
  for (int i = 1; i < argc; ++i) {
    const std::string a = argv[i];
    if (a.starts_with(prefix)) return a.substr(prefix.size());
  }
  return "";
}

// Puts the virtual display diagonally off a corner of the main display,
// touching it at that point only, where no other display is, so the pointer
// can hardly cross into it. Only for as long as this process runs
// (kCGConfigureForAppOnly): the arrangement in System Settings is not
// changed. macOS may move it to an edge instead; where it ends up is printed.
void PlaceAtCorner(CGDirectDisplayID virtual_id, const CGDirectDisplayID *ids, uint32_t count) {
  const CGRect main = CGDisplayBounds(CGMainDisplayID());
  const CGRect own = CGDisplayBounds(virtual_id);
  const CGPoint corners[] = {
      {CGRectGetMaxX(main), CGRectGetMaxY(main)},                    // bottom right
      {CGRectGetMinX(main) - own.size.width, CGRectGetMaxY(main)},   // bottom left
      {CGRectGetMaxX(main), CGRectGetMinY(main) - own.size.height},  // top right
      {CGRectGetMinX(main) - own.size.width, CGRectGetMinY(main) - own.size.height},
  };
  // Shares a stretch of edge (or more) with another display: the pointer
  // could cross between them.
  const auto touches_another = [&](const CGRect &r) {
    for (uint32_t i = 0; i < count; ++i) {
      if (ids[i] == virtual_id) continue;
      const CGRect other = CGDisplayBounds(ids[i]);
      const CGRect wide = CGRectInset(r, -1, 0), tall = CGRectInset(r, 0, -1);
      if (CGRectGetHeight(CGRectIntersection(wide, other)) > 0 ||
          CGRectGetWidth(CGRectIntersection(tall, other)) > 0)
        return true;
    }
    return false;
  };
  std::string note;
  for (const CGPoint &origin : corners) {
    if (touches_another({origin, own.size})) continue;
    CGDisplayConfigRef config;
    if (CGBeginDisplayConfiguration(&config) != kCGErrorSuccess) {
      note = "; could not arrange the displays";
    } else {
      CGConfigureDisplayOrigin(config, virtual_id, static_cast<int32_t>(origin.x),
                               static_cast<int32_t>(origin.y));
      if (CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly) != kCGErrorSuccess)
        note = "; could not arrange the displays";
    }
    break;
  }
  const CGRect placed = CGDisplayBounds(virtual_id);
  std::cout << "(virtual display at " << placed.origin.x << "," << placed.origin.y << ", "
            << (touches_another(placed) ? "beside another display: the pointer can reach it"
                                        : "off a corner: the pointer cannot reach it")
            << note << ")" << std::endl;
}

// Makes a display that is not shown anywhere, for the scenarios' windows, and
// returns it (nil if this macOS cannot). It lasts while the returned object
// does; the window server also removes it when this process ends, crash
// included. Its size and scale are the main screen's, so the panel is placed
// as on a real screen. Its place among the screens is left to macOS and is
// not stored.
CGVirtualDisplay *MakeVirtualDisplay(std::string *why) {
  Class descriptor_class = NSClassFromString(@"CGVirtualDisplayDescriptor");
  Class display_class = NSClassFromString(@"CGVirtualDisplay");
  Class settings_class = NSClassFromString(@"CGVirtualDisplaySettings");
  Class mode_class = NSClassFromString(@"CGVirtualDisplayMode");
  if (!descriptor_class || !display_class || !settings_class || !mode_class) {
    *why = "this macOS has no virtual displays";
    return nil;
  }
  const CGDirectDisplayID main_display = CGMainDisplayID();
  const size_t width = CGDisplayPixelsWide(main_display);    // points
  const size_t height = CGDisplayPixelsHigh(main_display);
  CGDisplayModeRef main_mode = CGDisplayCopyDisplayMode(main_display);
  const bool hidpi = main_mode && CGDisplayModeGetPixelWidth(main_mode) > width;
  if (main_mode) CGDisplayModeRelease(main_mode);
  const unsigned scale = hidpi ? 2 : 1;

  CGVirtualDisplayDescriptor *descriptor = [descriptor_class new];
  descriptor.queue = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
  descriptor.name = @"Titiq LiveEditor";
  descriptor.maxPixelsWide = static_cast<unsigned>(width * scale);
  descriptor.maxPixelsHigh = static_cast<unsigned>(height * scale);
  descriptor.sizeInMillimeters = CGDisplayScreenSize(main_display);
  descriptor.serialNum = static_cast<unsigned>(getpid());
  descriptor.productID = 0x7171;
  descriptor.vendorID = 0xF0F0;
  CGVirtualDisplay *display = [[display_class alloc] initWithDescriptor:descriptor];
  if (!display) {
    *why = "the virtual display was refused";
    return nil;
  }
  CGVirtualDisplaySettings *settings = [settings_class new];
  settings.hiDPI = hidpi ? 1 : 0;
  settings.modes = @[ [[mode_class alloc] initWithWidth:width height:height refreshRate:60] ];
  if (![display applySettings:settings]) {
    *why = "the virtual display took no mode";
    return nil;
  }
  // The window server lists it a moment later.
  CGDirectDisplayID ids[32];
  uint32_t count = 0;
  for (int i = 0; i < 40; ++i) {
    CGGetActiveDisplayList(32, ids, &count);
    if (std::find(ids, ids + count, display.displayID) != ids + count) break;
    count = 0;
    usleep(50000);
  }
  if (count == 0) {
    *why = "the virtual display did not appear";
    return nil;
  }
  PlaceAtCorner(display.displayID, ids, count);
  return display;
}

}  // namespace

int main(int argc, char **argv) {
  @autoreleasepool {
    const std::string scenarios_path = Flag(argc, argv, "scenarios");
    const std::string out = Flag(argc, argv, "out");
    const std::string only = Flag(argc, argv, "only");
    const bool child = !Flag(argc, argv, "child").empty();
    g_display = static_cast<CGDirectDisplayID>(std::strtoul(Flag(argc, argv, "display").c_str(),
                                                            nullptr, 10));
    g_zenz_runtime = Flag(argc, argv, "zenz_runtime");
    g_trace = !Flag(argc, argv, "trace").empty();
    if (!g_zenz_runtime.empty()) {
      // The converter sends text only to this scorer (see
      // session/zenz_client_factory.cc). Child processes inherit it.
      setenv("TITIQ_VERIFY_ZENZ_SCORER",
             fs::absolute(fs::path(g_zenz_runtime) / "titiq_zenz_scorer").c_str(), 1);
    }
    // --jobs=N runs up to N scenarios side by side (1 to 8, default 1).
    const std::string jobs_flag = Flag(argc, argv, "jobs");
    const int jobs = jobs_flag.empty() ? 1 : std::atoi(jobs_flag.c_str());
    // --manual=1 opens the editor for typing by hand. --config=name=0,name=1
    // sets the same names as a scenario's "config"; Zenz is on unless turned
    // off there.
    g_manual = !Flag(argc, argv, "manual").empty();
    if (g_manual && !out.empty()) {
      NSMutableDictionary *config =
          [@{@"zenz" : @YES} mutableCopy];
      for (NSString *pair in [NS(Flag(argc, argv, "config")) componentsSeparatedByString:@","]) {
        NSArray<NSString *> *kv = [pair componentsSeparatedByString:@"="];
        if (kv.count == 2) config[kv[0]] = @(kv[1].boolValue);
      }
      return RunScenario(@{
        @"name" : @"manual",
        @"description" : @"typed by hand",
        @"requires" : @[ @"zenz" ],
        @"config" : config
      },
                         fs::path(out));
    }
    if (scenarios_path.empty() || out.empty() || jobs < 1 || jobs > 8) {
      std::cerr << "usage: live_editor_qa --scenarios=<file.json> --out=<dir> [--only=a,b]"
                << " [--jobs=1..8]\n"
                << "       live_editor_qa --manual=1 --out=<new dir> [--config=name=0,...]"
                << " [--zenz_runtime=<dir>]" << std::endl;
      return 2;
    }
    NSData *data = [NSData dataWithContentsOfFile:NS(scenarios_path)];
    NSError *error = nil;
    NSArray *scenarios =
        data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&error] : nil;
    if (![scenarios isKindOfClass:NSArray.class]) {
      std::cerr << "cannot read " << scenarios_path << ": " << Str(error.description) << std::endl;
      return 2;
    }
    // "variants": {"suggest_off": {"suggest": false}, ...} runs the same steps
    // and expectations once per configuration, as <name>.<variant>.
    NSMutableArray *expanded = [NSMutableArray array];
    for (NSDictionary *s in scenarios) {
      NSDictionary *variants = s[@"variants"];
      if (![variants isKindOfClass:NSDictionary.class]) {
        [expanded addObject:s];
        continue;
      }
      for (NSString *variant in [variants.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSMutableDictionary *copy = [s mutableCopy];
        NSMutableDictionary *config =
            [NSMutableDictionary dictionaryWithDictionary:s[@"config"] ?: @{}];
        [config addEntriesFromDictionary:variants[variant]];
        copy[@"config"] = config;
        copy[@"name"] = [NSString stringWithFormat:@"%@.%@", s[@"name"], variant];
        [copy removeObjectForKey:@"variants"];
        [expanded addObject:copy];
      }
    }
    scenarios = expanded;
    std::vector<std::string> selected;
    for (NSString *s in [NS(only) componentsSeparatedByString:@","]) {
      if (s.length) selected.push_back(Str(s));
    }
    auto wanted = [&](NSDictionary *s) {
      const std::string name = Str(s[@"name"]);
      return selected.empty() ||
             std::any_of(selected.begin(), selected.end(), [&](const std::string &n) {
               return n == name || name.starts_with(n + ".");
             });
    };

    if (child) {
      for (NSDictionary *s in scenarios) {
        if (wanted(s)) return RunScenario(s, fs::path(out) / Str(s[@"name"]));
      }
      return 2;
    }

    std::vector<std::string> names;
    for (NSDictionary *s in scenarios) {
      if (wanted(s)) names.push_back(Str(s[@"name"]));
    }
    if (names.empty()) {
      std::cerr << "no scenario matches --only=" << only << std::endl;
      return 2;
    }

    // The scenarios' windows go to a display of their own, which no one
    // sees, for as long as this process runs. Static, so it lasts until the
    // process ends.
    static CGVirtualDisplay *virtual_display = nil;
    {
      std::string why;
      virtual_display = MakeVirtualDisplay(&why);
      if (virtual_display) {
        g_display = virtual_display.displayID;
      } else {
        std::cout << "(" << why << "; windows on the screen with the menu bar, behind other windows)"
                  << std::endl;
      }
    }

    // One process per scenario: each gets a fresh engine and profile. With
    // --jobs, each slot also gets its own Zenz scorer (see
    // zenz/zenz_unix_socket_path.cc).
    const auto launch = [&](const std::string &name, int slot) {
      NSTask *task = [NSTask new];
      task.executableURL = [NSURL fileURLWithPath:NS(fs::absolute(argv[0]).string())];
      task.arguments = @[
        NS("--scenarios=" + scenarios_path), NS("--out=" + out), NS("--only=" + name), @"--child=1",
        NS("--zenz_runtime=" + g_zenz_runtime), NS(std::string("--trace=") + (g_trace ? "1" : "")),
        NS("--display=" + std::to_string(g_display))
      ];
      if (slot >= 0) {
        NSMutableDictionary *env = [NSProcessInfo.processInfo.environment mutableCopy];
        env[@"TITIQ_VERIFY_ZENZ_SLOT"] = NS(std::to_string(slot));
        task.environment = env;
      }
      task.standardError = [NSFileHandle fileHandleWithNullDevice];
      [task launchAndReturnError:nil];
      return task;
    };
    const auto read_result = [&](const std::string &name) -> NSDictionary * {
      NSData *json =
          [NSData dataWithContentsOfFile:NS((fs::path(out) / name / "result.json").string())];
      return json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:nil] : nil;
    };
    int failed = 0, off_display = 0;
    const auto report = [&](const std::string &name, NSTask *task, const std::string &note) {
      NSDictionary *result = read_result(name);
      if ([result[@"off_display"] length]) ++off_display;
      const std::string status = result ? Str(result[@"status"]) : "FAIL";
      if (status == "FAIL") ++failed;
      std::cout << status << " " << name << note;
      if (!result) std::cout << "  (crashed, exit " << task.terminationStatus << ")";
      for (NSDictionary *c in result[@"checks"]) {
        if (![c[@"ok"] boolValue] && status != "KNOWN")
          std::cout << "\n    want: " << Str(c[@"what"]) << "\n    got:  " << Str(c[@"detail"]);
      }
      if (status == "SKIP" || status == "KNOWN")
        std::cout << "  (" << Str(result[@"reason"]) << ")";
      if (status == "FIXED") std::cout << "  (the known issue no longer shows; remove known_issue)";
      std::cout << std::endl;
    };

    const int count = static_cast<int>(names.size());
    if (jobs == 1) {
      for (const std::string &name : names) {
        NSTask *task = launch(name, -1);
        [task waitUntilExit];
        report(name, task, "");
      }
    } else {
      // Results are printed as scenarios finish, so the order varies.
      std::vector<NSTask *> running(jobs, nil);
      std::vector<std::string> running_name(jobs);
      // Side-by-side runs share the CPU, which can make a timing check fail
      // that passes alone. Such scenarios run again, one at a time.
      std::vector<std::string> again;
      size_t next = 0;
      int active = 0;
      while (next < names.size() || active > 0) {
        for (int slot = 0; slot < jobs; ++slot) {
          if (running[slot] && !running[slot].isRunning) {
            const std::string name = running_name[slot];
            NSDictionary *result = read_result(name);
            if (!result || Str(result[@"status"]) == "FAIL") {
              again.push_back(name);
            } else {
              report(name, running[slot], "");
            }
            running[slot] = nil;
            --active;
          }
          if (!running[slot] && next < names.size()) {
            running_name[slot] = names[next++];
            running[slot] = launch(running_name[slot], slot);
            ++active;
          }
        }
        usleep(20 * 1000);
      }
      for (const std::string &name : again) {
        // RunScenario refuses to reuse a folder; keep the first try beside it.
        std::error_code ec;
        fs::rename(fs::path(out) / name, fs::path(out) / (name + ".first_try"), ec);
        NSTask *task = launch(name, -1);
        [task waitUntilExit];
        report(name, task, "  (run again alone)");
      }
    }
    if (g_display && off_display)
      std::cout << "(" << off_display << " scenario(s) ran on the screen with the menu bar instead"
                << " of the virtual display; see their result.log)" << std::endl;
    return failed ? 1 : 0;
  }
}
