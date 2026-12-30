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
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "base/clock.h"
#include "base/mac/mac_process.h"
#include "base/mac/verify_parent.h"
#include "base/system_util.h"
#include "client/client.h"
#include "composer/table.h"
#include "config/config_handler.h"
#include "data_manager/oss/oss_data_manager.h"
#include "engine/engine.h"
#include "mac/live_editor_run.h"
#include "mac/renderer_receiver.h"
#include "mac/swift_input/IMKController.h"
#include "protocol/renderer_command.pb.h"
#include "renderer/mac/CandidateController.h"
#include "renderer/mac/PanelOrder.h"
#include "renderer/mac/live_reading.h"
#include "renderer/mac/mac_candidate_interaction.h"
#include "renderer/renderer_style_config.h"
#include "protocol/user_dictionary_storage.pb.h"
#include "session/session.h"
#include "session/session_handler.h"
#include "session/zenz_client_factory.h"
#include "session/zenz_test_peer.h"
#include "zenz/zenz_unix_socket_path.h"

#ifndef TITIQ_VERIFY_INSTANCE
// Without the switch this process would share names with the installed IME
// (Zenz scorer socket and runtime, logs). Build it with
// --define=TITIQ_VERIFY_INSTANCE=1, as tools/titiq_verify/verify.zsh does.
#error live_editor_qa must be built with --define=TITIQ_VERIFY_INSTANCE=1
#endif  // TITIQ_VERIFY_INSTANCE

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
using mozc::mac::live_editor::Attempt;
using mozc::mac::live_editor::kSafetyStop;
using mozc::mac::live_editor::ScenarioQueue;

std::ofstream g_log;
fs::path g_dir;
NSWindow *g_host;
// Back to front within a level. Only automatic, detached runs use this set.
NSMutableOrderedSet<NSWindow *> *g_drawn_windows;
int g_sent = 0, g_delivered = 0;
struct UntilRun {
  int presses;
  std::string shown;
};
std::vector<UntilRun> g_until_runs;
// Keys the controller finished handling.
int g_handled = 0;

// The engine's clock: real time, moved on by "wait" without waiting. What
// the engine dates (learning, in whole seconds) then sees that much time
// pass, as it did when "wait" slept; the worker still waits on real time.
class SteppedClock final : public mozc::ClockInterface {
 public:
  absl::Time GetAbslTime() override { return absl::Now() + absl::Nanoseconds(ahead_.load()); }
  absl::TimeZone GetTimeZone() override { return absl::LocalTimeZone(); }
  void Advance(double seconds) { ahead_ += static_cast<int64_t>(seconds * 1e9); }

 private:
  std::atomic<int64_t> ahead_{0};
};
SteppedClock g_clock;
MozcImkInputController *g_controller;
// As in main.mm: what the renderer sends back (a click, a menu choice) comes
// to the input method through this receiver.
RendererReceiver *g_receiver;
RendererCommand g_last;
mozc::config::Config g_config;

struct Check {
  std::string what;
  bool ok;
  std::string detail;
  // One of the scenario's own comparisons, made in full (RunChecks): only
  // these may be a known issue.
  bool own = false;
  // A mistake in the scenario itself (DefinitionError).
  bool mistake = false;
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

  // Only decisions reached after verification prove that there was an answer.
  // A new skip or failure must fail closed. See also session_matrix.py.
  bool Answered() const {
    return debug == "zenz_live_fixed" || debug == "zenz_verify_space_fixed" ||
           debug == "zenz_verify_mozc_stands" || debug == "zenz_verify_turned_down" ||
           debug == "zenz_verify_user_word_changed" || debug == "reading_correction_not_preserved" ||
           debug == "candidate_only_english_requires_explicit_selection" ||
           debug.starts_with("key_privacy_") || debug.starts_with("value_privacy_");
  }
};
ZenzState g_zenz;
// DirectClient and the host share one scenario in this process.
int g_correction_polls = 0;

void NoteZenz(const mozc::commands::Output &output, bool callback) {
  if (callback && !output.zenz_live_correction_pending() &&
      !output.has_zenz_live_correction_debug()) {
    g_log << "  (a late Zenz callback shows the same text; Zenz's answer stays)" << std::endl;
    return;
  }
  g_zenz.pending = output.zenz_live_correction_pending();
  g_zenz.debug = output.zenz_live_correction_debug();
}

// #293: a scenario's "hold_zenz" holds the real Zenz answer for one reading
// (the first successful check of it) until the next SEND_KEY reaches the
// session, so that key is typed while the check is in progress. The session
// still ends a check at its own limit (kZenzLiveHoldMaxMsec, real time):
// a hold that outlasts it is cancelled and the scenario fails. Shared between
// the main thread and the Zenz worker: only under `mutex`. The first end
// stays.
struct ZenzHold {
  // kKey: a key arrived while the session still showed the check pending.
  // kLate: a key arrived, but the session had already given the check up.
  enum class End { kNone, kKey, kLate, kCancel };
  std::mutex mutex;
  std::condition_variable wake;
  std::string reading;  // Armed while not empty and nothing has ended it.
  bool holding = false;
  End end = End::kNone;

  // False when an answer is still held: a second hold would leave it.
  bool Arm(std::string value) {
    std::lock_guard lock(mutex);
    if (holding) return false;
    reading = std::move(value);
    end = End::kNone;
    return true;
  }
  void Finish(End how) {
    if (!holding) return;
    holding = false;
    end = how;
    reading.clear();
    wake.notify_all();
  }
  // The next key is on its way into the session: let the answer go after
  // it. Only a held answer counts.
  void KeyArrives(bool pending) {
    std::lock_guard lock(mutex);
    Finish(pending ? End::kKey : End::kLate);
  }
  bool Holding() {
    std::lock_guard lock(mutex);
    return holding;
  }
  End Ended() {
    std::lock_guard lock(mutex);
    return end;
  }
};
ZenzHold g_hold;

