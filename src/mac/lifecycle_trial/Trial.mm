// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <InputMethodKit/InputMethodKit.h>

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <memory>
#include <string>
#include <utility>

#include "absl/flags/declare.h"
#include "absl/flags/flag.h"
#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "base/system_util.h"
#include "base/version.h"
#include "client/client.h"
#include "config/config_handler.h"
#include "engine/engine.h"
#include "data_manager/oss/oss_data_manager.h"
#include "ipc/ipc.h"
#include "mac/KeyCodeMap.h"
#include "mac/lifecycle_trial_swift-Swift.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "session/session_handler.h"

ABSL_DECLARE_FLAG(int32_t, create_session_min_interval);

namespace {
using mozc::commands::Command;
using mozc::commands::Context;
using mozc::commands::Input;
using mozc::commands::KeyEvent;
using mozc::commands::Output;

void Check(bool ok, const char* message) {
  if (!ok) {
    std::fprintf(stderr, "FAIL %s\n", message);
    std::exit(1);
  }
}

class NoLauncher final : public mozc::client::ServerLauncherInterface {
 public:
  bool StartServer(mozc::client::ClientInterface*) override { return true; }
  bool ForceTerminateServer(absl::string_view) override { return false; }
  bool WaitServer(uint32_t) override { return false; }
  void OnFatal(ServerErrorType) override {}
  std::string server_program() const override { return {}; }
  void set_suppress_error_dialog(bool) override {}
};

// Only the transport is substituted; Client serializes real requests and
// SessionHandler dispatches into the real Session/Engine. No Mach connection.
class Loopback final : public mozc::IPCClientFactoryInterface {
 public:
  explicit Loopback(std::unique_ptr<mozc::Engine> engine) : handler_(std::move(engine)) {}

  std::unique_ptr<mozc::IPCClientInterface> NewClient(absl::string_view name) override {
    return NewClient(name, "");
  }
  std::unique_ptr<mozc::IPCClientInterface> NewClient(absl::string_view,
                                                     absl::string_view) override {
    return std::make_unique<Connection>(*this);
  }
  std::function<void()> after_reply;
  std::function<void()> after_open;
  int sent = 0;
  int results = 0;
  uint64_t last_session = 0;
  Context last_context;
  bool lose_reply = false;

 private:
  class Connection final : public mozc::IPCClientInterface {
   public:
    explicit Connection(Loopback& owner) : owner_(owner) {}
    bool Connected() const override { return true; }
    uint32_t GetServerProtocolVersion() const override { return mozc::IPC_PROTOCOL_VERSION; }
    absl::string_view GetServerProductVersion() const override { return version_; }
    uint32_t GetServerProcessId() const override { return 0; }
    mozc::IPCErrorType GetLastIPCError() const override {
      return timed_out_ ? mozc::IPC_TIMEOUT_ERROR : mozc::IPC_NO_ERROR;
    }
    bool Call(absl::string_view wire, std::string* result, absl::Duration) override {
      Command c;
      if (!c.mutable_input()->ParseFromString(wire)) return false;
      const auto& input = c.input();
      const bool key = input.type() == Input::SEND_KEY &&
          (input.key().has_key_code() || input.key().special_key() == KeyEvent::ENTER);
      if (!owner_.handler_.EvalCommand(&c)) return false;
      if (input.type() == Input::SEND_KEY && input.key().special_key() == KeyEvent::ON) {
        auto opened = std::exchange(owner_.after_open, {});
        if (opened) opened();
      }
      if (key) {
        ++owner_.sent;
        if (c.output().has_result()) ++owner_.results;
        owner_.last_session = input.id();
        owner_.last_context = input.context();
        auto after = std::exchange(owner_.after_reply, {});
        if (after) after();
        if (std::exchange(owner_.lose_reply, false)) {
          timed_out_ = true;
          return false;
        }
      }
      return c.output().SerializeToString(result);
    }
   private:
    Loopback& owner_;
    bool timed_out_ = false;
    const std::string version_ = mozc::Version::GetMozcVersion();
  };
  mozc::SessionHandler handler_;
};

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
}  // namespace

@interface TQKeyPacket : NSObject {
 @public
  KeyEvent key;
}
@end
@implementation TQKeyPacket
@end

@interface TQSessionHandle : NSObject {
 @public
  std::unique_ptr<mozc::client::Client> client;
}
@end
@implementation TQSessionHandle
@end

// An alternate test-only IMK entry. No symbol or method from the product
// controller is linked. Key mapping and one host primitive are factual ports.
@interface TQTrialController : IMKInputController <TQTrialPort>
@property(nonatomic, weak) NSTextView* observedHost;  // Physical test host fact.
@property(nonatomic) BOOL secure;
@property(nonatomic, readonly) int marks;
@property(nonatomic, readonly) int inserts;
- (instancetype)initWithLoopback:(Loopback*)loop;
@end

