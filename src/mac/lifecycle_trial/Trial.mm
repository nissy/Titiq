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
#include <string_view>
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
#include "mac/lifecycle_trial/WireFacts.h"
#include "mac/lifecycle_trial_swift-Swift.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "session/session_handler.h"

ABSL_DECLARE_FLAG(int32_t, create_session_min_interval);
ABSL_DECLARE_FLAG(bool, use_history_rewriter);

namespace {
using mozc::commands::Command;
using mozc::commands::Context;
using mozc::commands::Input;
using mozc::commands::KeyEvent;
using mozc::commands::Output;
using mozc::commands::SessionCommand;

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
  std::function<void()> before_key;
  std::function<void()> after_reply;
  std::function<void()> after_open;
  int sent = 0;
  int probes = 0;
  int commands = 0;  // Count wire attempts, including failed or unexpected RESETs.
  int results = 0;
  uint64_t last_session = 0;
  Context last_context;
  Output last_output;
  bool lose_reply = false;
  bool fail_open = false;
  int opens = 0;
  std::vector<std::pair<uint64_t, KeyEvent::SpecialKey>> mode_requests;
  Output last_mode_output;
  uint32_t last_code = 0;
  KeyEvent::SpecialKey last_special = KeyEvent::NO_SPECIALKEY;
  std::function<void(Output&)> scripted_reply;
  std::function<bool(const Input&, Output&)> undo_reply;
  std::function<void(const Input&, Output&)> correction_reply;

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
      // Session can strengthen a declaration in-place. Record what the
      // client transmitted before evaluation, not the updated request.
      const auto wire_context = input.context();
      if (input.type() == Input::TEST_SEND_KEY) ++owner_.probes;
      if (input.type() == Input::SEND_COMMAND) ++owner_.commands;
      const bool key = input.type() == Input::SEND_KEY &&
          input.key().special_key() != KeyEvent::ON && input.key().special_key() != KeyEvent::OFF;
      if (input.type() == Input::SEND_KEY &&
          (input.key().special_key() == KeyEvent::ON || input.key().special_key() == KeyEvent::OFF)) {
        owner_.mode_requests.emplace_back(input.id(), input.key().special_key());
      }
      if (key) {
        auto notice = std::exchange(owner_.before_key, {});
        if (notice) notice();
      }
      if (!owner_.handler_.EvalCommand(&c)) return false;
      if (input.type() == Input::SEND_KEY &&
          (input.key().special_key() == KeyEvent::ON || input.key().special_key() == KeyEvent::OFF)) {
        owner_.last_mode_output = c.output();
      }
      if (owner_.correction_reply && input.type() == Input::SEND_COMMAND) {
        owner_.correction_reply(input, *c.mutable_output());
      }
      if (owner_.undo_reply && input.type() == Input::SEND_COMMAND &&
          (input.command().type() == SessionCommand::PREPARE_UNDO ||
           input.command().type() == SessionCommand::UNDO)) {
        if (!owner_.undo_reply(input, *c.mutable_output())) {
          timed_out_ = true;
          return false;
        }
      }
      if (input.type() == Input::SEND_KEY && input.key().special_key() == KeyEvent::ON) {
        ++owner_.opens;
        if (std::exchange(owner_.fail_open, false)) c.mutable_output()->set_error_code(Output::SESSION_FAILURE);
        auto opened = std::exchange(owner_.after_open, {});
        if (opened) opened();
      }
      if (key) {
        ++owner_.sent;
        owner_.last_code = input.key().key_code();
        owner_.last_special = input.key().special_key();
        auto script = std::exchange(owner_.scripted_reply, {});
        if (script) script(*c.mutable_output());
        owner_.last_output = c.output();
        if (c.output().has_result()) ++owner_.results;
        owner_.last_session = input.id();
        owner_.last_context = wire_context;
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

}  // namespace

@interface TQSessionHandle : NSObject {
 @public
  std::unique_ptr<mozc::client::Client> client;
  uint64_t initialID;
}
@end
@implementation TQSessionHandle
@end

@interface TQTrialTextView : NSTextView
@property(nonatomic, copy) void (^duringMarkedRange)(void);
@property(nonatomic, copy) void (^duringSpanRead)(TQTrialTextView*, NSRange, NSString*);
@property(nonatomic, copy) void (^duringMarkedWrite)(void);
@property(nonatomic, copy) void (^duringInsert)(void);
@property(nonatomic, readonly) uint64_t observationRevision;
// Fixture only: inject an external version change with no AppKit edit.
- (void)advanceExternalRevision;
@property(nonatomic) BOOL observing;
@property(nonatomic) NSUInteger reads;
@property(nonatomic) NSUInteger selectionReads;
@property(nonatomic) NSUInteger textReads;
@property(nonatomic) BOOL thin;
@property(nonatomic) NSRange offeredSelection;
@property(nonatomic) NSRange lastMarked;
@property(nonatomic) NSRange lastInserted;
@end

// An alternate test-only IMK entry. No symbol or method from the product
// controller is linked. Key mapping and one host primitive are factual ports.
@interface TQTrialController : IMKInputController <TQTrialPort>
@property(nonatomic, weak) NSTextView* observedHost;  // Physical test host fact.
@property(nonatomic) BOOL secure;
// Synthetic host declaration: nil means omitted, not false. Standard
// IMK delivery of this field is not asserted by this test.
@property(nonatomic, strong) NSNumber* privateInput;
@property(nonatomic, readonly) int marks;
@property(nonatomic, readonly) int inserts;
@property(nonatomic, readonly) int schedules;
@property(nonatomic, readonly) uint64_t scheduledTicket;
@property(nonatomic, readonly) uint32_t requestedDelay;
- (void)fireScheduledCorrection;
- (instancetype)initWithLoopback:(Loopback*)loop;
@end

@implementation TQTrialController {
  Loopback* _loop;
  TQTrialLifecycle* _lifecycle;
  TQTrialOwner* _trialOwner;
  KeyCodeMap* _map;
  int _marks;
  int _inserts;
  __weak id _scheduledHost;
  int _schedules;
  uint64_t _scheduledTicket;
  uint32_t _requestedDelay;
}
- (instancetype)initWithLoopback:(Loopback*)loop {
  self = [super init];
  if (self) {
    _loop = loop;
    _lifecycle = [TQTrialLifecycle new];
    _trialOwner = [TQTrialOwner new];
    _map = [KeyCodeMap new];
  }
  return self;
}
- (TQTrialOwner*)trialOwner { return _trialOwner; }
- (int)marks { return _marks; }
- (int)inserts { return _inserts; }
- (void)activateServer:(id)sender {
  [_lifecycle activateHost:sender port:self];
}
- (id)trialOpenSession {
  TQSessionHandle* handle = [TQSessionHandle new];
  handle->client = std::make_unique<mozc::client::Client>();
  handle->client->SetIPCClientFactory(_loop);
  mozc::commands::Capability capability;
  capability.set_text_deletion(mozc::commands::Capability::DELETE_PRECEDING_TEXT);
  handle->client->set_client_capability(capability);
  handle->client->SetServerLauncher(std::make_unique<NoLauncher>());
  KeyEvent init;
  init.set_special_key(KeyEvent::ON);
  init.set_mode(mozc::commands::HIRAGANA);
  Output result;
  // Every activation in this synthetic editor gets an isolated Mozc session.
  // This is setup, not retry, and never reuses the interrupted field's session.
  const bool ready = handle->client->SendKey(init, &result) &&
      result.error_code() == Output::SESSION_SUCCESS;
  handle->initialID = result.id();
  return ready && handle->initialID ? handle : nil;
}
- (void)deactivateServer:(id)sender { [_lifecycle deactivateHost:sender port:self]; }

- (BOOL)handleEvent:(NSEvent*)event client:(id)sender {
  TQTrialKeyIntent intent = TQTrialKeyIntentOrdinary;
  TQKeyPacket* packet = TrialKey(_map, event, intent);
  if (!packet) return NO;
  return [_lifecycle handleKey:packet code:packet->key.key_code() intent:intent host:sender port:self];
}

- (TQTrialObserved*)trialObserveHost:(id)host query:(TQTrialQuery*)query
                           isCurrent:(NS_NOESCAPE BOOL (^)(TQTrialHostPhase))isCurrent
                       authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead {
  const auto unavailable = [] {
    return [[TQTrialObserved alloc] initWithHost:nil secure:YES
        marked:nil text:nil caret:nil length:nil revision:nil];
  };
  const auto live = [&] { return isCurrent(TQTrialHostPhaseObservation); };
  if (!live()) return unavailable();
  NSTextView* sender = host;
  NSValue* probe = query.probe;
  NSValue* mark = nil;
  NSValue* caret = nil;
  NSString* text = nil;
  NSNumber* length = nil;
  BOOL secure = self.secure;
  TQTrialTextView* tracked =
      !secure && [sender isKindOfClass:TQTrialTextView.class] ? (TQTrialTextView*)sender : nil;
  if (!live()) return unavailable();
  secure = secure || self.secure;
  const uint64_t before = !secure && tracked ? tracked.observationRevision : 0;
  if (!live()) return unavailable();
  const auto mayRead = [&] {
    if (!live()) return false;
    secure = secure || self.secure;
    TQTrialObserved* fact = [[TQTrialObserved alloc]
        initWithHost:self.observedHost secure:secure marked:mark text:nil caret:nil length:nil revision:nil];
    return live() && authorizeRead(fact) && live();
  };
  @try {
    if (self.observedHost == sender && live()) {
      const NSRange marked = sender.markedRange;
      mark = [NSValue valueWithRange:marked];
      if (query.needsLength && mayRead()) {
        NSTextStorage* storage = sender.textStorage;
        if (storage && mayRead()) length = @(storage.length);
      }
      const NSRange inspect = probe ? probe.rangeValue : marked;
      if (inspect.location != NSNotFound && inspect.length != 0 && mayRead()) {
        NSRange reported = NSMakeRange(NSNotFound, 0);
        NSAttributedString* selected =
            [sender attributedSubstringForProposedRange:inspect actualRange:&reported];
        if (selected && NSEqualRanges(inspect, reported)) text = selected.string;
      }
      if ((marked.length == 0 || query.needsCaret) && mayRead()) {
        caret = [NSValue valueWithRange:sender.selectedRange];
      }
    }
  } @catch (NSException* failure) {
    mark = nil; caret = nil; text = nil; length = nil;
  }
  if (!live()) return unavailable();
  secure = secure || self.secure;
  NSNumber* revision = nil;
  if (!secure && tracked) {
    const uint64_t after = tracked.observationRevision;
    if (!live()) return unavailable();
    secure = secure || self.secure;
    if (!secure && before == after) revision = @(before);
  }
  return [[TQTrialObserved alloc] initWithHost:self.observedHost secure:secure marked:mark
                                         text:secure ? nil : text caret:secure ? nil : caret
                                       length:secure ? nil : length revision:revision];
}

- (TQTrialReply*)trialSend:(id)key session:(id)handle secure:(BOOL)secure {
  TQKeyPacket* packet = key;
  TQSessionHandle* session = handle;
  Context context;
  if (secure) context.set_input_field_type(Context::PASSWORD);
  if (self.privateInput) context.set_is_private_input(self.privateInput.boolValue);
  Output out;
  const bool ok = session->client->SendKeyWithContext(packet->key, context, &out);
  return ReplyFacts(ok, out);
}
// Manual timer port. It intentionally permits duplicate delivery so that
// the Swift owner, not this adapter, is responsible for single consumption.
- (int)schedules { return _schedules; }
- (uint64_t)scheduledTicket { return _scheduledTicket; }
- (uint32_t)requestedDelay { return _requestedDelay; }
- (void)trialSchedule:(uint64_t)ticket host:(id)host delay:(uint32_t)delay {
  ++_schedules;
  _scheduledTicket = ticket;
  _scheduledHost = host;
  _requestedDelay = delay;
}
- (void)fireScheduledCorrection {
  if (id host = _scheduledHost) [_lifecycle wake:_scheduledTicket host:host port:self];
}
- (TQTrialReply*)trialPoll:(id)payload session:(id)handle {
  TQSessionHandle* session = handle;
  TQCorrectionPacket* packet = payload;
  Context context;
  if (self.privateInput) context.set_is_private_input(self.privateInput.boolValue);
  Output out;
  const bool ok = session->client->SendCommandWithContext(packet->command, context, &out);
  return ReplyFacts(ok, out);
}
- (TQTrialReply*)trialInputMode:(TQTrialInputMode)mode session:(id)handle {
  TQSessionHandle* session = handle;
  Output out;
  const bool ok = session->client->SendKey(TrialModeKey(mode), &out) &&
      session->initialID && out.id() == session->initialID &&
      out.error_code() == Output::SESSION_SUCCESS;
  return ReplyFacts(ok, out);
}
- (TQTrialReply*)trialUndo:(uint64_t)tag session:(id)handle prepare:(BOOL)prepare {
  TQSessionHandle* session = handle;
  SessionCommand request;
  request.set_type(prepare ? SessionCommand::PREPARE_UNDO : SessionCommand::UNDO);
  request.set_undo_id(tag);
  Output out;
  const bool ok = session->client->SendCommand(request, &out);
  return ReplyFacts(ok, out);
}

- (TQTrialWrite)trialOffer:(TQTrialEdit*)edit host:(id)host query:(TQTrialQuery*)query
                isCurrent:(NS_NOESCAPE BOOL (^)(TQTrialHostPhase))isCurrent
            authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead
                authorize:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorize {
  NSTextView* sender = host;
  TQTrialObserved* now = [self trialObserveHost:sender query:query isCurrent:isCurrent
                                 authorizeRead:authorizeRead];
  if (!isCurrent(TQTrialHostPhaseObservation) || !authorize(now) ||
      !isCurrent(TQTrialHostPhaseAuthorizedWrite)) return TQTrialWriteNotOffered;
  // No host getter after authorizing; one attempted AppKit action.
  @try {
    if (edit.isCommit) {
      ++_inserts;
      [sender insertText:edit.text replacementRange:edit.replacement];
    } else {
      ++_marks;
      [sender setMarkedText:edit.styled ?: (id)edit.text selectedRange:edit.selection
           replacementRange:edit.replacement];
    }
    return TQTrialWriteReturned;
  } @catch (NSException* failure) {
    return TQTrialWriteUnknown;
  }
}
@end

@implementation TQTrialTextView {
  uint64_t _observationRevision;
}
- (uint64_t)observationRevision { return _observationRevision; }
- (void)advanceExternalRevision { ++_observationRevision; }
- (void)setString:(NSString*)text {
  ++_observationRevision;
  [super setString:text];
}
- (void)setSelectedRange:(NSRange)range {
  ++_observationRevision;
  [super setSelectedRange:range];
}
- (void)setSelectedRange:(NSRange)range affinity:(NSSelectionAffinity)affinity
          stillSelecting:(BOOL)selecting {
  ++_observationRevision;
  [super setSelectedRange:range affinity:affinity stillSelecting:selecting];
}
- (NSString*)string {
  if (_observing) { ++_reads; ++_textReads; }
  return [super string];
}
- (NSTextStorage*)textStorage {
  if (_observing) { ++_reads; ++_textReads; }
  return [super textStorage];
}
- (NSRange)selectedRange {
  if (_observing) { ++_reads; ++_selectionReads; }
  return [super selectedRange];
}
- (NSArray<NSValue*>*)selectedRanges {
  if (_observing) { ++_reads; ++_selectionReads; }
  return [super selectedRanges];
}
- (NSAttributedString*)attributedSubstringForProposedRange:(NSRange)r actualRange:(NSRangePointer)actual {
  if (_observing) { ++_reads; ++_textReads; }
  NSAttributedString* value = [super attributedSubstringForProposedRange:r actualRange:actual];
  if (self.duringSpanRead) self.duringSpanRead(self, r, value.string);
  return value;
}
- (void)insertText:(id)value replacementRange:(NSRange)r {
  ++_observationRevision;
  self.lastInserted = r;
  [super insertText:value replacementRange:r];
  void (^hook)(void) = self.duringInsert;
  self.duringInsert = nil;
  if (hook) hook();
}
- (NSRange)markedRange {
  NSRange mark = [super markedRange];
  void (^hook)(void) = self.duringMarkedRange;
  self.duringMarkedRange = nil;
  if (hook) hook();
  return mark;
}
- (void)setMarkedText:(id)value selectedRange:(NSRange)selection
     replacementRange:(NSRange)replacement {
  ++_observationRevision;
  self.lastMarked = replacement;
  self.offeredSelection = selection;
  self.thin = [value isKindOfClass:NSAttributedString.class] && [value length] > 0;
  if (self.thin) {
    [static_cast<NSAttributedString*>(value) enumerateAttribute:NSUnderlineStyleAttributeName
        inRange:NSMakeRange(0, [value length]) options:0
        usingBlock:^(id style, NSRange range, BOOL* stop) {
          if ([style integerValue] != NSUnderlineStyleSingle) { self.thin = NO; *stop = YES; }
        }];
  }
  [super setMarkedText:value selectedRange:selection replacementRange:replacement];
  void (^hook)(void) = self.duringMarkedWrite;
  self.duringMarkedWrite = nil;
  if (hook) hook();
}
@end

// Like LiveEditor's QAView, do not send passed-through keys to the installed IME.
@interface TQDirectTrialView : TQTrialTextView
- (void)receiveDelegatedKey:(NSEvent*)event;
@property(nonatomic, readonly) int editorKeys;
@end

@implementation TQDirectTrialView {
  int _editorKeys;
}
- (NSTextInputContext*)inputContext { return nil; }
- (int)editorKeys { return _editorKeys; }
- (void)receiveDelegatedKey:(NSEvent*)event {
  ++_editorKeys;
  [super keyDown:event];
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
BOOL Send(TQTrialController* c, NSTextView* v, unsigned short code, NSString* chars,
          NSEventModifierFlags modifiers = 0) {
  NSEvent* e = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
                       modifierFlags:modifiers timestamp:0 windowNumber:0 context:nil
                       characters:chars charactersIgnoringModifiers:chars
                       isARepeat:NO keyCode:code];
  return [c handleEvent:e client:v];
}

void Observe(NSDictionary* fields);
NSArray* Range(NSRange r);

// Original SplitCommitCannotDisableTheNextFreshKey provides two output
// fixtures, not a claim about real dictionary ranking. Keep those two
// controlled replies, then use the real next key, Session, and editor.
void Fixture(Output& out, const char* text, int count) {
  out.clear_result();
  out.clear_preedit();
  out.set_consumed(true);
  out.mutable_preedit()->set_cursor(count);
  auto* part = out.mutable_preedit()->add_segment();
  part->set_value(text);
  part->set_annotation(mozc::commands::Preedit::Segment::UNDERLINE);
  part->set_value_length(count);
}
enum class Restart { kMoved, kChangeField, kFailOpen };
void NextFreshKey(Loopback& server, Restart mode) {
  TQTrialController* entry = [[TQTrialController alloc] initWithLoopback:&server];
  TQTrialTextView* first = Field();
  TQTrialTextView* second = Field();
  first.string = @"前後";
  first.selectedRange = NSMakeRange(1, 0);
  Focus(entry, first);
  server.scripted_reply = [](Output& out) { Fixture(out, "この箸", 3); };
  Check(Send(entry, first, kVK_ANSI_A, @"a") && [first.string isEqualToString:@"前この箸後"] &&
        NSEqualRanges(first.markedRange, NSMakeRange(1, 3)), "old preedit displayed");
  const auto initial = server.last_session;
  const auto opened = server.opens;
  __weak TQTrialTextView* weak = first;
  first.duringInsert = ^{ weak.selectedRange = NSMakeRange(4, 0); };
  server.scripted_reply = [](Output& out) {
    Fixture(out, "箸", 1);
    out.mutable_result()->set_type(mozc::commands::Result::STRING);
    out.mutable_result()->set_value("この");
  };
  Check(Send(entry, first, kVK_Return, @"\r") && server.last_session == initial &&
        server.opens == opened && [first.string isEqualToString:@"前この後"] &&
        !first.hasMarkedText && NSEqualRanges(first.selectedRange, NSMakeRange(4, 0)) &&
        entry.inserts == 1 && entry.marks == 1, "split moved: no write at the new caret");
  const auto sent = server.sent;
  if (mode == Restart::kChangeField) {
    server.after_open = [=] {
      entry.observedHost = second;
      [entry activateServer:second];
    };
  }
  server.fail_open = mode == Restart::kFailOpen;
  const BOOL handled = Send(entry, first, kVK_ANSI_I, @"i");
  Observe(@{@"case":@[@"moved", @"activated_B", @"failed_open"][static_cast<int>(mode)],
            @"handled":@(handled), @"sent":@(server.sent-sent), @"opens":@(server.opens-opened),
            @"first":first.string, @"mark":Range(first.markedRange), @"second":second.string,
            @"other_active":@(entry.observedHost == second), @"marks":@(entry.marks),
            @"inserts":@(entry.inserts), @"session_before":String(std::to_string(initial)),
            @"session_after":String(std::to_string(server.last_session)),
            @"key":@(server.sent > sent ? server.last_code : 0)});
  Check(server.opens > opened && entry.inserts == 1 && second.string.length == 0, "fresh setup once");
  if (mode == Restart::kMoved) {
    Check(handled && server.sent == sent + 1 && server.last_code == 'i' && server.opens == opened + 1 &&
          server.last_session != 0 && server.last_session != initial &&
          [first.string isEqualToString:@"前この後い"] &&
          NSEqualRanges(first.markedRange, NSMakeRange(4, 1)) && entry.marks == 2,
          "new Session sends only i, no reactivation needed");
  } else {
    Check(server.sent == sent && entry.marks == 1 && [first.string isEqualToString:@"前この後"] &&
          !first.hasMarkedText && (entry.observedHost == second) == (mode == Restart::kChangeField) &&
          server.opens == opened + (mode == Restart::kChangeField ? 2 : 1),
          "new ON rejected or interrupted: no forwarding of pending i");
    if (mode == Restart::kChangeField) {
      Check(Send(entry, second, kVK_ANSI_I, @"i") && server.sent == sent + 1 &&
            server.last_code == 'i' && server.last_session != initial &&
            server.opens == opened + 2 && [second.string isEqualToString:@"い"] &&
            NSEqualRanges(second.markedRange, NSMakeRange(0, 1)) && entry.inserts == 1 &&
            [first.string isEqualToString:@"前この後"], "the new field retains its own Session");
    }
  }
}

// Check dispatch only. The original Tab case and secure preedit writes
// remain outside this trial's supported entry points.
void PrivacyAtEntry(Loopback& server, bool secure) {
  TQTrialController* entry = [[TQTrialController alloc] initWithLoopback:&server];
  TQTrialTextView* field = Field();
  field.string = @"前後";
  field.selectedRange = NSMakeRange(1, 0);
  entry.secure = secure;
  Focus(entry, field);
  const int sent = server.sent;
  const int probes = server.probes;
  field.observing = YES;
  const BOOL handled = Send(entry, field, kVK_ANSI_A, @"a");
  field.observing = NO;
  const auto& context = server.last_context;
  const bool password = context.input_field_type() == Context::PASSWORD;
  const NSUInteger textReads = field.textReads;
  if (!secure) {
    field.observing = YES;
    (void)[field attributedSubstringForProposedRange:NSMakeRange(0, 1) actualRange:nullptr];
    field.observing = NO;
  }
  Observe(@{@"case":(secure ? @"password" : @"control"), @"handled":@(handled),
            @"meter_control":@(field.textReads - textReads),
            @"sent":@(server.sent - sent), @"probes":@(server.probes - probes),
            @"key":@(server.last_code), @"password":@(password),
            @"preceding":@(context.has_preceding_text()), @"following":@(context.has_following_text()),
            @"zenz_preceding":@(context.has_zenz_preceding_text()),
            @"selection_reads":@(field.selectionReads), @"text_reads":@(textReads)});
  Check(handled && server.sent == sent + 1 && server.last_code == 'a' && server.probes == probes &&
        password == secure, "one actual key, no probing, password field type only when protected");
  if (secure) {
    Check(field.reads == 0 && !context.has_preceding_text() && !context.has_following_text() &&
          !context.has_zenz_preceding_text(), "no private reads or context");
  } else {
    Check(field.selectionReads > 0 && field.textReads > textReads, "both meters reached on ordinary entry");
  }
}


// Controlled editor protocol specimens. Only the supplied outputs are
// synthetic; the physical keys, Client transport and AppKit writes are real.
enum class UndoCase { kSupplementary, kNoReply, kProtected };
bool InspectUndo(Loopback& server, UndoCase mode) {
  constexpr uint64_t tag = 0xfedcba9876543211ULL;
  const bool success = mode == UndoCase::kSupplementary;
  const bool protect = mode == UndoCase::kProtected;
  const int scalars = success ? 1 : 2;
  NSString* start = success ? @"前😀🍎後" : @"前後";
  NSString* committed = success ? @"前😀𠮷🍎後" : @"前𠮷山後";
  NSString* marked = success ? @"前😀よみ🍎後" : @"前よみ後";
  const NSRange span = success ? NSMakeRange(3, 2) : NSMakeRange(1, 3);
  const NSRange reading = NSMakeRange(span.location, 2);
  TQTrialController* entry = [[TQTrialController alloc] initWithLoopback:&server];
  TQTrialTextView* field = Field();
  field.string = start;
  field.selectedRange = NSMakeRange(span.location, 0);
  Focus(entry, field);
  server.scripted_reply = [](Output& out) { Fixture(out, "よみ", 2); };
  Check(Send(entry, field, kVK_ANSI_A, @"a") && [field.string isEqualToString:marked] &&
        NSEqualRanges(field.markedRange, reading), "Undo reading fixture");
  auto result = [](Output& out, const char* text) {
    out.clear_preedit();
    out.clear_result();
    out.set_consumed(true);
    out.mutable_result()->set_type(mozc::commands::Result::STRING);
    out.mutable_result()->set_value(text);
  };
  server.scripted_reply = [=](Output& out) {
    result(out, success ? "𠮷" : "𠮷山");
    out.mutable_result()->set_undo_id(tag);
  };
  Check(Send(entry, field, kVK_Return, @"\r") && [field.string isEqualToString:committed] &&
        !field.hasMarkedText && NSEqualRanges(field.selectedRange, NSMakeRange(NSMaxRange(span), 0)) &&
        entry.inserts == 1 && server.last_output.result().undo_id() == tag,
        "matching tagged commit established");
  const auto session = server.last_session;
  const int keys = server.sent;
  const int before = entry.marks;
  Observe(@{@"undo_case":@[@"utf16", @"lost", @"protected"][static_cast<int>(mode)],
            @"commit":field.string, @"session":String(std::to_string(session)),
            @"id":String(std::to_string(tag)), @"selection":Range(field.selectedRange)});
  server.scripted_reply = [](Output& out) {
    out.clear_preedit();
    out.clear_result();
    out.set_consumed(true);
    out.mutable_callback()->mutable_session_command()->set_type(SessionCommand::UNDO);
  };
  int prepares = 0;
  int acknowledgments = 0;
  server.undo_reply = [&](const Input& input, Output& out) {
    const auto& command = input.command();
    const bool preview = command.type() == SessionCommand::PREPARE_UNDO;
    Observe(@{@"command":(preview ? @"PREPARE_UNDO" : @"UNDO"),
              @"id":String(std::to_string(command.undo_id())), @"payload":@(command.has_text()),
              @"session":String(std::to_string(input.id())), @"text":field.string,
              @"mark":Range(field.markedRange), @"selection":Range(field.selectedRange),
              @"deletion":@[@(-scalars), @(scalars)]});
    Check(input.id() == session && command.has_undo_id() && command.undo_id() == tag &&
          !command.has_text() && server.sent == keys + 1 && server.last_session == session,
          "same Session and exact id; never echo committed text");
    if (preview) {
      Check(++prepares == 1 && acknowledgments == 0 && [field.string isEqualToString:committed] &&
            !field.hasMarkedText, "one read-only preview before restoration");
    } else {
      Check(prepares == 1 && ++acknowledgments == 1 && [field.string isEqualToString:marked] &&
            NSEqualRanges(field.markedRange, reading) && NSEqualRanges(field.lastMarked, span) &&
            entry.marks == before + 1, "acknowledge only the single verified replacement");
      if (!success) {
        entry.secure = protect;
        field.observing = protect;
        Observe(@{@"delivered":@YES, @"reply":@NO, @"secure":@(entry.secure), @"meter":@(field.observing)});
        return false;
      }
    }
    Fixture(out, "よみ", 2);
    out.mutable_deletion_range()->set_offset(-scalars);
    out.mutable_deletion_range()->set_length(scalars);
    return true;
  };
  const BOOL handled = Send(entry, field, kVK_Delete, @"\x7f", NSEventModifierFlagControl);
  field.observing = NO;
  server.scripted_reply = {};
  Observe(@{@"undo_result":@(handled), @"keys":@(server.sent - keys), @"prepare":@(prepares),
            @"undo":@(acknowledgments), @"text":field.string, @"mark":Range(field.markedRange),
            @"marked_at":Range(field.lastMarked), @"inserted_at":Range(field.lastInserted),
            @"extra_insert":@(entry.inserts - 1), @"extra_mark":@(entry.marks - before),
            @"read_text":@(field.textReads), @"read_selection":@(field.selectionReads)});
  bool ok = handled && server.sent == keys + 1 && prepares == 1 && acknowledgments == 1 &&
            entry.marks == before + 1;
  if (ok && success) {
    server.scripted_reply = [=](Output& out) { result(out, "読み"); };
    ok = entry.inserts == 1 && Send(entry, field, kVK_Return, @"\r") &&
         server.last_session == session && [field.string isEqualToString:@"前😀読み🍎後"] &&
         !field.hasMarkedText && NSEqualRanges(field.lastInserted, reading);
    Observe(@{@"recommit":field.string, @"inserted_at":Range(field.lastInserted)});
  } else if (ok && protect) {
    ok = entry.secure && field.reads == 0 && entry.inserts == 1 &&
         [field.string isEqualToString:marked] && NSEqualRanges(field.markedRange, reading);
  } else if (ok) {
    ok = !field.hasMarkedText && [field.string isEqualToString:committed] &&
         entry.inserts == 2 && NSEqualRanges(field.lastInserted, reading) &&
         Send(entry, field, kVK_ANSI_I, @"i") && server.sent == keys + 2 &&
         server.last_session != session && server.last_code == 'i' &&
         [field.string isEqualToString:@"前𠮷山い後"] && entry.inserts == 2;
    Observe(@{@"fresh":field.string, @"session":String(std::to_string(server.last_session)),
              @"sent":@(server.sent - keys - 1), @"undo_count":@(acknowledgments)});
  }
  server.scripted_reply = {};
  server.undo_reply = {};
  return ok && prepares == 1 && acknowledgments == 1;
}

// UndoChecksTheCaretAndPrivacyAfterReadingText: the word next to our
// original [0,2] is identical. Never retarget a preview to the new caret.
enum class ReadInterruption { kSecureBefore, kSecureAfter, kMoveAfter };
void InterruptUndoRead(Loopback& server, ReadInterruption mode) {
  constexpr uint64_t tag = 0x2100000000000001ULL;
  const bool preview = mode != ReadInterruption::kSecureBefore;
  const bool protect = mode != ReadInterruption::kMoveAfter;
  TQTrialController* entry = [[TQTrialController alloc] initWithLoopback:&server];
  TQTrialTextView* field = Field();
  field.string = @"日本";
  field.selectedRange = NSMakeRange(0, 0);
  Focus(entry, field);
  // The legacy test injects a commit directly. Reproduce its postcondition
  // through this entry's tagged Return, not an alternative product path.
  server.scripted_reply = [](Output& out) { Fixture(out, "にほん", 3); };
  Check(Send(entry, field, kVK_ANSI_A, @"a") && [field.string isEqualToString:@"にほん日本"] &&
        NSEqualRanges(field.markedRange, NSMakeRange(0, 3)), "Undo interruption: reading fixture");
  server.scripted_reply = [=](Output& out) {
    out.clear_preedit();
    out.clear_result();
    out.set_consumed(true);
    auto* result = out.mutable_result();
    result->set_type(mozc::commands::Result::STRING);
    result->set_value("日本");
    result->set_undo_id(tag);
  };
  Check(Send(entry, field, kVK_Return, @"\r") && [field.string isEqualToString:@"日本日本"] &&
        !field.hasMarkedText && NSEqualRanges(field.selectedRange, NSMakeRange(2, 0)) &&
        entry.inserts == 1 && server.last_output.result().undo_id() == tag, "two identical words");

  const auto session = server.last_session;
  const int keys = server.sent;
  const int commands = server.commands;
  const int probes = server.probes;
  const int marks = entry.marks;
  const int schedules = entry.schedules;
  struct Counters { int reads = 0; int prepared = 0; } counters;
  Counters* trace = &counters;
  // Like invokeUndo, start counting only after Ctrl+Delete has returned
  // its callback. A pre-dispatch guard is not the read under test.
  server.scripted_reply = [](Output& out) {
    out.clear_result();
    out.clear_preedit();
    out.set_consumed(true);
    out.mutable_callback()->mutable_session_command()->set_type(SessionCommand::UNDO);
  };
  auto interrupt = ^(TQTrialTextView* editor, NSRange span, NSString* text) {
    Check(NSEqualRanges(span, NSMakeRange(0, 2)) && [text isEqualToString:@"日本"] &&
          trace->reads == trace->prepared, "read only the first word, once per phase");
    if (++trace->reads != (preview ? 2 : 1)) return;
    if (protect) {
      entry.secure = YES;
      editor.observing = YES;  // Do not count the getter already in progress.
    } else {
      editor.selectedRange = NSMakeRange(4, 0);
    }
  };
  server.after_reply = [=] { field.duringSpanRead = interrupt; };
  server.undo_reply = [&](const Input& input, Output& out) {
    const auto& request = input.command();
    Check(preview && counters.reads == 1 && !counters.prepared &&
          request.type() == SessionCommand::PREPARE_UNDO && input.id() == session &&
          request.has_undo_id() && request.undo_id() == tag && !request.has_text(),
          "only one ID-only PREPARE may occur between reads");
    ++counters.prepared;
    Fixture(out, "よみ", 2);
    out.mutable_deletion_range()->set_offset(-2);
    out.mutable_deletion_range()->set_length(2);
    return true;
  };
  const BOOL handled = Send(entry, field, kVK_Delete, @"\x7f", NSEventModifierFlagControl);
  server.scripted_reply = {};
  server.after_reply = {};
  server.undo_reply = {};
  field.duringSpanRead = nil;
  const BOOL secure = entry.secure;
  const BOOL meter = field.observing;
  field.observing = NO;
  entry.secure = NO;
  Observe(@{@"interrupt":@[@"secure_before", @"secure_after", @"move_after"][static_cast<int>(mode)],
            @"handled":@(handled), @"keys":@(server.sent - keys), @"span_reads":@(counters.reads),
            @"probes":@(server.probes - probes), @"prepare":@(counters.prepared), @"commands":@(server.commands - commands),
            @"secure":@(secure), @"meter":@(meter), @"text_reads":@(field.textReads),
            @"selection_reads":@(field.selectionReads), @"extra_inserts":@(entry.inserts - 1),
            @"extra_marks":@(entry.marks - marks), @"schedules":@(entry.schedules - schedules),
            @"text":field.string, @"mark_length":@(field.markedRange.length),
            @"caret":Range(field.selectedRange)});
  Check(handled && server.sent == keys + 1 && server.last_session == session &&
        counters.reads == (preview ? 2 : 1) && counters.prepared == int(preview) &&
        server.commands - commands == counters.prepared && server.probes == probes &&
        secure == protect && meter == protect &&
        field.reads == 0 && entry.inserts == 1 && entry.marks == marks && entry.schedules == schedules &&
        [field.string isEqualToString:@"日本日本"] && !field.hasMarkedText &&
        NSEqualRanges(field.selectedRange, NSMakeRange(protect ? 2 : 4, 0)),
        "interrupted Undo: no extra request, protected read, write or retargeting");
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

  PrivacyAtEntry(server, false);
  PrivacyAtEntry(server, true);

  a = Field();
  Focus(c, a);
  const int sent = server.sent;
  const int previous_marks = c.marks;
  server.lose_reply = true;
  Check(Send(c, a, kVK_ANSI_A, @"a"), "uncertain result must not be echoed as a native key");
  Check(server.sent == sent + 1 && c.marks == previous_marks && a.string.length == 0,
        "uncertain result sent once and never applied");
  const auto unknown = server.last_session;
  Check(!Send(c, a, kVK_Space, @" ") && server.sent == sent + 1,
        "old unknown edit cannot be converted or replayed");
  Check(Send(c, a, kVK_ANSI_I, @"i") && server.sent == sent + 2 &&
        server.last_session != unknown && server.last_code == 'i' &&
        [a.string isEqualToString:@"い"], "only a new character starts the next Session");
  for (auto mode : {Restart::kMoved, Restart::kChangeField, Restart::kFailOpen}) {
    NextFreshKey(server, mode);
  }
  std::puts("PASS protected key and unknown transport outcome");
  std::puts("PASS ordinary split at a moved caret, fresh key, interrupted and rejected ON");
  bool matched = true;
  for (auto mode : {UndoCase::kSupplementary, UndoCase::kNoReply, UndoCase::kProtected}) {
    matched &= InspectUndo(server, mode);
  }
  Check(matched, "Undo: UTF-16, missing acknowledgment and protection");
  std::puts("PASS tagged UTF-16 Undo, uncertain acknowledgment and protected interruption");
}
void Observe(NSDictionary* fields) {
  NSData* json = [NSJSONSerialization dataWithJSONObject:fields options:NSJSONWritingSortedKeys
                                                  error:nullptr];
  Check(json && std::fwrite(json.bytes, 1, json.length, stdout) == json.length &&
        std::fputc('\n', stdout) != EOF && std::fflush(stdout) == 0, "save raw event");
}
NSArray* Range(NSRange r) { return @[@(r.location), @(r.length)]; }
void Type(TQTrialController* c, TQTrialTextView* v, const char* text) {
  constexpr unsigned short map[] = {
    kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G,
    kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N,
    kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U,
    kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z};
  for (const char ch : std::string_view(text)) {
    Check(ch >= 'a' && ch <= 'z' && Send(c, v, map[ch-'a'], [NSString stringWithFormat:@"%c",ch]),
          "key entry declined the synthetic text");
  }
}

// BackspaceWithLiveConversionOffKeepsKana, through an actual editor mark.
enum class BackspaceCase { kPlain, kProtected, kMissingConsumption };
void BackspaceLiveOffReading(Loopback& server, BackspaceCase mode) {
  const bool protect = mode == BackspaceCase::kProtected;
  const bool incomplete = mode == BackspaceCase::kMissingConsumption;
  const auto config = mozc::config::ConfigHandler::GetCopiedConfig();
  Check(config.session_keymap() == mozc::config::Config::MACOS && !config.use_live_conversion() &&
        !config.use_auto_conversion() && config.use_zenz_live_correction(),
        "ordinary Mac reading, Live off with the original Zenz setting on");
  TQTrialController* entry = [[TQTrialController alloc] initWithLoopback:&server];
  TQTrialTextView* field = Field();
  field.string = @"前後";
  field.selectedRange = NSMakeRange(1, 0);
  Focus(entry, field);
  constexpr char reading[] = "kaigisitu";
  Type(entry, field, reading);
  const auto session = server.last_session;
  const int sent = server.sent, commands = server.commands, probes = server.probes;
  const int writes = entry.marks, inserts = entry.inserts;
  const auto modes = server.mode_requests.size();
  const NSRange original = NSMakeRange(1, 5);
  Observe(@{@"phase":@"typed", @"body":field.string, @"mark":Range(field.markedRange),
            @"caret":Range(field.selectedRange), @"underlined":@(field.thin), @"keys":@(sent),
            @"inserts":@(inserts), @"schedules":@(entry.schedules)});
  Check(session && sent == static_cast<int>(sizeof(reading) - 1) && inserts == 0 && server.results == 0 &&
        !server.last_output.live_conversion() && !server.last_output.has_callback() &&
        entry.schedules == 0 && field.hasMarkedText && field.thin &&
        [field.string isEqualToString:@"前かいぎしつ後"] && NSEqualRanges(field.markedRange, original) &&
        NSEqualRanges(field.selectedRange, NSMakeRange(6, 0)),
        "old reading is underlined between untouched text before deletion");

  bool engine_accepted = false;
  if (incomplete) {
    server.scripted_reply = [&](Output& output) {
      engine_accepted = output.error_code() == Output::SESSION_SUCCESS && output.has_consumed() &&
          output.consumed() && !output.has_result() && output.preedit().segment_size() == 1 &&
          output.preedit().segment(0).value() == "かいぎし";
      output.clear_consumed();
    };
  }
  if (protect) {
    __weak TQTrialController* weakEntry = entry;
    __weak TQTrialTextView* weakField = field;
    server.after_reply = [weakEntry, weakField] {
      weakEntry.secure = YES;
      weakField.observing = YES;
    };
  }
  const BOOL handled = Send(entry, field, kVK_Delete, @"\x7f");
  field.observing = NO;
  const int sentDelta = server.sent - sent;
  // No request means last_output still belongs to the last typing key.
  const Output* reply = sentDelta == 1 ? &server.last_output : nullptr;
  const bool backspace = reply && server.last_special == KeyEvent::BACKSPACE;
  const bool same = reply && server.last_session == session;
  const NSRange shorter = NSMakeRange(1, 4);
  Observe(@{@"phase":@"backspace", @"handled":@(handled), @"key_backspace":@(backspace),
            @"same_session":@(same), @"keys":@(sentDelta), @"commands":@(server.commands - commands),
            @"probes":@(server.probes - probes), @"mode_keys":@(server.mode_requests.size() - modes),
            @"wire_has_consumed":reply ? (id)@(reply->has_consumed()) : NSNull.null,
            @"wire_consumed":reply ? (id)@(reply->consumed()) : NSNull.null,
            @"wire_result":reply ? (id)@(reply->has_result()) : NSNull.null,
            @"wire_live":reply ? (id)@(reply->live_conversion()) : NSNull.null,
            @"wire_callback":reply ? (id)@(reply->has_callback()) : NSNull.null,
            @"body":field.string, @"mark":Range(field.markedRange), @"caret":Range(field.selectedRange),
            @"replaced":Range(field.lastMarked), @"marked":@(field.hasMarkedText),
            @"underlined":@(field.thin), @"mark_writes":@(entry.marks - writes),
            @"inserts":@(entry.inserts - inserts), @"schedules":@(entry.schedules)});
  if (incomplete) {
    Observe(@{@"phase":@"missing_consumption", @"engine_accepted":@(engine_accepted),
              @"suppressed":@(handled), @"same_session":@(same), @"keys":@(sentDelta),
              @"commands":@(server.commands - commands), @"mark_writes":@(entry.marks - writes),
              @"insert_writes":@(entry.inserts - inserts), @"body":field.string, @"mark":Range(field.markedRange),
              @"caret":Range(field.selectedRange)});
    Check(engine_accepted && handled && same && backspace && reply && !reply->has_consumed() &&
          entry.marks == writes && entry.inserts == inserts && server.commands == commands &&
          [field.string isEqualToString:@"前かいぎしつ後"] && NSEqualRanges(field.markedRange, original) &&
          NSEqualRanges(field.selectedRange, NSMakeRange(6, 0)),
          "the sent Backspace with no consumption acknowledgement stops; never delegate it to the editor");
    return;
  }
  Check(handled && same && backspace && reply->error_code() == Output::SESSION_SUCCESS &&
        reply->has_consumed() && reply->consumed() && !reply->has_result() && !reply->live_conversion() &&
        !reply->has_callback() && !reply->zenz_live_correction_pending() &&
        server.commands == commands && server.probes == probes && server.mode_requests.size() == modes,
        "one ordinary Backspace, not Undo, consumed without a commit or correction request");
  if (protect) {
    Observe(@{@"phase":@"protection_after_backspace", @"protected":@(entry.secure),
              @"text_reads":@(field.textReads), @"selection_reads":@(field.selectionReads),
              @"mark_writes":@(entry.marks - writes), @"insert_writes":@(entry.inserts - inserts),
              @"body":field.string, @"mark":Range(field.markedRange), @"caret":Range(field.selectedRange)});
    Check(entry.secure && field.reads == 0 && entry.marks == writes && entry.inserts == inserts &&
          [field.string isEqualToString:@"前かいぎしつ後"] && NSEqualRanges(field.markedRange, original) &&
          NSEqualRanges(field.selectedRange, NSMakeRange(6, 0)),
          "protection starting after the confirmed Backspace response forbids the Mac write");
    return;
  }
  Check([field.string isEqualToString:@"前かいぎし後"] && field.hasMarkedText && field.thin &&
        NSEqualRanges(field.markedRange, shorter) && NSEqualRanges(field.selectedRange, NSMakeRange(5, 0)) &&
        NSEqualRanges(field.lastMarked, original) && entry.marks == writes + 1 &&
        entry.inserts == inserts && entry.schedules == 0 && server.results == 0,
        "only the last kana is removed from the active reading");

  const BOOL enter = Send(entry, field, kVK_Return, @"\r");
  const bool committed = server.sent == sent + 2 && server.last_session == session &&
      server.last_special == KeyEvent::ENTER && server.last_output.error_code() == Output::SESSION_SUCCESS &&
      server.last_output.consumed() && server.last_output.has_result() &&
      server.last_output.result().value() == "かいぎし";
  Observe(@{@"phase":@"return", @"handled":@(enter), @"committed":@(committed), @"body":field.string,
            @"mark":Range(field.markedRange), @"caret":Range(field.selectedRange), @"inserts":@(entry.inserts),
            @"results":@(server.results), @"replaced":Range(field.lastInserted), @"schedules":@(entry.schedules)});
  Check(enter && committed && [field.string isEqualToString:@"前かいぎし後"] &&
        !field.hasMarkedText && field.markedRange.length == 0 && NSEqualRanges(field.selectedRange, NSMakeRange(5, 0)) &&
        NSEqualRanges(field.lastInserted, shorter) && entry.inserts == inserts + 1 && server.results == 1 &&
        entry.marks == writes + 1 && entry.schedules == 0 && server.commands == commands,
        "Return commits the shortened reading once, without either adjacent character");
}

// Final Live OFF row of KanaAndCharacterKindTest.EscapeUnchanged.
// A successful, consumed empty reply alone is not proof of editor cancellation.
void EscapePlainReading(Loopback& server, bool protect = false) {
  const auto config = mozc::config::ConfigHandler::GetCopiedConfig();
  Check(config.session_keymap() == mozc::config::Config::MACOS && !config.use_live_conversion() &&
        !config.use_auto_conversion() && !config.use_zenz_live_correction(),
        "the ordinary Mac keymap, Live OFF and correction OFF");
  TQTrialController* entry = [[TQTrialController alloc] initWithLoopback:&server];
  TQTrialTextView* field = Field();
  field.string = @"前後";
  field.selectedRange = NSMakeRange(1, 0);
  Focus(entry, field);
  constexpr char keys[] = "kyouhatamasinn";
  Type(entry, field, keys);
  const auto session = server.last_session;
  const auto mark = field.markedRange;
  const int sent = server.sent;
  const int commands = server.commands;
  const int marks = entry.marks;
  const int inserts = entry.inserts;
  Observe(@{@"phase":@"before_escape", @"body":field.string, @"mark":Range(mark),
            @"underlined":@(field.thin), @"selection":Range(field.selectedRange),
            @"sent":@(sent), @"inserts":@(inserts)});
  Check(session && sent == static_cast<int>(sizeof(keys) - 1) && server.results == 0 && inserts == 0 &&
        field.hasMarkedText && field.thin && [field.string isEqualToString:@"前きょうはたましん後"] &&
        NSEqualRanges(mark, NSMakeRange(1, 8)),
        "the typed reading alone is marked between unchanged words");

  if (protect) {
    __weak TQTrialController* weakEntry = entry;
    __weak TQTrialTextView* weakField = field;
    server.after_reply = [weakEntry, weakField] {
      weakEntry.secure = YES;
      weakField.observing = YES;
    };
  }
  const BOOL handled = Send(entry, field, kVK_Escape, @"\x1b");
  field.observing = NO;
  const auto& reply = server.last_output;
  const bool same = server.last_session == session;
  const bool escape = server.last_special == KeyEvent::ESCAPE;
  const bool ok = reply.error_code() == Output::SESSION_SUCCESS;
  const auto newMark = field.markedRange;
  const auto newCaret = field.selectedRange;
  Observe(@{@"phase":@"after_escape", @"body":field.string, @"mark":Range(newMark),
            @"marked":@(field.hasMarkedText), @"selection":Range(newCaret),
            @"cancel_range":Range(field.lastMarked), @"handled":@(handled),
            @"same_session":@(same), @"escape":@(escape), @"received":@(ok),
            @"consumed":@(reply.consumed()), @"wire_has_result":@(reply.has_result()),
            @"wire_segments":@(reply.preedit().segment_size()),
            @"sent":@(server.sent - sent), @"extra_commands":@(server.commands - commands),
            @"mark_writes":@(entry.marks - marks), @"insert_writes":@(entry.inserts - inserts),
            @"schedules":@(entry.schedules)});
  Check(handled && same && escape && ok && reply.consumed() &&
        !reply.has_result() && reply.preedit().segment_size() == 0 && server.sent == sent + 1 &&
        server.commands == commands && server.results == 0 && entry.schedules == 0,
        "one delivered Escape consumes the reading without a result");
  if (protect) {
    Observe(@{@"phase":@"protection_after_reply", @"protected":@(entry.secure),
              @"text_reads":@(field.textReads), @"selection_reads":@(field.selectionReads),
              @"mark_writes":@(entry.marks - marks), @"insert_writes":@(entry.inserts - inserts),
              @"body":field.string, @"mark":Range(newMark), @"selection":Range(newCaret)});
    Check(entry.secure && field.reads == 0 && entry.marks == marks && entry.inserts == inserts &&
          [field.string isEqualToString:@"前きょうはたましん後"] && NSEqualRanges(newMark, mark) &&
          NSEqualRanges(newCaret, NSMakeRange(9, 0)), "protection after Escape reply blocks any read or write");
    return;
  }
  Check([field.string isEqualToString:@"前後"] && !field.hasMarkedText && newMark.length == 0 &&
        NSEqualRanges(newCaret, NSMakeRange(1, 0)) && entry.marks == marks + 1 &&
        NSEqualRanges(field.lastMarked, mark) && entry.inserts == inserts,
        "cancel only the mark; do not commit, overwrite either neighbor, or leave the caret moved");
  const BOOL fresh = Send(entry, field, kVK_ANSI_I, @"i");
  Observe(@{@"phase":@"after_new_stroke", @"handled":@(fresh),
            @"same_session":@(server.last_session == session), @"sent":@(server.sent - sent),
            @"inserts":@(entry.inserts - inserts), @"body":field.string, @"mark":Range(field.markedRange)});
  Check(fresh && server.last_session == session && server.sent == sent + 2 && entry.inserts == inserts &&
        [field.string isEqualToString:@"前い後"] && NSEqualRanges(field.markedRange, NSMakeRange(1, 1)),
        "only a new stroke after verified cancellation continues the same session");
}

enum class Case { kContinue, kSecure, kField, kMoved, kUncertain };
void InspectSplit(Loopback& server, Case mode, const char* text) {
  TQTrialController* c = [[TQTrialController alloc] initWithLoopback:&server];
  TQTrialTextView* a = Field();
  TQTrialTextView* b = Field();
  b.string = @"別欄";
  b.selectedRange = NSMakeRange(1,0);
  Focus(c, a);
  const auto config = mozc::config::ConfigHandler::GetCopiedConfig();
  NSArray* labels = @[@"normal",@"secure",@"field",@"moved",@"uncertain"];
  Observe(@{@"case":labels[static_cast<int>(mode)], @"live":@(config.use_live_conversion()),
            @"zenz":@(config.use_zenz_live_correction()), @"incognito":@(config.incognito_mode()),
            @"msime":@(config.session_keymap()==mozc::config::Config::MSIME),
            @"spelling":@(config.use_spelling_correction()), @"learn":@(config.learn_typing_corrections()),
            @"history":@(absl::GetFlag(FLAGS_use_history_rewriter)), @"empty":@(a.string.length == 0)});
  __block int markCountAtInsert = -1;
  __block BOOL armed = NO;
  __weak TQTrialController* weak = c;
  __weak TQTrialTextView* original = a;
  const int sent = server.sent;
  Type(c, a, text);
  Observe(@{@"event":@"typed", @"text":a.string, @"mark":Range(a.markedRange),
            @"session":String(std::to_string(server.last_session)), @"keys":@(server.sent-sent),
            @"live":@(server.last_output.live_conversion()), @"thin":@(a.thin),
            @"no_focus":@(a.offeredSelection.location==NSNotFound), @"reading":String(text),
            @"inserts":@(c.inserts)});
  a.duringInsert = ^{
    TQTrialTextView* current = original;
    TQTrialController* entry = weak;
    markCountAtInsert = entry.marks;
    Observe(@{@"event":@"inserted", @"text":current.string, @"caret":Range(current.selectedRange),
              @"mark_length":@(current.markedRange.length), @"insertions":@(entry.inserts)});
    switch (mode) {
      case Case::kContinue: break;
      case Case::kField: {
        entry.observedHost = b;
        [entry activateServer:b];
        Observe(@{@"event":@"activate_B", @"active":@(entry.observedHost==b)});
        break;
      }
      case Case::kSecure: {
        current.observing = YES;
        entry.secure = YES;
        armed = current.observing;
        Observe(@{@"event":@"protected", @"secure":@(entry.secure), @"meter":@(armed)});
        break;
      }
      case Case::kUncertain: {
        Observe(@{@"event":@"no_receipt"});
        [NSException raise:@"UncertainDelivery" format:@"Synthetic application interrupted"];
        break;
      }
      case Case::kMoved: {
        current.selectedRange = NSMakeRange(0,1);
        Observe(@{@"event":@"select_prefix", @"selection":Range(current.selectedRange)});
        break;
      }
    }
  };
  const auto key = ^(NSString* label, unsigned short code, NSString* chars, NSEventModifierFlags modifier) {
    const int before = server.sent;
    const BOOL handled = Send(c, a, code, chars, modifier);
    a.observing = NO;  // End the getter measurement before the harness snapshots the document.
    const auto& out = server.last_output;
    const auto& list = out.candidate_window();
    NSMutableString* reading = [NSMutableString string];
    for (const auto& segment : out.preedit().segment()) [reading appendString:String(segment.value())];
    id index = list.has_focused_index() ? (id)@(list.focused_index()) : (id)[NSNull null];
    Observe(@{@"event":label, @"sent":@(server.sent-before), @"handled":@(handled),
              @"key_code":@(server.sent == before ? 0 : server.last_code),
              @"consumed":@(out.consumed()), @"ok":@(out.error_code()==Output::SESSION_SUCCESS),
              @"session":String(std::to_string(server.last_session)),
              @"committed":String(out.result().value()), @"marked":reading, @"focused_index":index,
              @"A":a.string, @"B":b.string, @"B_active":@(c.observedHost==b),
              @"B_selection":Range(b.selectedRange), @"A_mark":Range(a.markedRange),
              @"A_selection":Range(a.selectedRange), @"more_marks":@(c.marks-markCountAtInsert),
              @"inserts":@(c.inserts), @"meter":@(armed), @"private_reads":@(a.reads)});
  };
  key(@"Ctrl+Down", kVK_DownArrow, @"\uF701", NSEventModifierFlagControl);
  if (mode == Case::kMoved) {
    a.selectedRange = NSMakeRange(3,0);
    Observe(@{@"event":@"return_to_caret", @"selection":Range(a.selectedRange)});
    server.before_key = [=] {
      Observe(@{@"event":@"before_space", @"text":a.string, @"mark":Range(a.markedRange),
                @"inserts":@(c.inserts)});
    };
  }
  if (mode == Case::kUncertain) {
    key(@"after_exception", kVK_Space, @" ", 0);
    const auto old = server.last_session;
    const int sentAtRestart = server.sent;
    key(@"new_key", kVK_ANSI_I, @"i", 0);
    Check(server.sent == sentAtRestart + 1 && server.last_session != old && server.last_code == 'i' &&
          [a.string isEqualToString:@"東京都い"] && NSEqualRanges(a.markedRange, NSMakeRange(3, 1)) &&
          c.inserts == 1, "app exception: no replay, fresh i only");
  }
  if (mode == Case::kMoved || mode == Case::kContinue) {
    key(@"Space", kVK_Space, @" ", 0);
    key(@"Space", kVK_Space, @" ", 0);
  }
}

// Original LiveEditor eisu_passes_to_the_editor, via the new Swift boundary.
void EisuPassesToEditor(Loopback& server) {
  const auto config = mozc::config::ConfigHandler::GetCopiedConfig();
  Check(config.use_live_conversion() && config.use_dictionary_suggest() &&
        config.use_history_suggest() && config.session_keymap() == mozc::config::Config::MACOS,
        "Live ON Mac input setup with suggestions enabled");
  TQTrialController* entry = [[TQTrialController alloc] initWithLoopback:&server];
  TQDirectTrialView* field = [[TQDirectTrialView alloc] initWithFrame:NSMakeRect(0, 0, 220, 80)];
  Focus(entry, field);
  Check(Send(entry, field, kVK_ANSI_A, @"a") && field.hasMarkedText,
        "establish a real hiragana preedit");
  const BOOL first_return = Send(entry, field, kVK_Return, @"\r");
  Check(first_return && [field.string isEqualToString:@"あ"] &&
        !field.hasMarkedText && entry.inserts == 1 && server.sent == 2 && server.results == 1,
        "establish the old scenario's committed kana and no active mark");

  const auto origin = server.last_session;
  const size_t initial_modes = server.mode_requests.size();
  const auto mode = [&](NSString* name, BOOL handled) {
    const auto& status = server.last_mode_output.status();
    const auto [id, key] = server.mode_requests.back();
    Observe(@{@"phase":name, @"handled":@(handled), @"text":field.string,
              @"mode_count":@(server.mode_requests.size() - initial_modes),
              @"mode_session":String(std::to_string(id)), @"source_session":String(std::to_string(origin)),
              @"mode_key":@(key), @"has_activation":@(status.has_activated()), @"active":@(status.activated()),
              @"hiragana":@(status.has_mode() && status.mode() == mozc::commands::HIRAGANA),
              @"mode_result":@(server.last_mode_output.has_result()),
              @"mark":Range(field.markedRange), @"ime_inserts":@(entry.inserts),
              @"non_on_keys_total":@(server.sent), @"session_commands_total":@(server.commands),
              @"on_keys_total":@(server.opens)});
  };
  mode(@"before_eisu", first_return);
  const BOOL eisu = Send(entry, field, kVK_JIS_Eisu, @" ");
  mode(@"eisu", eisu);
  Check(eisu && [field.string isEqualToString:@"あ"] && !field.hasMarkedText && entry.inserts == 1 &&
        server.mode_requests.size() == initial_modes + 1 && server.mode_requests.back().first == origin &&
        server.mode_requests.back().second == KeyEvent::OFF && server.last_mode_output.consumed() &&
        server.last_mode_output.status().has_activated() && !server.last_mode_output.status().activated() &&
        !server.last_mode_output.has_result(), "physical Eisu confirms DIRECT before routing ordinary keys");
  const auto direct_key = [&](unsigned short code, NSString* chars) {
    NSEvent* event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:0 timestamp:0 windowNumber:0 context:nil characters:chars
        charactersIgnoringModifiers:chars isARepeat:NO keyCode:code];
    const BOOL handled = [entry handleEvent:event client:field];
    if (!handled) [field receiveDelegatedKey:event];
    return handled;
  };
  const int sent = server.sent;
  const int commands = server.commands;
  const int marks = entry.marks;
  const BOOL handled_a = direct_key(kVK_ANSI_A, @"a");
  const BOOL handled_b = direct_key(kVK_ANSI_B, @"b");
  Observe(@{@"phase":@"plain_letters", @"text":field.string, @"marked":@(field.hasMarkedText),
            @"selection":Range(field.selectedRange), @"a_handled":@(handled_a), @"b_handled":@(handled_b),
            @"editor_keys":@(field.editorKeys), @"sent":@(server.sent - sent),
            @"commands":@(server.commands - commands), @"mark_writes":@(entry.marks - marks),
            @"ime_inserts":@(entry.inserts)});
  Check(!handled_a && !handled_b && field.editorKeys == 2 && server.sent == sent &&
        server.commands == commands && entry.marks == marks && entry.inserts == 1 &&
        [field.string isEqualToString:@"あab"] && !field.hasMarkedText,
        "both plain letters are typed by the real editor without reaching Mozc");