class DirectClient : public mozc::client::Client {
 public:
  explicit DirectClient(std::unique_ptr<mozc::session::Session> s) : session_(std::move(s)) {}
  // The session already exists in this process. Do not probe a server in
  // the isolated profile or defer the key waiting for it to start.
  bool EnsureConnection() override { return true; }
  void set_client_capability(const mozc::commands::Capability &capability) override {
    session_->set_client_capability(capability);
  }
  bool SendKeyWithContext(const mozc::commands::KeyEvent &key,
                          const mozc::commands::Context &context,
                          mozc::commands::Output *output) override {
    mozc::commands::Command c;
    c.mutable_input()->set_type(mozc::commands::Input::SEND_KEY);
    *c.mutable_input()->mutable_key() = key;
    *c.mutable_input()->mutable_context() = context;
    // Here, not after the controller returns: a commit waits in SendKey for
    // the very answer the hold keeps.
    g_hold.KeyArrives(g_zenz.pending);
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
    const bool ok = mozc::SessionHandler::TestKeyForSession(*session_, &c);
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
    if (command.type() == mozc::commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION) {
      ++g_correction_polls;
    }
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

constexpr char kInputController[] = "swift";
// LiveEditor starts one controller per scenario process. Install its local
// session before the Swift bridge is constructed, never a server client.
class EditorClientFactory final : public mozc::client::ClientFactoryInterface {
 public:
  std::unique_ptr<mozc::client::ClientInterface> NewClient() override {
    return std::move(next);
  }
  std::unique_ptr<DirectClient> next;
};

// Records every command the controller sends to the renderer.
class ObservedRenderer : public mozc::renderer::mac::CandidateController {
 public:
  bool ExecCommand(const RendererCommand &command) override {
    g_last = command;
    // As the renderer server does: the style follows the config and the
    // appearance (light or dark) at each update.
    if (command.type() == RendererCommand::UPDATE) {
      mozc::renderer::UpdateRendererStyleFromConfig();
    }
    return CandidateController::ExecCommand(command);
  }
};

// A client can withhold text while still reporting its document length.
// A zero length also disables delayed live corrections (#548).
enum class DocumentAnswer { kText, kLengthOnly, kSilent };
static DocumentAnswer g_document_answer = DocumentAnswer::kText;

// "client_window_level" in a scenario: how the editor answers windowLevel
// (IMKTextInput). By default it does not answer, as a client that does not
// implement it.
enum class LevelAnswer { kNone, kLevel, kThrow };
static LevelAnswer g_level_answer = LevelAnswer::kNone;
static int32_t g_client_level = 0;

// --manual: the editor takes the keys typed into it (see RunManual).
static bool g_manual = false;

// Every composition the app was given since the last check, to tell what
// was shown on the way and not only at the end.
std::vector<std::string> g_marked_seen;

// "host" in a scenario's config: the field reports itself to the input method
// as Chrome 158 did on a disposable Mac (#435), one difference at a time over
// a page that holds the true text. Words separated by spaces:
//   access  none of the differences, only the separate field (the control)
//   length  the document length is always 0
//   caret   after a commit the selection is the caret the commit left, even
//           when the same key set a new mark behind it
//   ended   with no mark, both parts of the marked range are NSNotFound
//   text    text is read from a copy the page sends with a commit: never a
//           composition, for which the answer is nil at {0, 0}
//   synced  with text: the page also sends its text and caret after each key.
//           Not recorded: assumed, for the pages where the letters go on
//   late    with synced: what a key sends arrives after the next key
//   place   a mark is reported from a copy of the caret, which starts at 0
//           and catches up at the key after a commit; so is the selection
//           after the first write of a word
struct HostModel {
  bool on = false, length = false, caret = false, ended = false, text = false, synced = false,
       late = false, place = false;
};
static HostModel g_host_model;

@interface QAView : NSTextView
@end

// The field as the input method sees it. Every write reaches the page (the
// editor) at once; only what is reported differs.
@interface QAHostField : NSObject
- (instancetype)initWithPage:(QAView *)page;
- (void)keyEnded:(BOOL)handled;
- (void)leaveField:(BOOL)kept;
- (void)changePage:(NSString *)text;
@property(nonatomic, readonly) BOOL pageUntouched;
- (void)leaveApplication;
- (void)returnToApplication;
@end
static QAHostField *g_host_field;

@implementation QAView
- (BOOL)respondsToSelector:(SEL)selector {
  if (selector == @selector(windowLevel)) return g_level_answer != LevelAnswer::kNone;
  return [super respondsToSelector:selector];
}
- (CGWindowLevel)windowLevel {
  if (g_level_answer == LevelAnswer::kThrow) {
    [NSException raise:NSInternalInconsistencyException format:@"windowLevel"];
  }
  return g_client_level;
}
- (void)keyDown:(NSEvent *)event {
  ++g_delivered;
  if (g_manual) g_log << "key " << event.keyCode << std::endl;
  const id client = g_host_field ?: (id)self;
  const bool taken = [g_controller handleEvent:event client:client];
  if (g_host_field) g_log << "  key taken=" << taken << std::endl;
  if (!taken) [super keyDown:event];
  [g_host_field keyEnded:!taken];
  ++g_handled;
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
- (void)overrideKeyboardWithKeyboardNamed:(NSString *)name {
  // The synthetic event carries its own characters. Never change the host layout.
}
- (NSUInteger)length {
  return g_document_answer == DocumentAnswer::kSilent ? 0 : self.string.length;
}
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
  if (g_document_answer != DocumentAnswer::kText) return nil;
  return [self.textStorage attributedSubstringFromRange:range];
}
- (NSString *)stringFromRange:(NSRange)range actualRange:(NSRange *)actual {
  if (g_document_answer != DocumentAnswer::kText) return nil;
  NSAttributedString *text = [self.textStorage attributedSubstringFromRange:range];
  if (text && actual) *actual = range;
  return text.string;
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
@implementation QAHostField {
  QAView *page_;
  // What the browser holds of the page, and what is still on its way.
  NSString *text_, *next_text_;
  NSRange caret_, next_caret_;
  NSString *committed_;  // By the key being handled.
  NSRange committed_caret_;
  BOOL caret_held_;
  NSRange kept_mark_;
  // With `place`: the browser's copy of the caret, and the writes of the word.
  NSUInteger copy_, writes_;
  BOOL lagging_;
  BOOL away_;
}
- (instancetype)initWithPage:(QAView *)page {
  if ((self = [super init])) {
    page_ = page;
    kept_mark_ = NSMakeRange(NSNotFound, 0);
    text_ = [page.string copy];
  }
  return self;
}
// After a key. `handled`: the page took the key itself.
- (void)keyEnded:(BOOL)handled {
  if (lagging_) {
    copy_ = page_.selectedRange.location;
    lagging_ = NO;
  }
  if (committed_) {
    text_ = committed_;
    caret_ = committed_caret_;
    caret_held_ = g_host_model.caret;
    committed_ = nil;
  }
  if (next_text_) {
    text_ = next_text_;
    caret_ = next_caret_;
    next_text_ = nil;
  }
  if (!handled && !g_host_model.synced) return;
  if (g_host_model.late && !handled) {
    next_text_ = [page_.string copy];
    next_caret_ = page_.selectedRange;
    return;
  }
  text_ = [page_.string copy];
  caret_held_ = NO;
}
// A script changes the page without updating the browser's reported
// selection, mark or text copy (#548). Both writing methods clear kept_mark_.
- (void)changePage:(NSString *)text {
  kept_mark_ = page_.markedRange;
  caret_ = page_.selectedRange;
  caret_held_ = YES;
  [page_ unmarkText];
  page_.string = text;
  page_.selectedRange = NSMakeRange(text.length, 0);
}
- (BOOL)pageUntouched {
  // NSTextView can report {0, 0} after unmarkText. The copy must still
  // name the old nonempty mark, while the actual page has no composition.
  return kept_mark_.length > 0 && !page_.hasMarkedText && page_.markedRange.length == 0;
}
// Another field of the same page. The page ends the composition itself; the
// browser drops its mark too, unless `kept`.
- (void)leaveField:(BOOL)kept {
  kept_mark_ = kept ? page_.markedRange : NSMakeRange(NSNotFound, 0);
  [page_ unmarkText];
  g_log << "  left field with \"" << Str(page_.string) << "\"" << std::endl;
  page_.string = @"";
  text_ = @"";
  next_text_ = nil;
  caret_held_ = NO;
}
// Another application comes to the front, and this one again. The page ends
// the composition and keeps its text; the browser goes on reporting the mark
// until the next write, with no selection while it is away and without an
// answer for the text (VM trace of Chrome, 2026-12-24).
- (void)leaveApplication {
  const NSRange mark = self.markedRange, caret = self.selectedRange;
  if (mark.length > 0) kept_mark_ = mark;
  if (g_host_model.place && writes_ == 1) {
    caret_ = caret;
    caret_held_ = YES;
  }
  [page_ unmarkText];
  away_ = YES;
}
- (void)returnToApplication {
  away_ = NO;
}
- (NSString *)bundleIdentifier {
  return page_.bundleIdentifier;
}
- (void)selectInputMode:(NSString *)mode {
  [page_ selectInputMode:mode];
}
- (void)overrideKeyboardWithKeyboardNamed:(NSString *)name {
}
- (NSArray *)validAttributesForMarkedText {
  return page_.validAttributesForMarkedText;
}
// Chrome answers yes (replacement supported=1 in its trace).
- (BOOL)supportsProperty:(TSMDocumentPropertyTag)property {
  return property == kTSMDocumentSupportDocumentAccessPropertyTag;
}
- (NSInteger)length {
  return g_host_model.length ? 0 : page_.string.length;
}
- (NSRange)markedRange {
  const bool kept = kept_mark_.location != NSNotFound;
  NSRange range = kept ? kept_mark_ : page_.markedRange;
  if (g_host_model.place && !kept && range.length > 0) range.location = copy_;
  if (g_host_model.ended && range.length == 0) range = NSMakeRange(NSNotFound, NSNotFound);
  g_log << "  ? markedRange " << Str(NSStringFromRange(range)) << std::endl;
  return range;
}
- (NSRange)selectedRange {
  NSRange range = caret_held_ ? caret_ : page_.selectedRange;
  if (g_host_model.place && (lagging_ || writes_ == 0)) range = NSMakeRange(copy_, 0);
  if (g_host_model.place && writes_ == 1 && page_.markedRange.length > 0) {
    range.location = copy_ + (range.location - page_.markedRange.location);
  }
  if (away_) range = NSMakeRange(NSNotFound, NSNotFound);
  g_log << "  ? selectedRange " << Str(NSStringFromRange(range)) << std::endl;
  return range;
}
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
  NSString *text = [self stringFromRange:range actualRange:nullptr];
  return text ? [[NSAttributedString alloc] initWithString:text] : nil;
}
- (NSString *)stringFromRange:(NSRange)range actualRange:(NSRange *)actual {
  NSString *source = g_host_model.text ? text_ : page_.string;
  const NSRange got = NSIntersectionRange(range, NSMakeRange(0, source.length));
  NSString *text = got.length ? [source substringWithRange:got] : nil;
  if (actual) *actual = got;  // {0, 0} when nothing is there.
  g_log << "  ? string " << Str(NSStringFromRange(range)) << " -> "
        << (text ? "\"" + Str(text) + "\"" : std::string("nil")) << " "
        << Str(NSStringFromRange(got)) << std::endl;
  return text;
}
- (void)setMarkedText:(id)text selectionRange:(NSRange)r replacementRange:(NSRange)replacement {
  const NSUInteger finished = kept_mark_.location;
  caret_held_ = NO;
  kept_mark_ = NSMakeRange(NSNotFound, 0);
  [page_ setMarkedText:text selectionRange:r replacementRange:replacement];
  if (finished != NSNotFound) {
    // The browser still reports the mark the page finished: a write without a
    // place changes its length alone, so this word is reported from the old
    // start, and the caret is the real one (#504).
    copy_ = finished;
    writes_ = 1;
  }
  ++writes_;
  lagging_ = NO;
}
- (void)insertText:(id)text replacementRange:(NSRange)replacement {
  caret_held_ = NO;
  kept_mark_ = NSMakeRange(NSNotFound, 0);
  const NSUInteger before = page_.string.length - page_.markedRange.length;
  [page_ insertText:text replacementRange:replacement];
  // A word written once is thought to stand where its mark was reported.
  copy_ = writes_ == 1 ? copy_ + (page_.string.length - before) : page_.selectedRange.location;
  writes_ = 0;
  lagging_ = YES;
  // Chrome puts the text into its own copy at once.
  text_ = committed_ = [page_.string copy];
  committed_caret_ = page_.selectedRange;
}
- (NSDictionary *)attributesForCharacterIndex:(NSInteger)index lineHeightRectangle:(NSRect *)rect {
  return [page_ attributesForCharacterIndex:index lineHeightRectangle:rect];
}
@end

@interface QAHostWindow : NSWindow
@end

@implementation QAHostWindow
- (BOOL)canBecomeKeyWindow {
  return g_manual && [super canBecomeKeyWindow];
}
// A scenario's window stays where it is put, off every display (see
// PlaceOffDisplays); AppKit would otherwise move it onto a screen.
- (NSRect)constrainFrameRect:(NSRect)frame toScreen:(NSScreen *)screen {
  return g_manual ? [super constrainFrameRect:frame toScreen:screen] : frame;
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

// A scenario's windows go where no display is, so that nothing of a run
// shows on the person's screens and the pointer cannot reach it: an area the
// size of the screen with the menu bar, to the right of every display. The
// renderer is told it is the only screen (SetScreensForTesting); nothing of
// the Mac's display arrangement changes. Empty in --manual.
mozc::renderer::mac::ScreenArea g_off_displays = {NSZeroRect, NSZeroRect};
// Room between the rightmost display and the area, for shadows and panels
// that reach past the area's edge.
constexpr CGFloat kOffDisplaysGap = 2000;

void PlaceOffDisplays() {
  NSScreen *const main = NSScreen.screens.firstObject;
  CGFloat right = 0;
  for (NSScreen *screen in NSScreen.screens) right = std::max(right, NSMaxX(screen.frame));
  const CGFloat dx = right + kOffDisplaysGap - NSMinX(main.frame);
  g_off_displays = {NSOffsetRect(main.frame, dx, 0), NSOffsetRect(main.visibleFrame, dx, 0)};
  mozc::renderer::mac::SetScreensForTesting({g_off_displays});
}

// A child publishes the stop before the scorer shuts down or result.json
// is written. The marker belongs to one run, alongside its scenario folders.
fs::path g_stop_marker;
bool SafetyStopRequested() {
  std::error_code ec;
  return fs::exists(g_stop_marker, ec) || ec;
}

bool g_unsafe = false;
bool g_cancelled = false;
std::vector<std::string> g_shown;

// Window numbers and bounds need no screen recording permission.
void CheckWindowServer() {
  CGDirectDisplayID ids[32];
  uint32_t count = 0;
  if (CGGetActiveDisplayList(32, ids, &count) != kCGErrorSuccess || !count) {
    g_shown.push_back("cannot check active displays");
    return;
  }
  CFArrayRef list =
      CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
  if (!list) {
    g_shown.push_back("cannot check window list");
    return;
  }
  for (NSDictionary *w in (__bridge NSArray *)list) {
    if ([w[(id)kCGWindowOwnerPID] intValue] != getpid()) continue;
    CGRect bounds;
    if (!CGRectMakeWithDictionaryRepresentation(
            (__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &bounds) ||
        CGRectIsEmpty(bounds))
      continue;
    for (uint32_t i = 0; i < count; ++i) {
      if (!CGRectIntersectsRect(bounds, CGDisplayBounds(ids[i]))) continue;
      g_shown.push_back("window " + std::to_string([w[(id)kCGWindowNumber] intValue]) + " " +
                        Str(NSStringFromRect(NSRectFromCGRect(bounds))) + " on display " +
                        std::to_string(ids[i]));
      break;
    }
  }
  CFRelease(list);
}

// Every check and screenshot uses the same order that the renderer requested.
// The safety check separately inspects real windows, including unexpected ones.
NSArray<NSWindow *> *DrawnWindows() {
  if (g_drawn_windows) return g_drawn_windows.array;
  NSMutableArray<NSWindow *> *visible = [NSMutableArray array];
  for (NSWindow *window in NSApp.windows) {
    if (window.isVisible) [visible addObject:window];
  }
  return visible;
}

void GuardWindows(bool force = false) {
  if (g_manual) return;
  static NSDate *last = nil;
  if (!force && last && -last.timeIntervalSinceNow < .1 &&
      g_became_key.empty() && g_became_active == 0)
    return;
  last = [NSDate date];

  // Check real windows independently of the renderer. Catch any new window
  // that bypasses detached ordering, even if it is still off all displays.
  if (g_drawn_windows) {
    for (NSWindow *w in NSApp.windows) {
      if (w.isVisible)
        g_shown.push_back("unexpected ordered window " + Str(NSStringFromClass(w.class)));
    }
  }
  for (NSWindow *w in DrawnWindows()) {
    for (NSScreen *screen in NSScreen.screens) {
      if (NSIntersectsRect(w.frame, screen.frame))
        g_shown.push_back("frame on a display " + Str(NSStringFromRect(w.frame)));
    }
  }
  CheckWindowServer();
  // A refused launch would have opened a real tool or browser (#282). Like a
  // shown window it is a safety failure: never retried, and it ends the run.
  if (const int refused = mozc::RefusedMacLaunches()) {
    g_shown.push_back("asked to open " + mozc::LastRefusedMacLaunch() + " (" +
                      std::to_string(refused) + " refused)");
  }
  g_unsafe = !g_shown.empty() || !g_became_key.empty() || g_became_active != 0;
  if (!g_unsafe && !SafetyStopRequested()) return;

  for (NSWindow *w in NSApp.windows) [w orderOut:nil];
  if (g_unsafe) {
    std::error_code ec;
    fs::create_directory(g_stop_marker, ec);
    g_log << "safety stop, all windows hidden:";
    for (const auto &w : g_shown) g_log << " " << w;
    if (ec) g_log << " could not notify other processes: " << ec.message();
    g_log << std::endl;
  } else {
    g_cancelled = true;
  }
  @throw [NSException exceptionWithName:@"LiveEditorStopped"
                                 reason:@"LiveEditor window safety stop"
                               userInfo:nil];
}

// Runs the event loop once: delivers a waiting event and what is due now.
void Pump() {
  NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                  untilDate:[NSDate dateWithTimeIntervalSinceNow:.005]
                                     inMode:NSDefaultRunLoopMode
                                    dequeue:YES];
  if (e) Dispatch(e);
  [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                         beforeDate:[NSDate dateWithTimeIntervalSinceNow:.001]];
  GuardWindows();
}

// A wait that ran out of time ends the scenario: a key still on its way
// must not reach the steps after it. The failure is already recorded.
NSString *const kSettleTimeout = @"LiveEditorSettleTimeout";
[[noreturn]] void StopAfterTimeout() {
  @throw [NSException exceptionWithName:kSettleTimeout reason:@"a wait ran out of time" userInfo:nil];
}

// Waits for facts, not for quiet time (#282 LiveEditor). Every posted key
// has been handled, then a marker runs on the same queue as the controller's
// deferred candidate update (the main queue). This says nothing about a timer
// due later, a Zenz reply or the panels' own delays (the info list); see
// SettleAll. Running out of time is a failure, never a settled state.
void SettleKeys(NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:4]) {
  while (g_handled != g_sent && deadline.timeIntervalSinceNow > 0) Pump();
  if (g_handled == g_sent) {
    __block bool reached = false;
    dispatch_async(dispatch_get_main_queue(), ^{ reached = true; });
    while (!reached && deadline.timeIntervalSinceNow > 0) Pump();
    if (reached && g_handled == g_sent) return;
  }
  Expect(false, "the editor settled in time",
         std::to_string(g_handled) + "/" + std::to_string(g_sent) + " keys handled");
  StopAfterTimeout();
}

bool Pending() { return g_zenz.pending || g_controller.hasDelayedSessionCommandForTest; }

// Also waits until nothing is pending: no session command on its timer and
// no Zenz check in progress. For "wait" and the start of a scenario. One
// deadline covers it all.
void SettleAll(double max = 8) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:max];
  while (true) {
    SettleKeys(deadline);
    if (!Pending()) return;
    while (Pending() && deadline.timeIntervalSinceNow > 0) Pump();
    if (Pending()) break;
  }
  Expect(false, "nothing was pending in time",
         std::string(g_zenz.pending ? "Zenz check " : "") +
             (g_controller.hasDelayedSessionCommandForTest ? "session command timer" : ""));
  StopAfterTimeout();
}

