// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <InputMethodKit/InputMethodKit.h>

#include <cstdio>
#include <cstdlib>
#include <functional>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "absl/flags/declare.h"
#include "absl/flags/flag.h"
#include "base/system_util.h"
#include "config/config_handler.h"
#include "data_manager/oss/oss_data_manager.h"
#include "engine/engine.h"
#include "mac/KeyCodeMap.h"
#include "mac/lifecycle_trial/WireFacts.h"
#include "mac/lifecycle_trial_swift-Swift.h"
#include "protocol/config.pb.h"
#include "session/session_handler.h"

ABSL_DECLARE_FLAG(int32_t, create_session_min_interval);

namespace {
using mozc::commands::Command;
using mozc::commands::Input;
using mozc::commands::KeyEvent;
using mozc::commands::Output;
using mozc::commands::SessionCommand;

void Check(bool ok, const char* message) {
  if (!ok) { std::fprintf(stderr, "FAIL %s\n", message); std::exit(1); }
}

void Log(NSDictionary* row) {
  NSData* data = [NSJSONSerialization dataWithJSONObject:row options:NSJSONWritingSortedKeys error:nullptr];
  Check(data != nil, "serializable observations");
  std::printf("%.*s\n", static_cast<int>(data.length), static_cast<const char*>(data.bytes));
}

NSArray* Range(NSRange range) { return @[@(range.location), @(range.length)]; }

struct RequestLog {
  uint64_t session;
  bool key;
  uint32_t code;
  KeyEvent::SpecialKey special;
};

// Actual SessionHandler evaluation with no launcher, retry loop, IPC or
// Client fallback. Only the next test hook may run after a key is evaluated.
struct OneEvaluation {
  explicit OneEvaluation(std::unique_ptr<mozc::Engine> engine) : handler(std::move(engine)) {}
  bool Evaluate(Input input, Output& out) {
    Command command;
    *command.mutable_input() = std::move(input);
    const auto& request = command.input();
    const bool key = request.type() == Input::SEND_KEY && request.key().special_key() != KeyEvent::ON;
    if (key || request.type() == Input::SEND_COMMAND) {
      requests.push_back({request.id(), key, request.key().key_code(), request.key().special_key()});
    }
    const bool success = handler.EvalCommand(&command);
    out = command.output();
    if (key) {
      auto notice = std::exchange(before_reply, {});
      if (notice) notice();
    }
    return success && out.error_code() == Output::SESSION_SUCCESS;
  }

  uint64_t Open() {
    Input create;
    create.set_type(Input::CREATE_SESSION);
    create.mutable_capability()->set_text_deletion(mozc::commands::Capability::DELETE_PRECEDING_TEXT);
    Output out;
    if (!Evaluate(std::move(create), out) || !out.has_id() || !out.id()) return 0;
    const uint64_t id = out.id();
    Input on;
    on.set_type(Input::SEND_KEY);
    on.set_id(id);
    on.mutable_key()->set_special_key(KeyEvent::ON);
    on.mutable_key()->set_mode(mozc::commands::HIRAGANA);
    if (!Evaluate(std::move(on), out)) return 0;
    last_opened = id;
    return id;
  }

  mozc::SessionHandler handler;
  uint64_t last_opened = 0;
  std::vector<RequestLog> requests;
  std::function<void()> before_reply;
};
}  // namespace

@protocol TQProbeProtection
@property(nonatomic, readonly) BOOL trialProtected;
@end

// Test-only. A nil server never contacts the installed input services.
@interface TQSDKInputProbe : IMKInputController <TQTrialPort>
@property(nonatomic, readonly) NSUInteger appKitAttempts;
- (void)useEvaluation:(OneEvaluation*)transport lifecycle:(TQTrialLifecycle*)shared;
@end

@implementation TQSDKInputProbe {
  OneEvaluation* _transport;
  TQTrialLifecycle* _swift;
  TQTrialOwner* _trialOwner;
  KeyCodeMap* _map;
  __weak id _currentClient;
  NSUInteger _appKitAttempts;
}

- (instancetype)initWithServer:(IMKServer*)server delegate:(id)delegate client:(id)inputClient {
  if (server) return nil;  // This manual class is not an input source.
  self = [super init];
  if (self) {
    _trialOwner = [TQTrialOwner new];
    _map = [KeyCodeMap new];
  }
  return self;
}