  const BOOL kana = Send(entry, field, kVK_JIS_Kana, @" ");
  mode(@"kana", kana);
  Check(kana && [field.string isEqualToString:@"あab"] && !field.hasMarkedText && entry.inserts == 1 &&
        server.mode_requests.size() == initial_modes + 2 && server.mode_requests.back().first == origin &&
        server.mode_requests.back().second == KeyEvent::ON && server.last_mode_output.consumed() &&
        server.last_mode_output.status().activated() &&
        server.last_mode_output.status().mode() == mozc::commands::HIRAGANA &&
        !server.last_mode_output.has_result(), "physical Kana confirms same Session HIRAGANA without writing");
  const int after_kana = server.sent;
  const BOOL next_a = Send(entry, field, kVK_ANSI_A, @"a");
  Observe(@{@"phase":@"back_to_kana", @"text":field.string, @"mark":Range(field.markedRange),
            @"selection":Range(field.selectedRange), @"handled":@(next_a),
            @"sent":@(server.sent - after_kana), @"ime_inserts":@(entry.inserts),
            @"underlined":@(field.thin), @"editor_keys":@(field.editorKeys)});
  Check(next_a && server.sent == after_kana + 1 && server.last_session == origin && server.last_code == 'a' &&
        server.last_special == KeyEvent::NO_SPECIALKEY &&
        server.last_output.consumed() && !server.last_output.has_result() &&
        [field.string isEqualToString:@"あabあ"] && field.hasMarkedText && field.thin &&
        NSEqualRanges(field.markedRange, NSMakeRange(3, 1)) &&
        entry.inserts == 1 && field.editorKeys == 2,
        "next a is consumed by the current IME and marks only one kana");
}