@implementation TQTrialController {
  Loopback* _loop;
  TQTrialLifecycle* _lifecycle;
  KeyCodeMap* _map;
  int _marks;
  int _inserts;
}
- (instancetype)initWithLoopback:(Loopback*)loop {
  self = [super init];
  if (self) {
    _loop = loop;
    _lifecycle = [TQTrialLifecycle new];
    _map = [KeyCodeMap new];
  }
  return self;
}
- (int)marks { return _marks; }
- (int)inserts { return _inserts; }
- (void)activateServer:(id)sender {
  NSNumber* opening = [_lifecycle beginActivation:sender];
  if (!opening) return;  // No new lease for a repeated notice in the same field.
  TQSessionHandle* handle = [TQSessionHandle new];
  handle->client = std::make_unique<mozc::client::Client>();
  handle->client->SetIPCClientFactory(_loop);
  handle->client->SetServerLauncher(std::make_unique<NoLauncher>());
  KeyEvent init;
  init.set_special_key(KeyEvent::ON);
  init.set_mode(mozc::commands::HIRAGANA);
  Output result;
  // Every activation in this synthetic editor gets an isolated Mozc session.
  // This is setup, not retry, and never reuses the interrupted field's session.
  const bool ready = handle->client->SendKey(init, &result) &&
      result.error_code() == Output::SESSION_SUCCESS;
  [_lifecycle finishActivation:opening session:ready ? handle : nil];
}
- (void)deactivateServer:(id)sender { [_lifecycle deactivateHost:sender]; }

- (BOOL)handleEvent:(NSEvent*)event client:(id)sender {
  if (event.type != NSEventTypeKeyDown) return NO;
  TQKeyPacket* packet = [TQKeyPacket new];
  if (![_map getMozcKeyCodeFromKeyEvent:event toMozcKeyEvent:&packet->key] ||
      !(packet->key.special_key() == KeyEvent::ENTER ||
        (packet->key.has_key_code() && packet->key.key_code() >= 'a' &&
         packet->key.key_code() <= 'z' && packet->key.modifier_keys_size() == 0))) {
    return NO;
  }
  packet->key.set_mode(mozc::commands::HIRAGANA);
  return [_lifecycle handleKey:packet host:sender port:self];
}

- (TQTrialObserved*)trialObserveHost:(id)host
                      authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead {
  NSTextView* sender = host;
  NSValue* mark = nil;
  NSValue* caret = nil;
  NSString* text = nil;
  const BOOL startedSecure = self.secure;
  @try {
    if (self.observedHost == sender) {
      const NSRange marked = sender.markedRange;
      mark = [NSValue valueWithRange:marked];
      TQTrialObserved* metadata =
          [[TQTrialObserved alloc] initWithHost:self.observedHost secure:startedSecure || self.secure
                                        marked:mark markedText:nil caret:nil];
      if (authorizeRead(metadata)) {
        if (marked.length == 0) {
          caret = [NSValue valueWithRange:sender.selectedRange];
        } else if (marked.location != NSNotFound) {
          NSRange reported = NSMakeRange(NSNotFound, 0);
          NSAttributedString* selected =
              [sender attributedSubstringForProposedRange:marked actualRange:&reported];
          if (selected && NSEqualRanges(marked, reported)) text = selected.string;
        }
      }
    }
  } @catch (NSException* failure) {
    mark = nil; caret = nil; text = nil;
  }
  const BOOL secure = startedSecure || self.secure;
  return [[TQTrialObserved alloc] initWithHost:self.observedHost secure:secure marked:mark
                                   markedText:secure ? nil : text caret:secure ? nil : caret];
}

- (TQTrialReply*)trialSend:(id)key session:(id)handle secure:(BOOL)secure {
  TQKeyPacket* packet = key;
  TQSessionHandle* session = handle;
  Context context;
  if (secure) context.set_input_field_type(Context::PASSWORD);
  Output out;
  const bool ok = session->client->SendKeyWithContext(packet->key, context, &out);
  NSString* result = out.has_result() ? String(out.result().value()) : nil;
  NSMutableString* preedit = nil;
  bool valid = !out.has_result() || result != nil;
  if (out.preedit().segment_size() > 0) {
    preedit = [NSMutableString string];
    for (const auto& seg : out.preedit().segment()) {
      NSString* part = String(seg.value());
      if (!part) { valid = false; break; }
      [preedit appendString:part];
    }
  }
  const bool has_other =
      out.has_deletion_range() || out.has_url() || out.has_callback() ||
      out.has_launch_tool_mode();
  return [[TQTrialReply alloc] initReceived:ok && valid consumed:out.consumed()
                             hasOtherEffects:has_other result:result
                          resultCursorOffset:out.result().cursor_offset()
                                     preedit:preedit
                           preeditCaretUTF16:UTF16Caret(preedit, out.preedit().cursor())];
}