- (TQTrialOwner*)trialOwner { return _trialOwner; }
- (void)useEvaluation:(OneEvaluation*)transport lifecycle:(TQTrialLifecycle*)shared {
  _transport = transport;
  _swift = shared;
}

- (NSUInteger)appKitAttempts { return _appKitAttempts; }

- (void)activateServer:(id)sender {
  _currentClient = sender;
  [_swift activateHost:sender port:self];
}
- (void)deactivateServer:(id)sender {
  if (_currentClient == sender) _currentClient = nil;
  [_swift deactivateHost:sender port:self];
}
- (BOOL)handleEvent:(NSEvent*)event client:(id)sender {
  bool undo = false;
  TQKeyPacket* key = TrialKey(_map, event, undo);
  return key && [_swift handleKey:key code:key->key.key_code() undo:undo host:sender port:self];
}

- (id)trialOpenSession {
  const uint64_t identifier = _transport ? _transport->Open() : 0;
  return identifier ? @(identifier) : nil;
}

- (TQTrialReply*)trialSend:(id)packet session:(id)session secure:(BOOL)secure {
  Input input;
  input.set_type(Input::SEND_KEY);
  input.set_id([(NSNumber*)session unsignedLongLongValue]);
  *input.mutable_key() = static_cast<TQKeyPacket*>(packet)->key;
  if (secure) input.mutable_context()->set_input_field_type(mozc::commands::Context::PASSWORD);
  Output out;
  const bool received = _transport && _transport->Evaluate(std::move(input), out);
  return ReplyFacts(received, out);
}

// Native IMK does not provide the fixture revision. Swift cannot authorize
// deferred corrections or Undo merely because an app has these selectors.
- (void)trialSchedule:(uint64_t)ticket host:(id)host delay:(uint32_t)delay {}
- (TQTrialReply*)trialPoll:(id)packet session:(id)session { return ReplyFacts(false, Output()); }
- (TQTrialReply*)trialUndo:(uint64_t)tag session:(id)session prepare:(BOOL)prepare {
  return ReplyFacts(false, Output());
}

- (TQTrialObserved*)trialObserveHost:(id)host query:(TQTrialQuery*)query
                        authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead {
  id<IMKTextInput> text = host;
  const auto isSecure = [&] {
    if (![host respondsToSelector:@selector(trialProtected)]) return YES;
    return ((id<TQProbeProtection>)host).trialProtected;
  };
  NSValue* mark = nil;
  NSValue* caret = nil;
  NSNumber* length = nil;
  NSString* content = nil;
  const BOOL startedSecure = isSecure();
  const auto read = [&] {
    return authorizeRead([[TQTrialObserved alloc]
        initWithHost:_currentClient secure:startedSecure || isSecure()
              marked:mark text:nil caret:nil length:nil revision:nil]);
  };
  @try {
    if (_currentClient == host) {
      const NSRange seen = [text markedRange];
      mark = [NSValue valueWithRange:seen];
      const NSRange span = query.probe ? query.probe.rangeValue : seen;
      if (span.location != NSNotFound && span.length != 0 && read()) {
        NSAttributedString* value = [text attributedSubstringFromRange:span];
        if (value.length == span.length) content = value.string;
      }
      if (query.needsLength && read()) {
        const NSInteger n = [text length];
        if (n >= 0 && n != NSNotFound) length = @(n);
      }
      // Re-sample the mark after reading body/length and before the last
      // getter; never pair body from a different mark with a stale range.
      if (read() && !NSEqualRanges(seen, [text markedRange])) mark = nil;
      if ((seen.length == 0 || query.needsCaret) && read()) caret = [NSValue valueWithRange:[text selectedRange]];
    }
  } @catch (NSException* failure) {
    mark = nil; content = nil; caret = nil; length = nil;
  }
  const BOOL secure = startedSecure || isSecure();
  return [[TQTrialObserved alloc] initWithHost:_currentClient secure:secure marked:mark
                                        text:secure ? nil : content caret:secure ? nil : caret
                                      length:secure ? nil : length revision:nil];
}

- (TQTrialWrite)trialOffer:(TQTrialEdit*)edit host:(id)host query:(TQTrialQuery*)query
            authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead
                authorize:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorize {
  if (!authorize([self trialObserveHost:host query:query authorizeRead:authorizeRead])) {
    return TQTrialWriteNotOffered;
  }
  @try {
    ++_appKitAttempts;
    id<IMKTextInput> client = host;
    if (edit.isCommit) {
      [client insertText:edit.text replacementRange:edit.replacement];
    } else {
      [client setMarkedText:edit.styled ?: (id)edit.text selectionRange:edit.selection
           replacementRange:edit.replacement];
    }
    return TQTrialWriteReturned;
  } @catch (NSException* failure) {
    return TQTrialWriteUnknown;
  }
}
@end