// This checks the declaration and the Session's reported disposition,
// not persistence on disk. The original store and reload tests still apply.
id Declaration(const Context& context) {
  return context.has_is_private_input() ? (id)@(context.is_private_input()) : (id)NSNull.null;
}
void VerifyPolicy(Loopback& server, const char* text, bool restricted, NSNumber* next) {
  TQTrialController* entry = [[TQTrialController alloc] initWithLoopback:&server];
  TQTrialTextView* field = Field();
  Focus(entry, field);
  Type(entry, field, text);
  const int sent = server.sent;
  const auto session = server.last_session;
  entry.privateInput = @(restricted);
  const BOOL split = Send(entry, field, kVK_DownArrow, @"\uF701", NSEventModifierFlagControl);
  NSDictionary* prefix = @{
    @"handled":@(split), @"sent":@(server.sent - sent), @"session":String(std::to_string(server.last_session)),
    @"declared":Declaration(server.last_context), @"private":@(server.last_output.private_input()),
    @"committed":String(server.last_output.result().value()), @"document":[field.string copy],
    @"mark":Range(field.markedRange), @"inserts":@(entry.inserts)};
  const int afterSplit = server.sent;
  entry.privateInput = next;
  const BOOL done = Send(entry, field, kVK_Return, @"\r");
  Observe(@{@"policy":String(std::to_string(session)), @"prefix":prefix, @"final":@{
    @"handled":@(done), @"sent":@(server.sent - afterSplit), @"session":String(std::to_string(server.last_session)),
    @"declared":Declaration(server.last_context), @"private":@(server.last_output.private_input()),
    @"committed":String(server.last_output.result().value()), @"document":field.string,
    @"mark_length":@(field.markedRange.length), @"inserts":@(entry.inserts)}});
}