- (TQTrialWrite)trialOffer:(TQTrialEdit*)edit host:(id)host
            authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead
                authorize:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorize {
  NSTextView* sender = host;
  TQTrialObserved* now = [self trialObserveHost:sender authorizeRead:authorizeRead];
  if (!authorize(now)) return TQTrialWriteNotOffered;
  // No host getter after authorizing; one attempted AppKit action.
  @try {
    if (edit.isCommit) {
      ++_inserts;
      [sender insertText:edit.text replacementRange:edit.replacement];
    } else {
      ++_marks;
      [sender setMarkedText:edit.text selectedRange:NSMakeRange(edit.caretUTF16, 0)
           replacementRange:edit.replacement];
    }
    return TQTrialWriteReturned;
  } @catch (NSException* failure) {
    return TQTrialWriteUnknown;
  }
}
@end

@interface TQTrialTextView : NSTextView
@property(nonatomic, copy) void (^duringMarkedRange)(void);
@property(nonatomic, copy) void (^duringMarkedWrite)(void);
@end

@implementation TQTrialTextView
- (NSRange)markedRange {
  NSRange mark = [super markedRange];
  void (^hook)(void) = self.duringMarkedRange;
  self.duringMarkedRange = nil;
  if (hook) hook();
  return mark;
}
- (void)setMarkedText:(id)value selectedRange:(NSRange)selection
     replacementRange:(NSRange)replacement {
  [super setMarkedText:value selectedRange:selection replacementRange:replacement];
  void (^hook)(void) = self.duringMarkedWrite;
  self.duringMarkedWrite = nil;
  if (hook) hook();
}
@end

namespace {
TQTrialTextView* Field() {
  return [[TQTrialTextView alloc] initWithFrame:NSMakeRect(0, 0, 220, 80)];
}
void Focus(TQTrialController* c, NSTextView* view) {
  if (NSTextView* previous = c.observedHost) [c deactivateServer:previous];
  c.observedHost = view;
  [c activateServer:view];
}
BOOL Send(TQTrialController* c, NSTextView* v, unsigned short code, NSString* chars) {
  NSEvent* e = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
                       modifierFlags:0 timestamp:0 windowNumber:0 context:nil
                       characters:chars charactersIgnoringModifiers:chars
                       isARepeat:NO keyCode:code];
  return [c handleEvent:e client:v];
}