// Like an IMK proxy, implements the subset of selectors that this manual
// experiment sends. No NSTextView API is used by the bridge or this fake.
@interface TQProbeText : NSObject <TQProbeProtection>
@property(nonatomic, readonly) NSString* body;
@property(nonatomic) NSRange markedRange;
@property(nonatomic) NSRange selectedRange;
@property(nonatomic) BOOL trialProtected;
@property(nonatomic) BOOL dropInsert;
@property(nonatomic) int markAttempts;
@property(nonatomic) int insertAttempts;
@property(nonatomic) int returnedInserts;
@property(nonatomic) int verificationReads;
@property(nonatomic) NSRange insertedAt;
@end

@implementation TQProbeText
- (instancetype)init {
  self = [super init];
  if (self) {
    _body = @"";
    _markedRange = NSMakeRange(NSNotFound, 0);
    _selectedRange = NSMakeRange(0, 0);
  }
  return self;
}

- (NSInteger)length { return _body.length; }
- (NSAttributedString*)attributedSubstringFromRange:(NSRange)range {
  if (_returnedInserts > 0) ++_verificationReads;
  if (range.location > _body.length || range.length > _body.length - range.location) return nil;
  return [[NSAttributedString alloc] initWithString:[_body substringWithRange:range]];
}
- (void)setMarkedText:(id)value selectionRange:(NSRange)selection replacementRange:(NSRange)range {
  ++_markAttempts;
  NSString* marked = [value isKindOfClass:NSAttributedString.class] ? [value string] : value;
  _body = [_body stringByReplacingCharactersInRange:range withString:marked];
  _markedRange = NSMakeRange(range.location, marked.length);
  _selectedRange = NSMakeRange(range.location + (selection.location == NSNotFound ?
                                   marked.length : selection.location), selection.length);
}
- (void)insertText:(id)value replacementRange:(NSRange)range {
  ++_insertAttempts;
  _insertedAt = range;
  if (!_dropInsert) {
    _body = [_body stringByReplacingCharactersInRange:range withString:value];
    _markedRange = NSMakeRange(NSNotFound, 0);
    _selectedRange = NSMakeRange(range.location + [value length], 0);
  }
  ++_returnedInserts;
}
@end

namespace {
TQSDKInputProbe* Entry(OneEvaluation& transport, TQProbeText* client,
                       TQTrialLifecycle* shared = nil, bool activate = true) {
  Class cls = NSClassFromString(@"TQSDKInputProbe");
  Check(cls && [cls isSubclassOfClass:IMKInputController.class] &&
        [cls instancesRespondToSelector:@selector(initWithServer:delegate:client:)] &&
        [cls instancesRespondToSelector:@selector(activateServer:)] &&
        [cls instancesRespondToSelector:@selector(deactivateServer:)] &&
        [cls instancesRespondToSelector:@selector(handleEvent:client:)] &&
        [client respondsToSelector:@selector(setMarkedText:selectionRange:replacementRange:)] &&
        [client respondsToSelector:@selector(insertText:replacementRange:)], "SDK classes and selectors resolve");
  TQSDKInputProbe* entry = [[cls alloc] initWithServer:nil delegate:nil client:client];
  Check(entry != nil, "SDK subclass initialized without a server");
  [entry useEvaluation:&transport lifecycle:shared ?: [TQTrialLifecycle new]];
  if (activate) [entry activateServer:client];
  return entry;
}
BOOL Key(TQSDKInputProbe* entry, TQProbeText* client, unsigned short code, NSString* chars) {
  return [entry handleEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
      modifierFlags:0 timestamp:0 windowNumber:0 context:nil characters:chars
      charactersIgnoringModifiers:chars isARepeat:NO keyCode:code] client:client];
}