// Reuse guest/e2e_textedit.zsh's physical key sequence and exact text.
// This offscreen check never selects an input source or saves a file.
void BasicLiveInput(Loopback& server) {
  const auto config = mozc::config::ConfigHandler::GetCopiedConfig();
  TQTrialController* entry = [[TQTrialController alloc] initWithLoopback:&server];
  TQTrialTextView* field = Field();
  Focus(entry, field);
  Check(config.use_live_conversion() && !config.use_zenz_live_correction() &&
        config.session_keymap() == mozc::config::Config::MACOS &&
        field.string.length == 0 && server.sent == 0, "fresh live Mac input fixture");
  constexpr unsigned short codes[] = {45, 34, 4, 31, 45};
  NSString* letters = @"nihon";
  uint64_t session = 0;
  for (int i = 0; i < 5; ++i) {
    const BOOL handled = Send(entry, field, codes[i], [letters substringWithRange:NSMakeRange(i, 1)]);
    if (i == 0) session = server.last_session;
    Observe(@{@"code":@(codes[i]), @"ascii":@(server.last_code), @"handled":@(handled),
              @"session":String(std::to_string(server.last_session)), @"sent":@(server.sent),
              @"text":field.string, @"mark":Range(field.markedRange), @"inserts":@(entry.inserts),
              @"live":@(config.use_live_conversion()), @"zenz":@(config.use_zenz_live_correction())});
    Check(handled && session != 0 && server.last_session == session && server.sent == i + 1 &&
          server.last_code == [letters characterAtIndex:i] && server.last_special == KeyEvent::NO_SPECIALKEY &&
          entry.inserts == 0, "each physical letter reaches the same Session once");
  }
  // editor.json's stronger preedit check is separate from the TextEdit final text.
  const bool live_preedit = [field.string isEqualToString:@"日本"] &&
      NSEqualRanges(field.markedRange, NSMakeRange(0, 2)) && server.last_output.live_conversion();
  const BOOL handled = Send(entry, field, 36, @"\r");
  Observe(@{@"code":@36, @"return":@(server.last_special == KeyEvent::ENTER), @"handled":@(handled),
            @"live_preedit":@(live_preedit), @"consumed":@(server.last_output.consumed()),
            @"session":String(std::to_string(server.last_session)), @"sent":@(server.sent),
            @"text":field.string, @"mark":Range(field.markedRange), @"inserts":@(entry.inserts),
            @"result":String(server.last_output.result().value()), @"results":@(server.results),
            @"replacement":Range(field.lastInserted), @"marked":@(field.hasMarkedText)});
  Check(handled && server.last_special == KeyEvent::ENTER && server.sent == 6 &&
        server.last_session == session && server.results == 1 && server.last_output.consumed() &&
        server.last_output.result().value() == "日本" && entry.inserts == 1 &&
        NSEqualRanges(field.lastInserted, NSMakeRange(0, 2)) && !field.hasMarkedText &&
        field.markedRange.length == 0 && [field.string isEqualToString:@"日本"],
        "one Return commits only Japan; no leftover mark or newline");
  Check(live_preedit, "live preedit shows Japan before Return");
}