void Run(Loopback& server) {
  TQTrialController* c = [[TQTrialController alloc] initWithLoopback:&server];
  TQTrialTextView* a = Field();
  TQTrialTextView* b = Field();
  Focus(c, a);
  server.after_reply = [=] { [c activateServer:a]; };  // Same-field notice is not a switch.
  Check(Send(c, a, kVK_ANSI_A, @"a"), "typing must be consumed");
  Check([a.string isEqualToString:@"あ"] && a.hasMarkedText && a.markedRange.length == 1,
        "ordinary typing produces a Cocoa mark");
  Check(Send(c, a, kVK_Return, @"\r"), "Enter must be consumed");
  Check([a.string isEqualToString:@"あ"] && !a.hasMarkedText &&
        c.inserts == 1 && server.results == 1, "Enter commits exactly once");
  std::puts("PASS key, mark, enter (real Client/Session, Cocoa NSTextView)");

  for (bool revisit : {false, true}) {
    a = Field(); b = Field();
    Focus(c, a);
    const int offerings = c.marks;
    server.after_reply = [=] { Focus(c, b); if (revisit) Focus(c, a); };
    Check(Send(c, a, kVK_ANSI_A, @"a"), "stale delivered key must not be delegated");
    const uint64_t old_session = server.last_session;
    Check(c.marks == offerings && a.string.length == 0 && b.string.length == 0,
          "A→B or A→B→A old reply may not write any field");
    NSTextView* next = revisit ? a : b;
    Check(Send(c, next, kVK_ANSI_I, @"i") && [next.string isEqualToString:@"い"] &&
          server.last_session != old_session && c.marks == offerings + 1,
          "a fresh edit accepts only its own reply in its fresh session");
  }
  a = Field(); b = Field();
  Focus(c, a);
  Check(Send(c, a, kVK_ANSI_A, @"a") && a.hasMarkedText, "stale-Enter setup");
  const int active_commits = server.results;
  const int host_commits = c.inserts;
  server.after_reply = [=] { Focus(c, b); Focus(c, a); };
  Check(Send(c, a, kVK_Return, @"\r") && server.results == active_commits + 1 &&
        c.inserts == host_commits && a.hasMarkedText && b.string.length == 0,
        "old Enter result for A cannot commit after A→B→A");

  a = Field(); b = Field();
  server.after_open = [=] { Focus(c, b); };
  Focus(c, a);
  Check(!Send(c, a, kVK_ANSI_A, @"a") && Send(c, b, kVK_ANSI_I, @"i") &&
        a.string.length == 0 && [b.string isEqualToString:@"い"],
        "older activation cannot finish/replace a newer activation during Mozc ON");
  std::puts("PASS stale preedit/Enter, A→B and A→B→A, new Session and activation");

  a = Field(); b = Field();
  Focus(c, a);
  const int offers = c.marks;
  __weak TQTrialController* weak = c;
  __weak TQTrialTextView* weak_a = a;
  server.after_reply = [=] {
    weak_a.duringMarkedRange = ^{ Focus(weak, b); Focus(weak, weak_a); };
  };
  Check(Send(c, a, kVK_ANSI_A, @"a") && c.marks == offers &&
        a.string.length == 0 && b.string.length == 0, "pre-write getter reentry rejects stale ticket");
  a.duringMarkedWrite = ^{ Focus(weak, b); };
  Check(Send(c, a, kVK_ANSI_A, @"a") && c.marks == offers + 1 &&
        [a.string isEqualToString:@"あ"] && b.string.length == 0,
        "one old write may finish in A; after it no old effect may go to B");
  Check(Send(c, b, kVK_ANSI_I, @"i") && [b.string isEqualToString:@"い"],
        "write reentry does not update B's mark state");
  a = Field();
  Focus(c, a);
  Check(Send(c, a, kVK_ANSI_A, @"a") && a.hasMarkedText, "marked retarget setup");
  const int n = c.inserts;
  server.after_reply = [=] {
    [a setMarkedText:@"い" selectedRange:NSMakeRange(1, 0)
              replacementRange:NSMakeRange(0, 1)];
  };
  Check(Send(c, a, kVK_Return, @"\r") && [a.string isEqualToString:@"い"] &&
        a.hasMarkedText && c.inserts == n, "same-range/same-length new text is not the old mark");

  a = Field();
  Focus(c, a);
  const int before_native = c.marks;
  server.after_reply = [=] {
    Check(!Send(c, a, kVK_ANSI_I, @"i"), "same-field reentry is given to the app");
    [a insertText:@"X" replacementRange:NSMakeRange(0, 0)];
  };
  Check(Send(c, a, kVK_ANSI_A, @"a") && c.marks == before_native &&
        [a.string isEqualToString:@"X"], "delegation invalidates the old response");
  std::puts("PASS getter/write reentry, same-length mark, and same-field delegation");

  a = Field();
  Focus(c, a);
  c.secure = YES;
  Check(Send(c, a, kVK_ANSI_A, @"a") &&
        server.last_context.input_field_type() == Context::PASSWORD &&
        !server.last_context.has_preceding_text() &&
        !server.last_context.has_zenz_preceding_text(), "protected key sends PASSWORD only");
  c.secure = NO;

  a = Field();
  Focus(c, a);
  const int sent = server.sent;
  const int previous_marks = c.marks;
  server.lose_reply = true;
  Check(Send(c, a, kVK_ANSI_A, @"a"), "uncertain result must not be echoed as a native key");
  Check(server.sent == sent + 1 && c.marks == previous_marks && a.string.length == 0,
        "uncertain result sent once and never applied");
  Check(!Send(c, a, kVK_ANSI_A, @"a") && server.sent == sent + 1,
        "old unknown lease never sends again");
  std::puts("PASS protected key and unknown transport outcome");
}
}  // namespace

int main() {
  @autoreleasepool {
    const char* profile = std::getenv("TITIQ_TRIAL_PROFILE");
    Check(profile && std::string(profile).starts_with("/private/tmp/titiq-swift-entry-trial."),
          "requires a disposable trial profile");
    NSArray* contents = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:[NSString stringWithUTF8String:profile] error:nullptr];
    Check(contents && contents.count == 0, "trial profile must exist and be empty");
    mozc::SystemUtil::SetUserProfileDirectory(profile);
    absl::SetFlag(&FLAGS_create_session_min_interval, 0);
    auto config = mozc::config::ConfigHandler::GetCopiedConfig();
    config.set_session_keymap(mozc::config::Config::MACOS);
    config.set_incognito_mode(true);
    config.set_use_live_conversion(false);
    config.set_use_auto_conversion(false);
    config.set_use_zenz_live_correction(false);
    mozc::config::ConfigHandler::SetConfig(config);
    auto engine = mozc::Engine::CreateEngine(std::make_unique<const mozc::oss::OssDataManager>());
    Check(engine.ok(), "test-only Mozc engine created");
    [NSApplication sharedApplication];  // No app activation/window/IME registration.
    Loopback loop(std::move(engine).value());
    Run(loop);
    return 0;
  }
}