void Commit(OneEvaluation& transport, bool silent) {
  TQProbeText* text = [TQProbeText new];
  TQSDKInputProbe* entry = Entry(transport, text);
  const size_t start = transport.requests.size();
  Check(Key(entry, text, kVK_ANSI_A, @"a") && [text.body isEqualToString:@"あ"] &&
        NSEqualRanges(text.markedRange, NSMakeRange(0, 1)) && transport.requests.size() == start + 1,
        "one actual a key produces one mark");
  text.dropInsert = silent;
  const BOOL handled = Key(entry, text, kVK_Return, @"\r");
  Check(transport.requests.size() == start + 2, "one Return request, not replayed");
  const auto first = transport.requests[start];
  const auto enter = transport.requests[start + 1];
  Check(first.key && enter.key && first.code == 'a' && enter.special == KeyEvent::ENTER &&
        first.session && first.session == enter.session, "same nonempty Session");
  const int reads = text.verificationReads;
  Check(handled && text.insertAttempts == 1 && text.returnedInserts == 1 &&
        NSEqualRanges(text.insertedAt, NSMakeRange(0, 1)) && reads > 0 &&
        [text.body isEqualToString:@"あ"] && text.markAttempts == 1 &&
        text.markedRange.length == (silent ? 1 : 0), "verify after one void SDK insertion");
  if (silent) {
    const BOOL space = Key(entry, text, kVK_Space, @" ");
    const BOOL again = Key(entry, text, kVK_Return, @"\r");
    Check(!space && !again && transport.requests.size() == start + 2 &&
          text.insertAttempts == 1 && text.markAttempts == 1, "failed verification retires the old operation");
  }
  Log(@{@"case":silent ? @"unreflected" : @"normal", @"body":text.body,
        @"mark_length":@(text.markedRange.length), @"insert_range":Range(text.insertedAt),
        @"attempts":@(text.insertAttempts), @"void_returns":@(text.returnedInserts),
        @"verification_reads":@(reads), @"marks":@(text.markAttempts),
        @"sends":@(transport.requests.size()-start), @"session":String(std::to_string(enter.session)),
        @"handled":@(handled)});
  [entry deactivateServer:text];
}