// Session's DisableLiveBeforeRedrawWithoutCorrection, Enter row: an
// acknowledged settings change must not commit or repaint the held mark.
void DisableLiveBeforeReturn(Loopback& server) {
  TQTrialController* entry = [[TQTrialController alloc] initWithLoopback:&server];
  TQTrialTextView* field = Field();
  Focus(entry, field);
  Type(entry, field, "nihon");
  const auto session = server.last_session;
  const int marks = entry.marks;
  const NSRange selection = field.selectedRange;
  const auto sample = [&](NSString* stage, NSDictionary* extras) {
    NSMutableDictionary* row = [@{@"stage":stage,
        @"session":String(std::to_string(server.last_session)),
        @"text":field.string, @"selection":Range(field.selectedRange),
        @"mark":Range(field.markedRange), @"marked":@(field.hasMarkedText),
        @"thin":@(field.thin), @"sent":@(server.sent), @"commands":@(server.commands),
        @"results":@(server.results), @"inserts":@(entry.inserts), @"marks":@(entry.marks),
        @"schedules":@(entry.schedules), @"opens":@(server.opens)} mutableCopy];
    [row addEntriesFromDictionary:extras];
    Observe(row);
  };
  Check(session && server.sent == 5 && server.results == 0 && entry.inserts == 0 &&
        server.last_output.live_conversion() && field.thin &&
        [field.string isEqualToString:@"日本"] && NSEqualRanges(field.markedRange, NSMakeRange(0, 2)),
        "live marks Japan before the save");
  sample(@"initial", @{@"live":@(server.last_output.live_conversion())});

  // Use the actual configuration transaction used by SettingsBridge. This
  // client has no editor session and all traffic stays on this fake transport.
  mozc::client::Client settings;
  settings.SetIPCClientFactory(&server);
  settings.SetServerLauncher(std::make_unique<NoLauncher>());
  mozc::config::Config before;
  Check(settings.GetConfig(&before) && before.use_live_conversion() &&
        !before.use_auto_conversion() && !before.use_zenz_live_correction(),
        "read the existing compatible Live ON config");
  auto desired = before;
  desired.set_use_live_conversion(false);
  mozc::config::Config saved, effective;
  const auto ack = settings.CompareAndSetConfig(before, desired, &saved);
  Check(ack == Output::CONFIG_UPDATE_SUCCESS && !saved.use_live_conversion() &&
        settings.GetConfig(&effective) &&
        !effective.use_live_conversion() && !effective.use_auto_conversion() &&
        !effective.use_zenz_live_correction(),
        "receive acknowledgement and read back Live OFF");

  // This is an engine status probe on the original id, not an IMK mode
  // notification or a Swift preedit injection.
  Input input;
  input.set_id(session);
  input.set_type(Input::SEND_COMMAND);
  input.mutable_command()->set_type(SessionCommand::GET_STATUS);
  std::string reply;
  Output status;
  const int commands = server.commands;
  Check(server.NewClient("trial-status")->Call(input.SerializeAsString(), &reply, absl::Seconds(1)) &&
        status.ParseFromString(reply) && status.error_code() == Output::SESSION_SUCCESS &&
        status.id() == session && status.has_status() && !status.has_preedit() && !status.has_result() &&
        server.commands == commands + 1 && server.sent == 5 && entry.marks == marks &&
        server.results == 0 && entry.inserts == 0 && entry.schedules == 0 &&
        [field.string isEqualToString:@"日本"] && field.thin &&
        NSEqualRanges(field.markedRange, NSMakeRange(0, 2)) && NSEqualRanges(field.selectedRange, selection),
        "configuration and status leave the visible mark intact");
  sample(@"settings_applied", @{
      @"ack":String(Output::ConfigUpdateResult_Name(ack)),
      @"saved_live":@(saved.use_live_conversion()), @"live":@(effective.use_live_conversion()),
      @"auto":@(effective.use_auto_conversion()), @"zenz":@(effective.use_zenz_live_correction()),
      @"status_id":String(std::to_string(status.id())), @"status_preedit":@(status.has_preedit()),
      @"status_result":@(status.has_result()), @"status_error":String(Output::ErrorCode_Name(status.error_code()))});

  Check(Send(entry, field, kVK_Return, @"\r") && server.last_special == KeyEvent::ENTER &&
        server.last_session == session && server.sent == 6 && server.results == 1 &&
        server.last_output.result().value() == "日本" && entry.inserts == 1 && entry.marks == marks &&
        [field.string isEqualToString:@"日本"] && !field.hasMarkedText &&
        NSEqualRanges(field.lastInserted, NSMakeRange(0, 2)),
        "one Return commits exactly the spelling that remained on screen");
  sample(@"committed_visible", @{
      @"return":@(server.last_special == KeyEvent::ENTER),
      @"result":String(server.last_output.result().value()), @"replacement":Range(field.lastInserted)});

  // Distinguish retaining that one visible spelling from ignoring the setting.
  // Explicit nn completes the kana ん without relying on a pending Latin n.
  Type(entry, field, "nihonn");
  Check(!server.last_output.live_conversion() && server.last_output.has_preedit() &&
        !server.last_output.has_result() && server.last_session == session && server.sent == 12 &&
        server.results == 1 && entry.inserts == 1 && entry.schedules == 0 &&
        [field.string isEqualToString:@"日本にほん"] && field.thin &&
        NSEqualRanges(field.markedRange, NSMakeRange(2, 3)) &&
        NSEqualRanges(field.selectedRange, NSMakeRange(5, 0)),
        "new reading, same session, no automatic conversion or additional commit");
  sample(@"fresh_reading", @{
      @"live":@(server.last_output.live_conversion()), @"has_result":@(server.last_output.has_result())});
}