void WaitZenzHeld(double max) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:max];
  SettleKeys(deadline);
  while (!(g_hold.Holding() && g_zenz.pending) && deadline.timeIntervalSinceNow > 0) Pump();
  if (g_hold.Holding() && g_zenz.pending) return;
  Expect(false, "the Zenz check was held in progress before the next key",
         std::string(g_hold.Holding() ? "held, " : "not held, ") +
             (g_zenz.pending ? "pending" : "not pending"));
  StopAfterTimeout();
}

// "pause": exactly that long, whatever happens meanwhile.
void Pause(double seconds) {
  NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
  while (until.timeIntervalSinceNow > 0) Pump();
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

// `settle` false: the next key is already on its way ("fast").
void Post(int code, CGEventFlags flags = 0, bool settle = true) {
  GuardWindows(/*force=*/SafetyStopRequested());
  for (bool down : {true, false}) {
    CGEventRef e = CGEventCreateKeyboardEvent(nullptr, code, down);
    CGEventSetFlags(e, flags);
    CGEventSetIntegerValueField(e, kCGEventSourceUserData, kOwnKeyTag);
    CGEventPostToPid(getpid(), e);
    CFRelease(e);
  }
  ++g_sent;
  if (settle) SettleKeys();
}

NSWindow *VisibleWindow(NSString *view_class) {
  for (NSWindow *w in DrawnWindows()) {
    if (w.alphaValue > 0 &&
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
  for (NSWindow *w in DrawnWindows()) {
    if (w.alphaValue == 0) continue;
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
  for (NSWindow *w in DrawnWindows()) {
    if (w != g_host)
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

// The scenario's own comparisons made so far. A scenario that compares
// nothing of its own cannot pass on the window and key checks alone (#313).
size_t g_scenario_checks = 0;
// Mistakes in the scenario itself (#313): an empty check, an unknown check or
// step, or no comparison at all. They fail the scenario whatever its
// known_issue says, and are not retried, since running again cannot fix them.
size_t g_definition_errors = 0;

void DefinitionError(const std::string &what) {
  ++g_definition_errors;
  Expect(false, what);
  g_checks.back().mistake = true;
}

// The most times a step's action may run. session_matrix.py MOST_RUNS is the
// same: one scenario file's count must mean the same to both runners.
constexpr int kMostRuns = 100;

// How many times a step's action runs: a whole number from 1 to kMostRuns,
// written as one. 0 would skip the action, "2", 1.5, 2.0 or true would be
// read otherwise than written, and a huge count would never end (#317,
// #355). Session's runner keeps the same rule (session_matrix.py count_of).
int WholeCount(id given, const std::string &name) {
  // A JSON number written with a point or an exponent is read as a float.
  const bool whole = [given isKindOfClass:NSNumber.class] &&
                     CFGetTypeID((__bridge CFTypeRef)given) != CFBooleanGetTypeID() &&
                     !CFNumberIsFloatType((__bridge CFNumberRef)given);
  const long long count = whole ? [given longLongValue] : 0;
  if (count < 1 || count > kMostRuns) {
    DefinitionError(name + " runs 1 to " + std::to_string(kMostRuns) + " times");
    return 0;
  }
  return static_cast<int>(count);
}

// What a scenario may need, as "requires" names it. Session's runner keeps
// its own list (session_matrix.py NEEDS): the two run different files.
constexpr std::string_view kNeeds[] = {"zenz"};

// The scenario's needs, each a known one, once: a string, a misspelled or
// repeated need would be read otherwise than written (#355).
std::vector<std::string> NeedsOf(id given) {
  std::vector<std::string> needs;
  if (!given) return needs;
  bool ok = [given isKindOfClass:NSArray.class] && [(NSArray *)given count] > 0;
  for (id need in ok ? (NSArray *)given : @[]) {
    const std::string value = [need isKindOfClass:NSString.class] ? Str(need) : "";
    ok = ok && std::find(std::begin(kNeeds), std::end(kNeeds), value) != std::end(kNeeds) &&
         std::find(needs.begin(), needs.end(), value) == needs.end();
    needs.push_back(value);
  }
  if (!ok) {
    std::string known;
    for (const auto need : kNeeds) known += (known.empty() ? "" : ", ") + std::string(need);
    DefinitionError("requires lists known needs once each: " + known);
    needs.clear();
  }
  return needs;
}

// The checks a known issue expects to fail, each the exact expectation of
// one of the scenario's own comparisons (#355): a part of one, or an empty
// one, would hide other failures.
std::vector<std::string> KnownChecks(id given) {
  std::vector<std::string> checks;
  if (!given) return checks;
  NSDictionary *issue = [given isKindOfClass:NSDictionary.class] ? given : nil;
  id why = issue[@"why"], listed = issue[@"checks"];
  bool ok = issue &&
            [[NSSet setWithArray:issue.allKeys]
                isSubsetOfSet:[NSSet setWithObjects:@"why", @"checks", nil]] &&
            [why isKindOfClass:NSString.class] && [(NSString *)why length] > 0 &&
            [listed isKindOfClass:NSArray.class] && [(NSArray *)listed count] > 0;
  for (id check in ok ? (NSArray *)listed : @[]) {
    const std::string value = [check isKindOfClass:NSString.class] ? Str(check) : "";
    ok = ok && !value.empty() &&
         std::find(checks.begin(), checks.end(), value) == checks.end();
    checks.push_back(value);
  }
  if (!ok) {
    DefinitionError("known_issue gives why and the exact checks it expects to fail");
    checks.clear();
  }
  return checks;
}

void RunChecks(NSDictionary *want, const std::string &label) {
  if (want.count == 0) DefinitionError(label + ": the check lists something");
  // Count the comparisons actually made: a check such as "below" compares
  // nothing when there is nothing to place.
  const size_t checks_before = g_checks.size(), errors_before = g_definition_errors;
  SettleKeys();
  Describe(label);
  const std::string at = label + ": ";
  NSWindow *ruby = VisibleWindow(look::kRubyView);
  NSAttributedString *ruby_text = RubyText(ruby);
  const std::string text = Str(g_editor.string);
  const NSRange marked_range = g_editor.markedRange;
  const std::string marked = marked_range.location == NSNotFound
                                 ? ""
                                 : Str([g_editor.string substringWithRange:marked_range]);
  // The comparisons start here, after the keys settled.
  const size_t compared_from = g_checks.size();
  for (NSString *name in want) {
    id v = want[name];
    const std::string k = Str(name);
    if (k == "text") {
      Expect(text == Str(v), at + "text is " + Str(v), text);
    } else if (k == "saved_text") {
      NSString *path = NS((g_dir / "saved.txt").string());
      const BOOL saved = [g_editor.string writeToFile:path atomically:YES
                                            encoding:NSUTF8StringEncoding error:nil];
      NSString *contents = saved ? [NSString stringWithContentsOfFile:path
                                                            encoding:NSUTF8StringEncoding error:nil]
                                 : nil;
      Expect([contents isEqualToString:v], at + "saved text is " + Str(v),
             contents ? Str(contents) : "save or read failed");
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
    } else if (k == "focused_index") {
      const auto &window = g_last.output().candidate_window();
      const int index = window.has_focused_index() ? static_cast<int>(window.focused_index()) : -1;
      Expect(index == [v intValue], at + "focused index is " + std::to_string([v intValue]),
             std::to_string(index));
    } else if (k == "candidates_start") {
      const auto rows = Strings(v);
      if (rows.empty()) {
        DefinitionError(at + "candidates_start needs at least one row");
        continue;
      }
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
    } else if (k == "reading_cut") {
      // A long reading: "…" stands for what is hidden, and the window is
      // half as wide as its display. Otherwise the whole reading is shown.
      const bool cut = [ruby_text.string containsString:@"…"];
      const CGFloat half = std::floor(NSWidth(g_off_displays.frame) / 2);
      const bool want_cut = [v boolValue];
      Expect(ruby && cut == want_cut && (want_cut ? NSWidth(ruby.frame) == half
                                                  : NSWidth(ruby.frame) < half),
             at + (want_cut ? "a cut reading in half of the display" : "the whole reading"),
             ruby ? Str(ruby_text.string) + " in " + std::to_string(NSWidth(ruby.frame)) + " of " +
                        std::to_string(half)
                  : "no ruby window");
    } else if (k == "reading_dividers") {
      // The reading with "|" where a line divides two segments: "" when the
      // reading is not divided.
      NSMutableString *divided = [ruby_text.string mutableCopy];
      __block NSUInteger lines = 0;
      mozc::renderer::mac::EnumerateReadingDividers(ruby_text, ^(id, NSUInteger offset) {
        [divided insertString:@"|" atIndex:offset + lines];
        ++lines;
      });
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
      // A value it does not take is a mistake, never a comparison that a
      // known_issue could name.
      if (v != (id)kCFBooleanFalse) DefinitionError(at + "status_tag takes false only");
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
      for (NSWindow *w in DrawnWindows()) {
        if (w == g_host || w.alphaValue == 0) continue;
        const std::string cls = Str(NSStringFromClass(w.contentView.class));
        if (NS(cls) == nil || [NS(cls) isEqualToString:look::kShadowView]) continue;
        // Within the screen the renderer was given (see PlaceOffDisplays);
        // with --manual, within one real screen: with more than one, the
        // space between them is not on screen either.
        bool inside = NSContainsRect(g_off_displays.frame, w.frame);
        for (NSScreen *screen in NSScreen.screens)
          inside = inside || (g_manual && NSContainsRect(screen.frame, w.frame));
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
        for (NSWindow *w in DrawnWindows()) {
          if (w == g_host || w.alphaValue == 0) continue;
          const std::string cls = Str(NSStringFromClass(w.contentView.class));
          if (NS(cls) == nil || [NS(cls) isEqualToString:look::kShadowView]) continue;
          Expect(NSMaxY(w.frame) <= NSMinY(last) + 1, at + cls + " is under the composition",
                 RectText(w.frame) + " text=" + RectText(last));
        }
      }
    } else if (k == "correction_scheduled") {
      const bool expected = [v boolValue];
      Expect(g_zenz.pending == expected && g_controller.hasDelayedSessionCommandForTest == expected,
             at + (expected ? "correction and timer pending" : "no correction or timer"));
    } else if (k == "page_untouched") {
      Expect([v isEqual:@YES] && g_host_field.pageUntouched && !Pending() && !g_correction_polls,
             at + "no write or correction poll", std::to_string(g_correction_polls) + " polls");
    } else if (k == "zenz_reason") {
      const std::string expected = Str(v);
      Expect(!g_zenz.pending && g_zenz.debug == expected, at + "Zenz reason " + expected,
             g_zenz.pending ? "pending" : g_zenz.debug);
    } else if (k == "zenz_held_until_key") {
      const ZenzHold::End end = g_hold.Ended();
      const bool key = end == ZenzHold::End::kKey;
      Expect(key == [v boolValue], at + "the held Zenz answer waited for a key during the check",
             key                             ? "a key"
             : end == ZenzHold::End::kLate   ? "a key after the session gave the check up"
             : end == ZenzHold::End::kCancel ? "a cancel or a stop"
                                             : "nothing");
    } else if (k == "panel_levels") {
      // Every shown renderer panel at the levels for this candidate base
      // (renderer/mac/mac_window_levels.h): shadows two below, bodies from
      // one below to two above.
      const NSInteger base = [v integerValue];
      std::string got;
      bool bodies = false, placed = true;
      for (NSWindow *w in DrawnWindows()) {
        if (w == g_host) continue;
        const bool shadow =
            [NSStringFromClass(w.contentView.class) isEqualToString:look::kShadowView];
        bodies = bodies || !shadow;
        placed = placed && (shadow ? w.level == base - 2
                                   : w.level >= base - 1 && w.level <= base + 2);
        got += Str(NSStringFromClass(w.contentView.class)) + "=" + std::to_string(w.level) + " ";
      }
      Expect(bodies && placed, at + "panels at the levels for " + std::to_string(base),
             got.empty() ? "no panel" : got);
    } else if (k == "zenz_settled") {
      const std::string &debug = g_zenz.debug;
      const bool expected = [v boolValue];
      Expect(!g_zenz.pending && g_zenz.Answered() == expected,
             at + (expected ? "Zenz answered" : "Zenz gave no answer"),
             g_zenz.pending ? "pending" : debug.empty() ? "no answer" : debug);
    } else {
      DefinitionError(at + "unknown check " + k);
    }
  }
  // Only comparisons made in full: one cut short by a timeout or an
  // exception never gets here.
  for (size_t i = compared_from; i < g_checks.size(); ++i) {
    g_checks[i].own = !g_checks[i].mistake;
  }
  g_marked_seen.clear();
  g_scenario_checks += (g_checks.size() - checks_before) - (g_definition_errors - errors_before);
}

// Draws this process's own windows (editor, ruby, candidates, status) into one
// PNG at their screen positions. Nothing else on the screen is recorded, and
// no screen recording permission is needed.
void Capture(const std::string &name) {
  SettleKeys();
  std::vector<NSWindow *> windows;
  NSRect box = NSZeroRect;
  for (NSWindow *w in DrawnWindows()) {
    if (w.alphaValue == 0 ||
        [NSStringFromClass(w.contentView.class) isEqualToString:look::kShadowView])
      continue;
    windows.push_back(w);
    box = NSUnionRect(box, w.frame);
  }
  // Back to front: lower level first, then by stacking order.
  std::stable_sort(windows.begin(), windows.end(), [](NSWindow *a, NSWindow *b) {
    if (a.level != b.level) return a.level < b.level;
    return !g_drawn_windows && a.orderedIndex > b.orderedIndex;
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
  if (c[@"silent_client"] && c[@"length_only_client"]) {
    DefinitionError("Choose only one document answer");
  }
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
    } else if (k == "rinna") {
      g_config.set_use_rinna_reranking(on);
    } else if (k == "live_conversion") {
      g_config.set_use_live_conversion(on);
    } else if (k == "direct_commit") {
      g_config.set_use_direct_commit(on);
      g_config.set_direct_commit_key(
          mozc::config::ConfigHandler::GetProductDefaultConfig().direct_commit_key());
    } else if (k == "reading_alone") {
      g_config.set_show_reading_only_panel(on);
    } else if (k == "spelling_correction") {
      g_config.set_use_spelling_correction(on);
    } else if (k == "learn_typing_corrections") {
      g_config.set_learn_typing_corrections(on);
    } else if (k == "silent_client") {
      g_document_answer = on ? DocumentAnswer::kSilent : DocumentAnswer::kText;
    } else if (k == "length_only_client") {
      g_document_answer = on ? DocumentAnswer::kLengthOnly : DocumentAnswer::kText;
    } else if (k == "host") {
      g_host_model = {.on = true};
      for (NSString *part in [c[name] componentsSeparatedByString:@" "]) {
        const std::string p = Str(part);
        if (p == "length") g_host_model.length = true;
        else if (p == "caret") g_host_model.caret = true;
        else if (p == "ended") g_host_model.ended = true;
        else if (p == "late") g_host_model.late = true;
        else if (p == "text") g_host_model.text = true;
        else if (p == "synced") g_host_model.synced = true;
        else if (p == "place") g_host_model.place = true;
        else Expect(p == "access", "unknown host difference " + p);
      }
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

// "toggle_pin": the candidate list's menu item for this row, as chosen: it
// pins the candidate first for its reading, or unpins it. The command is the
// one the menu captures when it opens (CandidateView rightMouseDown), and it
// reaches the input method as the renderer sends it.
void TogglePin(const std::string &value) {
  SettleKeys();
  const auto &window = g_last.output().candidate_window();
  int row = -1;
  std::vector<std::string> rows;
  for (int i = 0; i < window.candidate_size(); ++i) {
    rows.push_back(window.candidate(i).value());
    if (row < 0 && rows.back() == value) row = i;
  }
  const auto action = mozc::renderer::mac::CandidatePinCommand(window, row);
  const bool shown = ViewShown(look::kCandidateView);
  // Choosing the item checks it against the list again, as the menu does
  // (CandidateView togglePinFromContextMenu).
  const bool offered =
      shown && action && mozc::renderer::mac::MatchesCandidateClick(window, *action);
  Expect(offered, "the candidate list offers to pin or unpin " + value,
         (shown ? "" : "window hidden; ") + Join(rows));
  if (!offered) return;
  const std::string bytes = action->SerializeAsString();
  [g_receiver sendData:[NSData dataWithBytes:bytes.data() length:bytes.size()]];
}

void RunSteps(NSArray *steps) {
  for (NSDictionary *step in steps) {
    // Every name a step gives must be read by this step; a misspelled name
    // would otherwise be skipped, and its check never run (#313).
    NSMutableSet<NSString *> *used = [NSMutableSet setWithObject:@"comment"];
    const auto use = [&](NSString *name) -> id {
      [used addObject:name];
      return step[name];
    };
    // "fast": the next step follows at once, as when the next key is already
    // on its way. "pause" then waits exactly that long, whatever is drawn.
    const bool fast = [use(@"fast") boolValue];
    if (use(@"type")) {
      for (char ch : Str(use(@"type"))) {
        const int code = CharCode(ch);
        if (code < 0) {
          Expect(false, std::string("cannot type ") + ch);
          continue;
        }
        Post(code, 0, !fast);
      }
      if (!fast) SettleKeys();
    }
    if (use(@"key")) {
      std::string name = Str(use(@"key"));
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
      const int repeat = use(@"repeat") ? WholeCount(use(@"repeat"), "repeat") : 1;
      // "until": pressed until the composition is this text, `repeat` times
      // at most.
      NSString *until = use(@"until");
      if (until != nil && (![until isKindOfClass:NSString.class] || fast)) {
        DefinitionError("until is the text of the composition, without fast");
        until = nil;
      }
      const auto shown = [] {
        const NSRange mark = g_editor.markedRange;
        return mark.length == 0 ? std::string() : Str([g_editor.string substringWithRange:mark]);
      };
      int presses = 0;
      for (int i = 0; i < repeat; ++i) {
        if (code < 0) {
          Expect(false, "unknown key " + name);
          break;
        }
        Post(code, flags, !fast);
        ++presses;
        if (until != nil) {
          SettleKeys();
          if (shown() == Str(until)) break;
        }
      }
      if (!fast) SettleKeys();
      if (until != nil) {
        const auto result = shown();
        g_until_runs.push_back({presses, result});
        Expect(result == Str(until), "the key brings back " + Str(until), result);
      }
    }
    if (use(@"insert")) {
      // Text already in the document, entered without the IME.
      [g_editor insertText:use(@"insert") replacementRange:g_editor.selectedRange];
      SettleKeys();
    }
    if (use(@"select")) {
      // Selects that many characters before the caret, e.g. to reconvert.
      const NSUInteger caret = g_editor.selectedRange.location;
      const NSUInteger length =
          MIN((NSUInteger)[use(@"select") integerValue], caret);
      g_editor.selectedRange = NSMakeRange(caret - length, length);
      SettleKeys();
    }
    if (NSString *text = use(@"change_page")) {
      SettleKeys();
      if (!g_host_field || !g_editor.markedRange.length || ![text isKindOfClass:NSString.class]) {
        DefinitionError("change_page needs a host, a mark and a string");
      } else {
        [g_host_field changePage:text];
      }
    }
    if (NSString *how = use(@"next_field")) {
      // To another field of the modelled page. "same": the application says
      // nothing to the input method; "activate": it leaves and returns;
      // "kept": as "same", and the browser keeps its composition flag;
      // "application": to another application and back to the same field.
      if (!g_host_field) DefinitionError("next_field needs a host in config");
      const bool application = [how isEqual:@"application"];
      if (application) {
        [g_host_field leaveApplication];
      } else {
        [g_host_field leaveField:[how isEqual:@"kept"]];
      }
      if (application || [how isEqual:@"activate"]) {
        [g_controller deactivateServer:g_host_field];
        [g_controller activateServer:g_host_field];
      }
      if (application) [g_host_field returnToApplication];
      SettleKeys();
    }
    if (use(@"config")) ApplyConfig(use(@"config"));
    if (use(@"toggle_pin")) TogglePin(Str(use(@"toggle_pin")));
    if (use(@"pause")) Pause([use(@"pause") doubleValue]);
    // "wait": until nothing is pending, then the engine's clock moves on
    // that long, without waiting for it.
    if (use(@"wait")) {
      SettleAll([use(@"wait") doubleValue] + 4);
      g_clock.Advance([use(@"wait") doubleValue]);
    }
    // "wait_zenz": as "wait", without moving the clock: the keys sent, then
    // Zenz's answer, within that many seconds.
    if (use(@"wait_zenz")) SettleAll([use(@"wait_zenz") doubleValue]);
    if (id answer = use(@"client_window_level")) {
      if ([answer isKindOfClass:NSNumber.class]) {
        g_level_answer = LevelAnswer::kLevel;
        g_client_level = [answer intValue];
      } else {
        g_level_answer = [answer isEqual:@"throw"] ? LevelAnswer::kThrow : LevelAnswer::kNone;
      }
    }
    if (use(@"hold_zenz")) {
      Expect(g_hold.Arm(Str(use(@"hold_zenz"))), "no Zenz answer is still held");
    }
    // "wait_zenz_held": the keys sent are handled and the held check is
    // still in progress, so the next key is typed during it (#293).
    if (use(@"wait_zenz_held")) WaitZenzHeld([use(@"wait_zenz_held") doubleValue]);
    if (use(@"times")) {
      // Steps that never run would never have their names read either.
      const int times = WholeCount(use(@"times"), "times");
      NSArray *inner = use(@"steps");
      if (![inner isKindOfClass:NSArray.class] || inner.count == 0) {
        DefinitionError("times repeats a nonempty list of steps");
      } else {
        for (int i = 0; i < times; ++i) RunSteps(inner);
      }
    }
    if (use(@"check")) {
      RunChecks(use(@"check"), use(@"label") ? Str(use(@"label")) : "check");
    }
    if (use(@"capture")) Capture(Str(use(@"capture")));
    for (NSString *name in step) {
      if (![used containsObject:name]) DefinitionError("unknown step " + Str(name));
    }
  }
}

// Exercise the normal worker, deadlines and candidate selection, independently
// of model speed. Supply token scores only for the requested conversion. Every
// other verification (partial input and rechecks) agrees with its target.
class ScriptedScorer final : public mozc::session::ZenzClient {
 public:
  static bool Valid(NSDictionary *script) {
    if (![script isKindOfClass:NSDictionary.class] || script.count != 2 ||
        ![script[@"target"] isKindOfClass:NSString.class] || ![script[@"target"] length]) {
      return false;
    }
    if (id prefer = script[@"prefer"]) {
      return [prefer isKindOfClass:NSString.class] && [prefer length] > 0;
    }
    return [script[@"wait_for_cancel"] isEqual:@YES];
  }

  ScriptedScorer(std::string target, std::string prefer)
      : target_(std::move(target)), prefer_(std::move(prefer)) {}

  bool IsAvailable() const override { return true; }

  mozc::session::ZenzLiveResponse Convert(const mozc::session::ZenzLiveRequest &request) override {
    mozc::session::ZenzLiveResponse result;
    result.generation = request.generation;
    result.key = request.key;
    if (!request.verify) return result;

    const std::string &text = request.verify_target;
    if (text == target_ && prefer_.empty()) {
      // Let the session reach its own deadline, even on a very slow machine.
      // A replacement key or a closed editor must wake the worker too.
      std::mutex mutex;
      std::condition_variable wake;
      ScopedInterrupt interrupt(*this, [&] {
        std::lock_guard lock(mutex);
        wake.notify_one();
      });
      std::unique_lock lock(mutex);
      wake.wait(lock, [&] { return IsCancelRequested() || IsStopRequested(); });
      return result;
    }

    result.ok = true;
    if (text == target_) {
      result.tokens.push_back({text, -4.0f, {{prefer_, -0.1f}, {text, -4.0f}}});
    } else {
      result.tokens.push_back({text, -0.1f, {{text, -0.1f}}});
    }
    result.tokens.push_back({"", -0.01f, {{"", -0.01f}}});
    return result;
  }

 private:
  const std::string target_;
  const std::string prefer_;
};

// Each list of steps, nested ones too, holds step objects: anything else
// would be walked as one, and stop the runner (#355). A nested "steps" that
// is not a list is left to "times", which names it. Session's runner keeps
// the same rule (session_matrix.py compile_steps).
bool StepObjects(id steps) {
  if (![steps isKindOfClass:NSArray.class]) return false;
  for (id step in steps) {
    if (![step isKindOfClass:NSDictionary.class]) return false;
    id inner = step[@"steps"];
    if ([inner isKindOfClass:NSArray.class] && !StepObjects(inner)) return false;
  }
  return true;
}

// Only after StepObjects.
bool HoldsZenz(NSArray *steps) {
  for (NSDictionary *step in steps) {
    id inner = step[@"steps"];
    if (step[@"hold_zenz"] ||
        ([inner isKindOfClass:NSArray.class] && HoldsZenz(inner))) {
      return true;
    }
  }
  return false;
}

// The real scorer, holding its answer for the reading of "hold_zenz" (#293).
// What Zenz decides is the real one; only when it is returned changes.
class HeldScorer final : public mozc::session::ZenzClient {
 public:
  explicit HeldScorer(std::unique_ptr<mozc::session::ZenzClient> inner) : inner_(std::move(inner)) {}

  bool IsAvailable() const override { return inner_->IsAvailable(); }
  bool RefusesVerify() override { return inner_->RefusesVerify(); }

  mozc::session::ZenzLiveResponse Convert(const mozc::session::ZenzLiveRequest &request) override {
    mozc::session::ZenzLiveResponse result;
    {
      // A cancel or a stop of this client reaches the scorer it wraps.
      inner_->ResetCancel();
      ScopedInterrupt forward(*this, [this] {
        if (IsStopRequested()) inner_->RequestStop();
        if (IsCancelRequested()) inner_->RequestCancel();
      });
      result = inner_->Convert(request);
    }
    // A failed or late answer is never held: the hold is for a real answer.
    if (!request.verify || !result.ok || result.timeout) return result;
    // A cancel or a stop ends the hold where it happens, so a key that
    // arrives after it never counts as the hold's success.
    ScopedInterrupt interrupt(*this, [] {
      std::lock_guard lock(g_hold.mutex);
      g_hold.Finish(ZenzHold::End::kCancel);
    });
    std::unique_lock lock(g_hold.mutex);
    if (g_hold.reading.empty() || g_hold.reading != request.key || g_hold.holding ||
        g_hold.end != ZenzHold::End::kNone || IsCancelRequested() || IsStopRequested()) {
      return result;
    }
    g_hold.holding = true;
    g_hold.wake.wait(lock, [&] { return !g_hold.holding; });
    return result;
  }

 private:
  const std::unique_ptr<mozc::session::ZenzClient> inner_;
};

// A Zenz runtime staged by verify.zsh from the build output (the scorer and
// the model in one folder). Nothing installed is used.
std::string g_zenz_runtime;
NSTask *g_scorer;

// Starts the staged scorer and waits until it accepts connections. Returns
// the reason when Zenz cannot be used.
std::string StartScorer() {
  if (g_zenz_runtime.empty()) return "no Zenz runtime given (--zenz_runtime)";
  const fs::path scorer = fs::path(g_zenz_runtime) / "titiq_zenz_scorer";
  std::error_code ec;
  if (!fs::is_regular_file(scorer, ec)) return "no scorer in " + g_zenz_runtime;
  // A probe connection would send an empty request. Instead watch for a
  // newly bound socket, never the one left by a previous run, however recent.
  const std::string path = mozc::zenz::GetZenzUnixSocketPath();
  struct stat previous = {};
  if (path.empty() || (::lstat(path.c_str(), &previous) != 0 && errno != ENOENT))
    return "cannot check the scorer socket";
  g_scorer = [NSTask new];
  g_scorer.executableURL = [NSURL fileURLWithPath:NS(scorer.string())];
  g_scorer.standardOutput = [NSFileHandle fileHandleWithNullDevice];
  // What the scorer reports (model load, Metal or CPU, failed requests) stays
  // beside the scenario's result, so a rare failure can be told apart later.
  const fs::path scorer_log = g_dir / "scorer.log";
  [NSFileManager.defaultManager createFileAtPath:NS(scorer_log.string()) contents:nil attributes:nil];
  g_scorer.standardError = [NSFileHandle fileHandleForWritingAtPath:NS(scorer_log.string())]
                               ?: [NSFileHandle fileHandleWithNullDevice];
  NSError *error = nil;
  if (![g_scorer launchAndReturnError:&error]) {
    g_scorer = nil;  // Never send terminate to a task that did not launch.
    return "the scorer did not start: " + Str(error.localizedDescription);
  }
  for (int i = 0; i < 300 && g_scorer.isRunning; ++i) {
    if (!g_manual && SafetyStopRequested()) return "window safety stop";
    struct stat current = {};
    if (::lstat(path.c_str(), &current) == 0 && S_ISSOCK(current.st_mode) &&
        (current.st_dev != previous.st_dev || current.st_ino != previous.st_ino))
      return "";
    usleep(100 * 1000);
  }
  if (g_scorer.isRunning) return "the scorer did not open its socket within 30 s";
  std::ifstream errors(scorer_log);
  for (std::string line; std::getline(errors, line);) {
    if (line.starts_with("[titiq-zenz-scorer] start failed: ")) return line;
  }
  return "the scorer exited before opening its socket (see scorer.log)";
}

constexpr char kScorerStopTimeout[] = "the scorer did not stop within 2 s";

bool StopScorer() {
  NSTask *task = g_scorer;
  g_scorer = nil;
  if (!task.isRunning) return true;

  // NSTask owns and reaps the child. Never signal a possibly reused PID.
  // Allow the checker scorer's own one-second shutdown deadline to fire.
  [task terminate];
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
  while (task.isRunning && std::chrono::steady_clock::now() < deadline) {
    usleep(10 * 1000);
  }
  if (!task.isRunning) return true;
  g_log << "FAIL " << kScorerStopTimeout << std::endl;
  return false;
}

void WriteJson(const std::string &name, const std::string &status, const std::string &reason) {
  NSMutableArray *until_runs = [NSMutableArray array];
  for (const auto &run : g_until_runs) {
    [until_runs addObject:@{@"presses" : @(run.presses), @"shown" : NS(run.shown)}];
  }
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
    @"safety_stop" : @(g_unsafe),
    @"input_controller" : NS(kInputController),
    @"swift_keys" : @(g_controller.verifiedKeyCount),
    @"keys_sent" : @(g_sent),
    @"keys_delivered" : @(g_delivered),
    @"until_runs" : until_runs,
    @"checks" : checks,
    @"pngs" : pngs,
  };
  NSData *data =
      [NSJSONSerialization dataWithJSONObject:json
                                      options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                        error:nil];
  [data writeToFile:NS((g_dir / "result.json").string()) atomically:YES];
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
                    if (!StopScorer()) _exit(2);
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
  if (!g_manual && SafetyStopRequested()) {
    WriteJson(name, "SKIP", "window safety stop");
    return 0;
  }
  // A scenario's own process writes its errors beside its result (the parent
  // starts it with no stderr). --manual's goes where verify.zsh sends it.
  if (!g_manual) std::freopen((dir / "stderr.log").c_str(), "w", stderr);

  // Every name the scenario gives is read here, once, as a step's names are
  // in RunSteps: a misspelled one, such as "require", would otherwise be
  // skipped, and the scenario run without what it asks for (#317).
  NSMutableSet<NSString *> *used = [NSMutableSet setWithObjects:@"comment", @"name",
                                                                @"description", nil];
  const auto use = [&](NSString *field) -> id {
    [used addObject:field];
    return scenario[field];
  };
  NSDictionary *script = use(@"zenz_response");
  const auto needs = NeedsOf(use(@"requires"));
  NSArray *steps = use(@"steps");
  NSDictionary *config = use(@"config");
  const bool panel_defaults = [use(@"panel_defaults") boolValue];
  NSArray *user_words = use(@"user_words");
  NSNumber *width_given = use(@"width");
  NSDictionary *known_issue = use(@"known_issue");
  const auto known = KnownChecks(known_issue);
  // A usable "variants" was expanded before the run: what is left lists none.
  if (use(@"variants")) DefinitionError("variants lists at least one configuration");
  if (steps && !StepObjects(steps)) DefinitionError("steps lists step objects");
  for (NSString *field in scenario) {
    if (![used containsObject:field]) DefinitionError("unknown scenario field " + Str(field));
  }
  if (g_definition_errors) {
    WriteJson(name, "FAIL", "");
    return 2;
  }
  const bool real = std::find(needs.begin(), needs.end(), "zenz") != needs.end();
  if (!real && HoldsZenz(steps)) {
    WriteJson(name, "FAIL", "hold_zenz holds the real scorer: it needs requires zenz");
    return 1;
  }
  if (script && (real || g_manual || !ScriptedScorer::Valid(script))) {
    WriteJson(name, "FAIL", "zenz_response needs a target and either prefer or wait_for_cancel, "
                            "without a real scorer");
    return 1;
  }
  if (g_trace && (script || real))
    setenv("TITIQ_VERIFY_ZENZ_TRACE", fs::absolute(dir / "zenz_trace.log").c_str(), 1);
  std::string no_zenz;
  if (real) {
    const std::string reason = StartScorer();
    if (!reason.empty()) {
      const bool stopped = StopScorer();
      if (g_manual) {
        if (!stopped) return 2;
        no_zenz = reason;
      } else {
        const bool skip = g_zenz_runtime.empty() || SafetyStopRequested();
        const char *status = skip ? "SKIP" : "FAIL";
        g_log << status << " " << reason << std::endl;
        WriteJson(name, status, reason);
        // A startup failure cannot be retried as a timing check.
        return skip ? 0 : 2;
      }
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
  }
  // A scenario's process may never be the active app: macOS can activate a
  // process it has just started, and then the keys typed in other apps come
  // here. --manual's is an ordinary app.
  [NSApp setActivationPolicy:g_manual ? NSApplicationActivationPolicyRegular
                                      : NSApplicationActivationPolicyProhibited];
  mozc::config::ConfigHandler::GetDefaultConfig(&g_config);
  // Keep the panel fixture explicit so the renderer and session agree.
  if (g_manual || panel_defaults) {
    const auto defaults = mozc::config::ConfigHandler::GetProductDefaultConfig();
    g_config.set_show_reading_only_panel(defaults.show_reading_only_panel());
    g_config.set_use_history_suggest(defaults.use_history_suggest());
    g_config.set_use_dictionary_suggest(defaults.use_dictionary_suggest());
    g_config.set_use_realtime_conversion(defaults.use_realtime_conversion());
  } else {
    g_config.set_show_reading_only_panel(true);
    g_config.set_use_history_suggest(true);
    g_config.set_use_dictionary_suggest(true);
  }
  g_config.set_use_live_conversion(true);
  g_config.set_use_zenz_live_correction(false);
  // Session uses the product's reranking default unless the scenario
  // overrides it. Keep the editor's other test defaults unchanged.
  g_config.set_use_rinna_reranking(
      mozc::config::ConfigHandler::GetProductDefaultConfig().use_rinna_reranking());
  g_config.set_use_spelling_correction(true);
  g_config.set_learn_typing_corrections(true);
  if (config) ApplyConfig(config);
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

  // Installed before the engine, which may date things as it starts.
  mozc::Clock::SetClockForUnitTest(&g_clock);
  auto engine =
      mozc::Engine::CreateEngine(std::make_unique<const mozc::oss::OssDataManager>()).value();
  // "user_words": [[reading, word], ...] are in the user dictionary (nouns),
  // in this temporary profile only.
  if (NSArray *words = user_words) {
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
  if (real && HoldsZenz(steps)) {
    g_log << "Zenz answers held for a key" << std::endl;
    mozc::session::SessionTestPeer::SetScorer(
        *session, std::make_unique<HeldScorer>(mozc::session::CreateZenzClient()));
  }
  if (script) {
    g_log << "scripted Zenz response" << std::endl;
    mozc::session::SessionTestPeer::SetScorer(
        *session, std::make_unique<ScriptedScorer>(Str(script[@"target"]), Str(script[@"prefer"])));
  }
  auto table = std::make_shared<mozc::composer::Table>();
  table->InitializeWithRequestAndConfig({}, g_config);
  session->SetTable(table);
  session->SetConfig(g_config);

  const double width = width_given ? width_given.doubleValue : 660;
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
  } else {
    // Even a window ordered behind other apps and outside all displays can
    // move onto a screen. Never order it in during normal automation. The
    // disposable VM also exercises AppKit ordering with the same scenarios.
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    const bool vm_windows = env[@"TITIQ_VM_PASS"] && env[@"TITIQ_VM_OUT"] &&
                            [env[@"TITIQ_VERIFY_VM_WINDOWS"] isEqualToString:@"1"];
    if (!vm_windows) {
      g_drawn_windows = [NSMutableOrderedSet orderedSetWithObject:g_host];
      mozc::renderer::mac::PanelOrder::RecordIn(g_drawn_windows);
    }
    g_log << "window order: " << (vm_windows ? "AppKit (VM)" : "detached") << std::endl;
    PlaceOffDisplays();
    const NSRect visible = g_off_displays.visible;
    [g_host setFrameTopLeftPoint:NSMakePoint(NSMinX(visible) + 40, NSMaxY(visible) - 40)];
    g_log << "off every display, at " << RectText(g_off_displays.frame) << std::endl;
  }
  g_host.title = NS("LiveEditor: " + name);
  g_editor = [[QAView alloc] initWithFrame:NSMakeRect(20, 20, width, 260)];
  g_editor.font = [NSFont fontWithName:@"HiraginoSans-W3" size:20];
  g_editor.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  g_editor.richText = NO;
  g_editor.automaticSpellingCorrectionEnabled = NO;
  g_editor.continuousSpellCheckingEnabled = NO;
  [g_host.contentView addSubview:g_editor];
  auto client = std::make_unique<DirectClient>(std::move(session));
  g_client = client.get();
  static EditorClientFactory factory;
  factory.next = std::move(client);
  mozc::client::ClientFactory::SetClientFactory(&factory);
  g_receiver = [[RendererReceiver alloc] init];
  [MozcImkInputController setGlobalRendererReceiver:g_receiver];
  if (g_host_model.on) g_host_field = [[QAHostField alloc] initWithPage:g_editor];
  g_controller = [[MozcImkInputController alloc] initWithServer:nil delegate:nil client:g_host_field ?: (id)g_editor];
  if (!g_controller || factory.next) {
    WriteJson(name, "FAIL", "Swift controller did not take the local session");
    StopScorer();
    return 2;
  }
  [g_controller setRenderer:std::make_unique<ObservedRenderer>()];
  [g_controller activateServer:g_host_field ?: (id)g_editor];
  [NSApp finishLaunching];
  if (g_manual) {
    RunManual();
    return StopScorer() ? 0 : 2;
  }
  // Only a scenario that ran all its steps can be said to check nothing: a
  // timeout or an exception keeps its own failure, and its retry.
  bool finished = false;
  @try {
    GuardWindows(/*force=*/true);
    if (g_drawn_windows) {
      [g_host.contentView layoutSubtreeIfNeeded];
    } else {
      [g_host orderBack:nil];
    }
    [g_host makeFirstResponder:g_editor];
    SettleAll();
    RunSteps(steps);
    finished = true;
  } @catch (NSException *e) {
    // A timed-out wait recorded its own failure.
    if (!g_cancelled && !g_unsafe && ![e.name isEqualToString:kSettleTimeout]) {
      Expect(false, "exception " + Str(e.description));
    }
  }
  // A scenario can throw after a focus notification but before the next
  // guard. Inspect even that exit, before considering any retry.
  if (!g_cancelled && !g_unsafe) {
    @try {
      GuardWindows(/*force=*/true);
    } @catch (NSException *e) {
      if (!g_cancelled && !g_unsafe) {
        g_unsafe = true;
        Expect(false, "window safety check failed " + Str(e.description));
      }
    }
  }
  if (g_cancelled) {
    StopScorer();
    WriteJson(name, "SKIP", "window safety stop in another scenario");
    return 0;
  }
  if (finished && !g_unsafe && g_scenario_checks == 0) {
    DefinitionError("the scenario checks something of its own");
  }
  Expect(g_controller.verifiedKeyCount == g_sent, "every key reached the Swift input driver",
         std::to_string(g_controller.verifiedKeyCount) + "/" + std::to_string(g_sent));
  Expect(g_sent == g_delivered, "every posted key reached the editor",
         std::to_string(g_delivered) + "/" + std::to_string(g_sent));
  // Launching is never enabled here (#282). The window guard already stopped
  // the scenario at the first refused request; this names it in the report.
  Expect(mozc::RefusedMacLaunches() == 0, "nothing outside the editor was asked to open",
         mozc::LastRefusedMacLaunch());
  Expect(g_became_key.empty(), "no window took the keyboard", Join(g_became_key));
  Expect(g_shown.empty(), "no window showed on the person's screens", Join(g_shown));
  Expect(g_became_active == 0, "the editor never became the active app",
         std::to_string(g_became_active) + " times");
  if (g_foreign_keys)
    g_log << "ignored " << g_foreign_keys << " key events from the keyboard" << std::endl;
  [g_host orderOut:nil];

  // "known_issue": the listed expectations are known to fail today. They are
  // reported as KNOWN, and as FIXED once they pass, so the entry can go.
  auto is_known = [&](const Check &c) {
    return c.own && std::find(known.begin(), known.end(), c.what) != known.end();
  };
  // Each listed check is exactly one comparison the scenario made. One that
  // was not reached, as the scenario stopped early, keeps that failure.
  if (finished && !g_unsafe) {
    for (const auto &k : known) {
      const auto made = std::count_if(g_checks.begin(), g_checks.end(), [&](const Check &c) {
        return c.own && c.what == k;
      });
      if (made == 0) DefinitionError("known_issue matches no check of the scenario: " + k);
      if (made > 1) DefinitionError("known_issue matches more than one check: " + k);
    }
  }
  // No known_issue entry may suppress a window, keyboard or activation
  // failure, or a mistake in the scenario itself.
  bool failed = g_unsafe || g_definition_errors > 0, known_failed = false, known_seen = false;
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
  if (!StopScorer() && !g_unsafe) {
    WriteJson(name, "FAIL", kScorerStopTimeout);
    return 2;
  }
  g_log << "RESULT " << status << " keys=" << g_sent << std::endl;
  WriteJson(name, status,
            g_unsafe ? (mozc::RefusedMacLaunches() ? "launch safety stop" : "window safety stop")
            // A mistake found after the run is the reason, not the issue's why.
            : g_definition_errors ? ""
                                  : Str(known_issue[@"why"]));
  return g_unsafe ? kSafetyStop : g_definition_errors ? 2 : (failed ? 1 : 0);
}

// verify.zsh counts the lines that start with a verdict, from this report
// and Session's (session_matrix.py report_lines) alike: a value printed in
// it, such as a document's text, keeps its line breaks escaped.
std::string OneLine(NSString *value) {
  std::string line;
  for (char c : Str(value)) {
    if (c == '\r') line += "\\r";
    else if (c == '\n') line += "\\n";
    else line += c;
  }
  return line;
}

std::string Flag(int argc, char **argv, const std::string &name) {
  const std::string prefix = "--" + name + "=";
  for (int i = 1; i < argc; ++i) {
    const std::string a = argv[i];
    if (a.starts_with(prefix)) return a.substr(prefix.size());
  }
  return "";
}

}  // namespace

int main(int argc, char **argv) {
  @autoreleasepool {
    if (Flag(argc, argv, "print_input") == "1") {
      std::cout << kInputController << std::endl;
      return 0;
    }
    const std::string scenarios_path = Flag(argc, argv, "scenarios");
    const std::string out = Flag(argc, argv, "out");
    const std::string only = Flag(argc, argv, "only");
    const bool child = !Flag(argc, argv, "child").empty();
    g_stop_marker = fs::path(out) / ".safety-stop";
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
    // Cover both the runner and its children before any scorer is launched.
    if (!g_manual) mozc::mac::WatchCheckerParent([] { _exit(3); });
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
      // Anything else stays, and RunScenario refuses it: an empty list would
      // otherwise drop the scenario without a word.
      if (![variants isKindOfClass:NSDictionary.class] || variants.count == 0) {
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

    // One process per scenario: each gets a fresh engine and profile. With
    // --jobs, each slot also gets its own Zenz scorer (see
    // zenz/zenz_unix_socket_path.cc).
    const auto launch = [&](const std::string &name, int slot) -> NSTask * {
      NSTask *task = [NSTask new];
      task.executableURL = [NSURL fileURLWithPath:NS(fs::absolute(argv[0]).string())];
      task.arguments = @[
        NS("--scenarios=" + scenarios_path), NS("--out=" + out), NS("--only=" + name), @"--child=1",
        NS("--zenz_runtime=" + g_zenz_runtime), NS(std::string("--trace=") + (g_trace ? "1" : ""))
      ];
      if (slot >= 0) {
        NSMutableDictionary *env = [NSProcessInfo.processInfo.environment mutableCopy];
        env[@"TITIQ_VERIFY_ZENZ_SLOT"] = NS(std::to_string(slot));
        task.environment = env;
      }
      task.standardError = [NSFileHandle fileHandleWithNullDevice];
      return [task launchAndReturnError:nil] ? task : nil;
    };
    const auto read_result = [&](const std::string &name) -> NSDictionary * {
      NSData *json =
          [NSData dataWithContentsOfFile:NS((fs::path(out) / name / "result.json").string())];
      return json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:nil] : nil;
    };
    int failed = 0;
    const auto report = [&](const Attempt &attempt, NSDictionary *result, int code) {
      std::string status = Str(result[@"status"]);
      if (code || (status != "PASS" && status != "FIXED" && status != "SKIP" && status != "KNOWN")) {
        status = "FAIL";
        ++failed;
      }
      std::cout << status << " " << OneLine(NS(attempt.name));
      if (attempt.retry) std::cout << "  (run again alone)";
      if (!result) std::cout << "  (no result, exit " << code << ")";
      if (code == kSafetyStop) std::cout << "  (window safety stop)";
      for (NSDictionary *c in result[@"checks"]) {
        if (![c[@"ok"] boolValue] && status != "KNOWN")
          std::cout << "\n    want: " << OneLine(c[@"what"]) << "\n    got:  " << OneLine(c[@"detail"]);
      }
      if (status == "SKIP" || status == "KNOWN" || (code == 2 && result[@"reason"]))
        std::cout << "  (" << OneLine(result[@"reason"]) << ")";
      if (status == "FIXED") std::cout << "  (the known issue no longer shows; remove known_issue)";
      std::cout << std::endl;
    };

    ScenarioQueue queue(names, jobs);
    std::vector<NSTask *> running(jobs, nil);
    std::vector<Attempt> attempts(jobs);
    int active = 0;
    while (active || queue.CanLaunch(active)) {
      // Collect every completed child before filling any slot. A child that
      // already reported an unsafe window may still be stopping its scorer.
      for (int slot = 0; slot < jobs; ++slot) {
        NSTask *task = running[slot];
        if (!task || task.isRunning) continue;
        const Attempt &attempt = attempts[slot];
        NSDictionary *result = read_result(attempt.name);
        const int code = [result[@"safety_stop"] boolValue] ? kSafetyStop
                         : task.terminationReason == NSTaskTerminationReasonExit
                             ? task.terminationStatus
                             : -1;
        if (queue.Finish(attempt, code, Str(result[@"status"]))) {
          report(attempt, result, code);
        }
        running[slot] = nil;
        --active;
      }
      for (int slot = 0; slot < jobs && queue.CanLaunch(active); ++slot) {
        if (running[slot]) continue;
        if (SafetyStopRequested()) {
          queue.Stop();
          break;
        }
        attempts[slot] = queue.Take();
        const Attempt &attempt = attempts[slot];
        if (attempt.retry) {
          // A second attempt must never reuse a directory or its result.
          std::error_code ec;
          fs::rename(fs::path(out) / attempt.name,
                     fs::path(out) / (attempt.name + ".first_try"), ec);
          if (ec) {
            std::cout << "FAIL " << attempt.name << "  (cannot keep first try)" << std::endl;
            ++failed;
            continue;
          }
        }
        running[slot] = launch(attempt.name, jobs == 1 || attempt.retry ? -1 : slot);
        if (running[slot]) {
          ++active;
        } else {
          std::cout << "FAIL " << attempt.name << "  (could not launch)" << std::endl;
          ++failed;
        }
      }
      if (active) usleep(20 * 1000);
    }
    if (queue.stopped() || SafetyStopRequested()) {
      for (const Attempt &attempt : queue.pending()) {
        // Pending retries already failed. Their original reports stay put.
        std::cout << (attempt.retry ? "FAIL " : "SKIP ") << attempt.name
                  << "  (window safety stop)" << std::endl;
      }
      std::cerr << "LiveEditor stopped for window safety" << std::endl;
      return kSafetyStop;
    }
    return failed ? 1 : 0;
  }
}