void SwitchField(OneEvaluation& transport) {
  TQProbeText* a = [TQProbeText new];
  TQProbeText* b = [TQProbeText new];
  TQSDKInputProbe* entry = Entry(transport, a);
  const size_t start = transport.requests.size();
  transport.before_reply = [&] { [entry activateServer:b]; };
  const BOOL old = Key(entry, a, kVK_ANSI_A, @"a");
  Check(old && transport.requests.size() == start + 1 &&
        transport.requests.back().code == 'a' && a.body.length == 0 && b.body.length == 0 &&
        a.markAttempts == 0 && b.markAttempts == 0 && a.insertAttempts == 0 && b.insertAttempts == 0,
        "direct B activation before A reply prevents writes to both");
  const auto old_session = transport.requests.back().session;
  Log(@{@"case":@"stale", @"a":a.body, @"b":b.body, @"a_writes":@(a.markAttempts+a.insertAttempts),
        @"b_writes":@(b.markAttempts+b.insertAttempts), @"sent":@(transport.requests.size()-start),
        @"session":String(std::to_string(old_session)), @"handled":@(old)});
  const BOOL fresh = Key(entry, b, kVK_ANSI_I, @"i");
  const auto next = transport.requests.back();
  Check(fresh && transport.requests.size() == start + 2 && next.code == 'i' && next.session &&
        next.session != old_session && a.body.length == 0 && a.markAttempts == 0 &&
        b.markAttempts == 1 && b.insertAttempts == 0 && [b.body isEqualToString:@"い"],
        "only the new field's key marks text on a fresh Session");
  Log(@{@"case":@"fresh", @"a":a.body, @"b":b.body, @"a_writes":@(a.markAttempts+a.insertAttempts),
        @"b_marks":@(b.markAttempts), @"b_inserts":@(b.insertAttempts), @"mark":Range(b.markedRange),
        @"sent":@(transport.requests.size()-start), @"session":String(std::to_string(next.session)),
        @"handled":@(fresh)});
  [entry deactivateServer:b];
}
// Unlike SwitchField, each SDK controller object has its own port token,
// but both act on one process-wide Swift ownership state.
void SwitchControllers(OneEvaluation& transport, bool sameClient) {
  TQProbeText* a = [TQProbeText new];
  TQProbeText* b = sameClient ? a : [TQProbeText new];
  TQTrialLifecycle* shared = [TQTrialLifecycle new];
  TQSDKInputProbe* first = Entry(transport, a, shared);
  TQSDKInputProbe* second = Entry(transport, b, shared, false);
  Check(first != second && first.trialOwner != second.trialOwner, "two controllers with distinct port identities");
  const size_t start = transport.requests.size();
  bool switched = false;
  transport.before_reply = [&] { [second activateServer:b]; switched = true; };
  const BOOL old = Key(first, a, kVK_ANSI_A, @"a");
  Check(old && switched && transport.requests.size() == start + 1 &&
        transport.requests.back().code == 'a' && a.body.length == 0 && b.body.length == 0 &&
        a.markAttempts == 0 && b.markAttempts == 0 && a.insertAttempts == 0 && b.insertAttempts == 0,
        "old A reply cannot write through either SDK controller");
  const auto before = transport.requests.back();
  const auto opened_by_b = transport.last_opened;
  Check(opened_by_b && opened_by_b != before.session, "B opens before A reply is processed");
  [first deactivateServer:a];
  const BOOL late = Key(first, a, kVK_ANSI_N, @"n");
  Check(!late && transport.requests.size() == start + 1 && a.markAttempts == 0 && b.markAttempts == 0,
        "late A deactivation and key cannot take B's active slot");
  Log(@{@"case":@"controller_stale", @"same_client":@(sameClient), @"different_owner":@(first.trialOwner != second.trialOwner),
        @"activated_b_before_reply":@(switched), @"late_a_key_handled":@(late),
        @"a":a.body, @"b":b.body, @"a_writes":@(a.markAttempts+a.insertAttempts),
        @"b_writes":@(b.markAttempts+b.insertAttempts), @"sent":@(transport.requests.size()-start),
        @"a_port_attempts":@(first.appKitAttempts), @"b_port_attempts":@(second.appKitAttempts),
        @"key":@(before.code), @"session":String(std::to_string(before.session)),
        @"b_opened":String(std::to_string(opened_by_b))});
  const BOOL fresh = Key(second, b, kVK_ANSI_I, @"i");
  const auto next = transport.requests.back();
  Check(fresh && transport.requests.size() == start + 2 && before.session && next.session &&
        next.session == opened_by_b && next.code == 'i' && a.insertAttempts == 0 &&
        (sameClient || (a.body.length == 0 && a.markAttempts == 0)) && b.markAttempts == 1 && b.insertAttempts == 0 &&
        [b.body isEqualToString:@"い"] && NSEqualRanges(b.markedRange, NSMakeRange(0, 1)),
        "after stale A notifications B still owns its original new Session and mark");
  Check(first.appKitAttempts == 0 && second.appKitAttempts == 1, "only B port executes the host effect");
  Log(@{@"case":@"controller_fresh", @"same_client":@(sameClient), @"a":a.body, @"b":b.body,
        @"a_port_attempts":@(first.appKitAttempts), @"b_port_attempts":@(second.appKitAttempts),
        @"a_writes":@(a.markAttempts+a.insertAttempts),
        @"b_marks":@(b.markAttempts), @"b_inserts":@(b.insertAttempts), @"mark":Range(b.markedRange),
        @"sent":@(transport.requests.size()-start), @"key":@(next.code),
        @"session":String(std::to_string(next.session)), @"handled":@(fresh)});
  [second deactivateServer:b];
}
}  // namespace

int main() {
  @autoreleasepool {
    const char* profile = std::getenv("TITIQ_TRIAL_PROFILE");
    Check(profile && std::string(profile).starts_with("/private/tmp/titiq-swift-entry-trial."),
          "requires a disposable profile");
    NSArray* contents = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:[NSString stringWithUTF8String:profile] error:nullptr];
    Check(contents && contents.count == 0, "the disposable profile is empty");
    mozc::SystemUtil::SetUserProfileDirectory(profile);
    absl::SetFlag(&FLAGS_create_session_min_interval, 0);
    auto config = mozc::config::ConfigHandler::GetCopiedConfig();
    config.set_session_keymap(mozc::config::Config::MACOS);
    config.set_incognito_mode(true);
    config.set_use_live_conversion(false);
    config.set_use_zenz_live_correction(false);
    mozc::config::ConfigHandler::SetConfig(config);
    auto engine = mozc::Engine::CreateEngine(std::make_unique<const mozc::oss::OssDataManager>());
    Check(engine.ok(), "OSS engine");
    [NSApplication sharedApplication];
    OneEvaluation transport(std::move(engine).value());
    Commit(transport, false);
    Commit(transport, true);
    SwitchField(transport);
    SwitchControllers(transport, false);
    SwitchControllers(transport, true);
    return 0;
  }
}