// Mac contract: controlled callback and replies, not a model run. The
// ignored reply enters through SendKey. No application handles that
// delegated key in this offscreen editor.
enum class Wake { kCurrent, kSecure, kChangedRevision };
void CheckCorrection(Loopback& server, bool live, Wake mode) {
  TQTrialController* entry = [[TQTrialController alloc] initWithLoopback:&server];
  TQTrialTextView* field = Field();
  field.string = @"前後";
  field.selectedRange = NSMakeRange(1, 0);
  Focus(entry, field);
  server.scripted_reply = [live](Output& out) {
    Fixture(out, "かいぎ", 3);
    out.set_live_conversion(live);
    out.set_live_conversion_pending(live);
    out.set_zenz_live_correction_pending(true);
    auto* callback = out.mutable_callback();
    callback->set_delay_millisec(1);
    auto* poll = callback->mutable_session_command();
    poll->set_type(SessionCommand::APPLY_ZENZ_LIVE_CORRECTION);
    poll->set_live_conversion_key("かいぎ");
    poll->set_live_conversion_generation(2);
  };
  const int sent = server.sent;
  const int results = server.results;
  const BOOL started = Send(entry, field, kVK_ANSI_K, @"k");
  const uint64_t session = server.last_session;
  const auto ticket = entry.scheduledTicket;
  const bool secure = mode == Wake::kSecure;
  const bool changed = mode == Wake::kChangedRevision;
  const bool active = mode == Wake::kCurrent;
  Observe(@{@"case":secure ? @"secure" : (changed ? @"revision" : @"current"), @"live":@(live),
            @"session":String(std::to_string(session)), @"text":field.string, @"mark":Range(field.markedRange),
            @"ticket":@(ticket), @"schedules":@(entry.schedules), @"delay":@(entry.requestedDelay),
            @"marks":@(entry.marks), @"inserts":@(entry.inserts), @"sent":@(server.sent-sent)});
  Check(started && ticket && session && entry.schedules == 1 && entry.requestedDelay == 1 &&
        entry.marks == 1 && entry.inserts == 0 && [field.string isEqualToString:@"前かいぎ後"] &&
        NSEqualRanges(field.markedRange,NSMakeRange(1,3)), "scheduled one visible mark");

  int calls = 0;
  server.correction_reply = [&](const Input& input, Output& reply) {
    ++calls;
    const auto& command = input.command();
    Observe(@{@"command":@(command.type() == SessionCommand::APPLY_ZENZ_LIVE_CORRECTION),
              @"key":String(command.live_conversion_key()), @"generation":@(command.live_conversion_generation()),
              @"session":String(std::to_string(input.id()))});
    Check(command.type() == SessionCommand::APPLY_ZENZ_LIVE_CORRECTION && input.id() == session &&
          command.live_conversion_generation() == 2 && command.live_conversion_key() == "かいぎ",
          "only the original Session-issued request is forwarded");
    Fixture(reply, "会議", 2);
    reply.set_live_conversion(live);
    reply.set_live_conversion_pending(false);
    reply.set_zenz_live_correction_pending(false);
    reply.clear_callback();
  };
  server.scripted_reply = [](Output& out) {
    Fixture(out, "かいぎ", 3);
    out.set_consumed(false);
    out.clear_callback();
    out.set_zenz_live_correction_pending(false);
  };
  const BOOL handled = Send(entry, field, kVK_ANSI_I, @"i");
  Observe(@{@"ignored":@(!server.last_output.consumed()), @"handled":@(handled),
            @"session":String(std::to_string(server.last_session)), @"sent":@(server.sent-sent),
            @"text":field.string, @"ticket":@(entry.scheduledTicket), @"schedules":@(entry.schedules),
            @"marks":@(entry.marks), @"inserts":@(entry.inserts), @"calls":@(calls)});
  Check(!handled && !server.last_output.consumed() && server.sent == sent + 2 && server.last_session == session &&
        entry.scheduledTicket == ticket && entry.schedules == 1 && entry.marks == 1 && calls == 0 &&
        [field.string isEqualToString:@"前かいぎ後"], "ignored answer: no new timer, redraw or poll");

  const uint64_t revision = field.observationRevision;
  if (changed) {
    const NSRange mark = field.markedRange;
    const NSRange caret = field.selectedRange;
    NSAttributedString* shown = [field.textStorage copy];
    [field advanceExternalRevision];
    const BOOL identical = [field.textStorage isEqualToAttributedString:shown];
    Observe(@{@"injected_revision":@(field.observationRevision), @"previous_revision":@(revision),
              @"before":shown.string, @"after":field.string, @"identical":@(identical),
              @"old_mark":Range(mark), @"new_mark":Range(field.markedRange),
              @"old_selection":Range(caret), @"new_selection":Range(field.selectedRange)});
    Check(identical && NSEqualRanges(mark, field.markedRange) && NSEqualRanges(caret, field.selectedRange) &&
          field.observationRevision == revision + 1, "only injected host revision changes; same visible editor");
  }
  const bool same = field.observationRevision == revision;
  Check(same == !changed && NSEqualRanges(field.markedRange,NSMakeRange(1,3)) &&
        [field.string isEqualToString:@"前かいぎ後"], "only the revision can change in this specimen");
  entry.secure = secure;
  field.observing = YES;
  [entry fireScheduledCorrection];
  field.observing = NO;
  Observe(@{@"wake":@1, @"same_revision":@(same), @"protected":@(entry.secure),
            @"text_reads":@(field.textReads), @"selection_reads":@(field.selectionReads),
            @"text":field.string, @"mark":Range(field.markedRange), @"calls":@(calls),
            @"schedules":@(entry.schedules), @"marks":@(entry.marks), @"inserts":@(entry.inserts)});
  Check(calls == int(active) && entry.marks == 1 + int(active) && entry.inserts == 0 &&
        [field.string isEqualToString:(active ? @"前会議後" : @"前かいぎ後")] &&
        NSEqualRanges(field.markedRange,NSMakeRange(1,active ? 2 : 3)) &&
        (secure ? field.reads == 0 : field.textReads > 0), "only current wake can show a correction");

  entry.secure = NO;
  [entry fireScheduledCorrection];
  server.correction_reply = {};
  Observe(@{@"wake":@2, @"calls":@(calls), @"marks":@(entry.marks), @"schedules":@(entry.schedules),
            @"inserts":@(entry.inserts), @"results":@(server.results-results), @"text":field.string});
  Check(calls == int(active) && entry.marks == 1 + int(active) && entry.schedules == 1 &&
        entry.inserts == 0 && server.results == results, "repeated timer cannot send, redraw, commit or reschedule");
}

void InspectLive(Loopback& server, const char* text) {
  TQTrialTextView* control = Field();
  control.string = @"対照";
  control.observing = YES;
  (void)[control selectedRange];
  (void)[control attributedSubstringForProposedRange:NSMakeRange(0,1) actualRange:nullptr];
  control.observing = NO;
  Observe(@{@"event":@"meter", @"count":@(control.reads)});
  for (Case mode : {Case::kContinue, Case::kSecure, Case::kField, Case::kMoved, Case::kUncertain}) {
    InspectSplit(server, mode, text);
  }
  VerifyPolicy(server, text, false, @NO);
  VerifyPolicy(server, text, true, @NO);
  VerifyPolicy(server, text, true, nil);
}
}  // namespace

int main(int argc, char** argv) {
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
    const bool live = argc == 3 && std::string_view(argv[1]) == "--r1-live";
    const bool basic = argc == 2 && std::string_view(argv[1]) == "--basic-live";
    const bool correction = argc == 2 && std::string_view(argv[1]) == "--correction";
    const bool live_correction = argc == 2 && std::string_view(argv[1]) == "--correction-live";
    const bool settings_switch = argc == 2 && std::string_view(argv[1]) == "--live-off-before-return";
    if (live || basic || live_correction || settings_switch) {
      if (live) config.set_session_keymap(mozc::config::Config::MSIME);
      config.set_incognito_mode(false);
      config.set_use_live_conversion(true);
      config.set_use_spelling_correction(true);
      config.set_learn_typing_corrections(true);
      absl::SetFlag(&FLAGS_use_history_rewriter, true);
    }
    const bool eisu_trial = argc == 2 && std::string_view(argv[1]) == "--eisu-passes-to-editor";
    if (eisu_trial) {
      config.set_incognito_mode(false);
      config.set_use_live_conversion(true);
      config.set_use_history_suggest(true);
      config.set_use_dictionary_suggest(true);
    }
    const std::string_view probe = argc == 2 ? argv[1] : "";
    const bool protect_backspace = probe == "--backspace-protected-after-reply";
    const bool incomplete_backspace = probe == "--backspace-missing-consumption";
    const bool backspace_trial = probe == "--backspace-live-off-reading" || protect_backspace ||
                                 incomplete_backspace;
    if (backspace_trial) config.set_use_zenz_live_correction(true);
    mozc::config::ConfigHandler::SetConfig(config);
    auto engine = mozc::Engine::CreateEngine(std::make_unique<const mozc::oss::OssDataManager>());
    Check(engine.ok(), "test-only Mozc engine created");
    [NSApplication sharedApplication];  // No app activation/window/IME registration.
    Loopback loop(std::move(engine).value());
    if (backspace_trial) {
      const auto behavior = protect_backspace ? BackspaceCase::kProtected :
          (incomplete_backspace ? BackspaceCase::kMissingConsumption : BackspaceCase::kPlain);
      BackspaceLiveOffReading(loop, behavior);
      return 0;
    }
    if (eisu_trial) {
      EisuPassesToEditor(loop);
      return 0;
    }
    if (correction || live_correction) {
      CheckCorrection(loop, live_correction, Wake::kCurrent);
      CheckCorrection(loop, live_correction, Wake::kSecure);
      CheckCorrection(loop, live_correction, Wake::kChangedRevision);
    } else if (argc == 2 && std::string_view(argv[1]) == "--undo-read-interruptions") {
      for (auto mode : {ReadInterruption::kSecureBefore, ReadInterruption::kSecureAfter,
                        ReadInterruption::kMoveAfter}) {
        InterruptUndoRead(loop, mode);
      }
    } else if (settings_switch) DisableLiveBeforeReturn(loop);
    else if (argc == 2 && std::string_view(argv[1]) == "--escape-plain-reading") {
      EscapePlainReading(loop);
    } else if (argc == 2 && std::string_view(argv[1]) == "--escape-protected-after-reply") {
      EscapePlainReading(loop, true);
    } else if (basic) BasicLiveInput(loop);
    else if (live) InspectLive(loop,argv[2]);
    else Run(loop);
    return 0;
  }
}
