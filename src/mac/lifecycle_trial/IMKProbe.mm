// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <InputMethodKit/InputMethodKit.h>

#include <algorithm>
#include <charconv>
#include <cmath>
#include <cstdio>
#include <string_view>
#include <cstdlib>
#include <functional>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "absl/flags/declare.h"
#include "absl/flags/flag.h"
#include "base/system_util.h"
#include "client/client_interface.h"
#include "config/config_handler.h"
#include "data_manager/oss/oss_data_manager.h"
#include "engine/engine.h"
#include "mac/KeyCodeMap.h"
#include "mac/lifecycle_trial/OffscreenSdkHost.inc"
#include "mac/lifecycle_trial/WireFacts.h"
#include "mac/lifecycle_trial/SingleWire.h"
#include "mac/lifecycle_trial/UnixSessionWire.h"
#include "mac/lifecycle_trial_swift-Swift.h"
#include "protocol/config.pb.h"
#include "renderer/mac/CandidateView.h"
#include "renderer/renderer_style_handler.h"
#include "renderer/table_layout.h"
#include "session/session_handler.h"

ABSL_DECLARE_FLAG(int32_t, create_session_min_interval);

namespace {
using mozc::commands::Command;
using mozc::commands::Input;
using mozc::commands::KeyEvent;
using mozc::commands::Output;
using mozc::commands::SessionCommand;
using mozc::mac_trial::SingleWire;
using SingleDelivery = mozc::client::Client::EditDelivery;

void Check(bool ok, const char* message) {
  if (!ok) { std::fprintf(stderr, "FAIL %s\n", message); std::exit(1); }
}

void Log(NSDictionary* row) {
  NSData* data = [NSJSONSerialization dataWithJSONObject:row options:NSJSONWritingSortedKeys error:nullptr];
  Check(data != nil, "serializable observations");
  std::printf("%.*s\n", static_cast<int>(data.length), static_cast<const char*>(data.bytes));
}

NSArray* Range(NSRange range) { return @[@(range.location), @(range.length)]; }

// Translation/ingress only: neither event is posted to the OS or sent to Session.
int CandidateDownAppKitFlags() {
  constexpr auto incidental = NSEventModifierFlagCapsLock |
      NSEventModifierFlagNumericPad | NSEventModifierFlagFunction;
  constexpr auto directionalChord = incidental | NSEventModifierFlagShift;
  NSString* arrow = [NSString stringWithFormat:@"%C",
      static_cast<unichar>(NSDownArrowFunctionKey)];
  bool ready = true;
  bool compatible = true;
  for (bool shift : {false, true}) {
    const auto requested = shift ? directionalChord : incidental;
    NSEvent* event = [NSEvent keyEventWithType:NSEventTypeKeyDown
        location:NSZeroPoint modifierFlags:requested timestamp:0 windowNumber:0 context:nil
        characters:arrow charactersIgnoringModifiers:arrow isARepeat:NO keyCode:kVK_DownArrow];
    const auto actual = event.modifierFlags;
    const bool sameEvent = event && event.type == NSEventTypeKeyDown &&
        event.keyCode == kVK_DownArrow &&
        (actual & NSEventModifierFlagDeviceIndependentFlagsMask) == requested;
    auto exactModifiers = [shift](const KeyEvent& key) {
      return (!key.has_modifiers() || !key.modifiers()) &&
          (shift ? key.modifier_keys_size() == 1 && key.modifier_keys(0) == KeyEvent::SHIFT
                 : key.modifier_keys_size() == 0);
    };
    KeyEvent old;
    KeyCodeMap* oldMap = [[KeyCodeMap alloc] init];
    const bool oldMapped = sameEvent &&
        [oldMap getMozcKeyCodeFromKeyEvent:event toMozcKeyEvent:&old];
    const bool legacy = oldMapped && old.has_special_key() &&
        old.special_key() == KeyEvent::DOWN && exactModifiers(old);
    TQTrialKeyIntent intent = TQTrialKeyIntentOrdinary;
    KeyCodeMap* trialMap = [[KeyCodeMap alloc] init];
    TQKeyPacket* packet = legacy ? TrialKey(trialMap, event, intent) : nil;
    const bool candidate = packet && intent == TQTrialKeyIntentCandidateDown;
    const bool packetSame = packet && packet->key.has_special_key() &&
        packet->key.special_key() == KeyEvent::DOWN && exactModifiers(packet->key);
    const bool routeOk = shift ? !candidate && (!packet || packetSame) : candidate && packetSame;
    ready = ready && legacy;
    compatible = compatible && routeOk;
    Log(@{@"phase": shift ? @"shift_contrast" : @"incidental_only",
          @"requested": @(requested), @"observed": @(actual), @"same_event": @(sameEvent),
          @"old_mapped": @(oldMapped), @"legacy_exact": @(legacy), @"old_down": @(old.has_special_key() && old.special_key() == KeyEvent::DOWN),
          @"old_mod_count": @(old.modifier_keys_size()),
          @"old_shift": @(old.modifier_keys_size() == 1 && old.modifier_keys(0) == KeyEvent::SHIFT),
          @"packet_exists": @(packet != nil), @"packet_exact": @(packetSame),
          @"candidate_navigation": @(candidate), @"route_ok": @(routeOk)});
  }
  Log(@{@"phase": @"done", @"preconditions": @(ready), @"compatible": @(compatible),
        @"os_posted": @NO, @"session_called": @NO});
  return ready ? (compatible ? 0 : 1) : 2;
}


class CandidateNotice final : public mozc::client::SendCommandInterface {
 public:
  std::function<void(const SessionCommand&)> dispatch;
  bool SendCommand(const SessionCommand& command, Output*) override {
    dispatch(command);
    return true;
  }
};

struct Tap {
  uint64_t ticket;
  int32_t candidate;
};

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
    if (request.type() == Input::SEND_COMMAND) {
      last_command = request.command();
      last_command_output = command.output();
    }
    if (key) {
      if (observedKeyOutput) *observedKeyOutput = out;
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
  SessionCommand last_command;
  Output last_command_output;
  std::vector<RequestLog> requests;
  Output* observedKeyOutput = nullptr;
  std::function<void()> before_reply;
};
}  // namespace

// Owned-host fault only: this never stands in for macOS secure input.
@interface TQFinalRevisionProtectionProbe : TQProbeText
@property(nonatomic, readonly) BOOL transitionedDuringRevision;
@property(nonatomic, readonly) BOOL protectionObservedAfterRevision;
@property(nonatomic, readonly) uint64_t revisionAtTransition;
@property(nonatomic, readonly) NSUInteger writeEntries;
- (void)armWithWire:(mozc::mac_trial::SingleWire*)wire session:(uint64_t)session mark:(NSRange)mark;
- (void)disarm;
@end

@implementation TQFinalRevisionProtectionProbe {
  mozc::mac_trial::SingleWire* _armedWire;
  uint64_t _session;
  size_t _callsOnArm;
  NSUInteger _writesOnArm;
  NSRange _expectedMark;
  BOOL _sawMarkedRead;
  BOOL _transitionedDuringRevision;
  BOOL _protectionObservedAfterRevision;
  uint64_t _revisionAtTransition;
  NSUInteger _writeEntries;
}
- (BOOL)transitionedDuringRevision { return _transitionedDuringRevision; }
- (BOOL)protectionObservedAfterRevision { return _protectionObservedAfterRevision; }
- (uint64_t)revisionAtTransition { return _revisionAtTransition; }
- (NSUInteger)writeEntries { return _writeEntries; }
- (void)armWithWire:(mozc::mac_trial::SingleWire*)wire session:(uint64_t)session mark:(NSRange)mark {
  _armedWire = wire;
  _session = session;
  _callsOnArm = wire->calls.size();
  _writesOnArm = _writeEntries;
  _expectedMark = mark;
}
- (void)disarm { _armedWire = nullptr; }
- (BOOL)beforeWriteAfterRealReturn {
  if (!_armedWire || _writeEntries != _writesOnArm ||
      _armedWire->calls.size() != _callsOnArm + 1 || _armedWire->latest != SingleDelivery::kReply) return NO;
  const auto& call = _armedWire->calls.back();
  return call.input.type() == Input::SEND_KEY && call.input.id() == _session &&
      call.input.key().special_key() == KeyEvent::ENTER && call.evaluated && call.evaluation_result;
}
- (BOOL)titiqProtected {
  const BOOL secure = [super titiqProtected];
  if (secure && _transitionedDuringRevision && [self beforeWriteAfterRealReturn]) {
    _protectionObservedAfterRevision = YES;
  }
  return secure;
}
- (NSNumber*)titiqRevision {
  NSNumber* revision = [super titiqRevision];
  // The ordinary Return's post-reply observation has already read the
  // owned mark. Flip on its next revision, regardless of protection order.
  const BOOL shouldTransition = revision && _sawMarkedRead && !_transitionedDuringRevision &&
      !self.trialProtected && [self beforeWriteAfterRealReturn];
  if (shouldTransition) {
    _transitionedDuringRevision = YES;
    _revisionAtTransition = revision.unsignedLongLongValue;
    self.trialProtected = YES;  // Same object, text, range and revision; only protection changes.
  }
  return revision;
}
- (NSAttributedString*)attributedSubstringFromRange:(NSRange)range {
  NSAttributedString* value = [super attributedSubstringFromRange:range];
  if ([self beforeWriteAfterRealReturn] && !self.trialProtected && NSEqualRanges(range, _expectedMark) &&
      value && value.length == _expectedMark.length) _sawMarkedRead = YES;
  return value;
}
- (void)setMarkedText:(id)value selectionRange:(NSRange)selection replacementRange:(NSRange)range {
  ++_writeEntries;  // Count the selector even if the existing fixture later denies or drops it.
  [super setMarkedText:value selectionRange:selection replacementRange:range];
}
- (void)insertText:(id)value replacementRange:(NSRange)range {
  ++_writeEntries;
  [super insertText:value replacementRange:range];
}
@end

#if defined(TITIQ_VERIFY_INSTANCE)
@interface TQRetiringGetterProbe : TQProbeText
@property(nonatomic, readonly) NSUInteger revisionGetterAttempts;
@end

@implementation TQRetiringGetterProbe {
  NSUInteger _revisionGetterAttempts;
}
- (NSUInteger)revisionGetterAttempts { return _revisionGetterAttempts; }
- (NSNumber*)titiqRevision {
  ++_revisionGetterAttempts;
  return [super titiqRevision];
}
@end
#endif

@interface TQCandidatePicture : NSObject {
 @public
  mozc::commands::CandidateWindow window;
}
@end
@implementation TQCandidatePicture
@end

@interface TQSDKInputProbe : IMKInputController <TQTrialPort, TQSwiftCandidateDisplay>
@property(nonatomic, readonly) NSUInteger draws;
@property(nonatomic, readonly) NSUInteger dismissals;
@property(nonatomic, readonly) BOOL drawnBareSuggestion;
@property(nonatomic, readonly) uint64_t drawnTicket;
@property(nonatomic, readonly) TQTrialList* painted;
- (void)prepareCandidateView;
- (TQTrialList*)snapshot:(const Output&)out;
- (void)watchCandidateNotice:(SessionCommand*)notice;
- (std::optional<Tap>)captureClick:(int)row;
- (BOOL)isCurrentFirstDrawnRow:(Tap)tap;
- (void)redraw:(id)host;
- (void)deliverTap:(Tap)tap to:(id)host;
@property(nonatomic, readonly) NSUInteger appKitAttempts;
- (void)useEvaluation:(OneEvaluation*)transport lifecycle:(TQTrialLifecycle*)shared;
- (void)usePreparedWire:(mozc::mac_trial::SingleWire*)wire;
@end

@implementation TQSDKInputProbe {
  OneEvaluation* _transport;
  mozc::mac_trial::SingleWire* _preparedWire;
  TQTrialLifecycle* _swift;
  TQTrialOwner* _trialOwner;
  KeyCodeMap* _map;
  __weak id _currentClient;
  NSUInteger _appKitAttempts;
  std::unique_ptr<CandidateNotice> _notice;
  CandidateView* _candidateView;
  SessionCommand* _watchedNotice;
  std::optional<Tap> _tap;
  TQTrialList* _painted;
  std::optional<int32_t> _drawnFirstRowID;
  BOOL _drawnBareSuggestion;
  uint64_t _drawnTicket;
  NSUInteger _draws;
  NSUInteger _dismissals;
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

- (void)usePreparedWire:(mozc::mac_trial::SingleWire*)wire {
  _preparedWire = wire;
  _swift = [TQTrialLifecycle new];
}

- (void)activateServer:(id)sender {
  _currentClient = sender;
  [_swift activateHost:sender port:self];
}
- (void)deactivateServer:(id)sender {
  if (_currentClient == sender) _currentClient = nil;
  [_swift deactivateHost:sender port:self];
}
- (BOOL)handleEvent:(NSEvent*)event client:(id)sender {
  TQTrialKeyIntent intent = TQTrialKeyIntentOrdinary;
  TQKeyPacket* key = TrialKey(_map, event, intent);
  return key && [_swift handleKey:key code:key->key.key_code() intent:intent host:sender port:self];
}

- (id)trialOpenSession {
  if (_preparedWire) return [TQPreparedClient prepareWithWire:_preparedWire];
  const uint64_t identifier = _transport ? _transport->Open() : 0;
  return identifier ? @(identifier) : nil;
}

- (TQTrialReply*)trialSend:(id)packet session:(id)session secure:(BOOL)secure {
  if (_preparedWire) return [static_cast<TQPreparedClient*>(session) send:packet secure:secure];
  Input input;
  input.set_type(Input::SEND_KEY);
  input.set_id([(NSNumber*)session unsignedLongLongValue]);
  *input.mutable_key() = static_cast<TQKeyPacket*>(packet)->key;
  if (secure) input.mutable_context()->set_input_field_type(mozc::commands::Context::PASSWORD);
  Output out;
  const bool explicitSuggestion = input.has_request_suggestion();
  const bool suggestion = input.request_suggestion();
  const bool received = _transport && _transport->Evaluate(std::move(input), out);
  TQTrialList* snapshot = _candidateView ? [self snapshot:out] : nil;
  if (_candidateView) {
    const auto& window = out.candidate_window();
    NSMutableArray* rows = [NSMutableArray array];
    for (const auto& item : window.candidate()) {
      [rows addObject:@{@"id":item.has_id() ? (id)@(item.id()) : NSNull.null,
                        @"text":String(item.value()) ?: @"(invalid UTF8)"}];
    }
    Log(@{@"diag":@"wire", @"ascii":@(static_cast<TQKeyPacket*>(packet)->key.key_code()),
          @"session":String(std::to_string([(NSNumber*)session unsignedLongLongValue])),
          @"received":@(received), @"consumed":@(out.consumed()),
          @"explicit_suggest":@(explicitSuggestion), @"request_suggest":@(suggestion),
          @"has_window":@(out.has_candidate_window()), @"has_category":@(window.has_category()),
          @"category":@(window.category()), @"suggestion":@(window.category() == mozc::commands::SUGGESTION),
          @"focused":@(window.has_focused_index()), @"raw_rows":rows,
          @"projected":@(snapshot != nil), @"projected_count":@(snapshot.rows.count),
          @"live":@(out.live_conversion()), @"pending":@(out.zenz_live_correction_pending()),
          @"result":@(out.has_result())});
  }
  return ReplyFacts(received, out, snapshot);
}

- (TQTrialList*)snapshot:(const Output&)out {
  if (!out.has_candidate_window()) return nil;
  const auto& window = out.candidate_window();
  TQCandidatePicture* picture = [TQCandidatePicture new];
  picture->window = window;
  NSMutableArray<TQTrialRow*>* rows = [NSMutableArray array];
  for (const auto& item : window.candidate()) {
    NSString* text = String(item.value());
    if (!item.has_id() || !text.length) return nil;
    [rows addObject:[[TQTrialRow alloc] initWithID:item.id() text:text]];
  }
  TQTrialListCategory category = TQTrialListCategoryOther;
  if (window.has_category()) {
    switch (window.category()) {
      case mozc::commands::SUGGESTION: category = TQTrialListCategorySuggestion; break;
      case mozc::commands::CONVERSION: category = TQTrialListCategoryConversion; break;
      default: break;
    }
  }
  return [[TQTrialList alloc] initWithRows:rows packet:picture category:category
                                   focused:window.has_focused_index()];
}

- (void)prepareCandidateView {
  _candidateView = [[CandidateView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
  _notice = std::make_unique<CandidateNotice>();
  __weak TQSDKInputProbe* weakSelf = self;
  _notice->dispatch = [weakSelf](const SessionCommand& command) {
    TQSDKInputProbe* strongSelf = weakSelf;
    if (strongSelf && strongSelf->_watchedNotice) *strongSelf->_watchedNotice = command;
    if (!strongSelf || !command.has_id() ||
        (command.type() != SessionCommand::SUBMIT_CANDIDATE &&
         command.type() != SessionCommand::SELECT_CANDIDATE)) return;
    const auto& token = command.mac_input_session_id();
    uint64_t ticket = 0;
    const auto parsed = std::from_chars(token.data(), token.data() + token.size(), ticket);
    if (parsed.ec != std::errc() || parsed.ptr != token.data() + token.size() || !ticket) return;
    // The isolated route only transports row address and opaque ticket.
    // Candidate category and text for Mozc come from the Swift snapshot.
    strongSelf->_tap = Tap{ticket, command.id()};
  };
  [_candidateView setSendCommandInterface:_notice.get()];
}
- (NSUInteger)draws { return _draws; }
- (NSUInteger)dismissals { return _dismissals; }
- (BOOL)drawnBareSuggestion { return _drawnBareSuggestion; }
- (TQTrialList*)painted { return _painted; }
- (uint64_t)drawnTicket { return _drawnTicket; }
- (BOOL)trialPresent:(TQTrialList*)list ticket:(uint64_t)ticket {
  auto* packet = static_cast<TQCandidatePicture*>(list.packet);
  if (![self drawWindow:packet->window ticket:ticket]) return NO;
  _painted = list;
  return YES;
}
- (BOOL)drawWindow:(const mozc::commands::CandidateWindow&)snapshot ticket:(uint64_t)ticket {
  if (!_candidateView) return NO;
  auto window = snapshot;
  window.set_mac_input_session_id(std::to_string(ticket));
  mozc::renderer::RendererStyle style;
  mozc::renderer::RendererStyleHandler::GetDefaultRendererStyle(&style);
  [_candidateView setCandidateWindow:&window style:style cornerRadius:4];
  const NSSize size = [_candidateView updateLayout];
  const bool layout = size.width > 0 && size.height > 0 && size.width <= 4096 && size.height <= 4096;
  Log(@{@"diag":@"present", @"ticket":@(ticket), @"layout":@(layout), @"rows":@(window.candidate_size())});
  if (!layout) return NO;
  _candidateView.frameSize = size;
  NSBitmapImageRep* bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr
      pixelsWide:std::ceil(size.width) pixelsHigh:std::ceil(size.height) bitsPerSample:8
      samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
      bytesPerRow:0 bitsPerPixel:0];
  NSGraphicsContext* graphics = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
  if (!graphics || !bitmap.bitmapData) {
    Log(@{@"diag":@"pixels", @"ticket":@(ticket), @"nonempty":@NO});
    return NO;
  }
  auto* pixels = bitmap.bitmapData;
  const NSInteger length = bitmap.bytesPerRow * bitmap.pixelsHigh;
  std::fill(pixels, pixels + length, 0);
  [NSGraphicsContext saveGraphicsState];
  NSGraphicsContext.currentContext = graphics;
  [_candidateView drawRect:_candidateView.bounds];
  [NSGraphicsContext restoreGraphicsState];
  const bool painted = std::any_of(pixels, pixels + length, [](UInt8 byte) { return byte != 0; });
  Log(@{@"diag":@"pixels", @"ticket":@(ticket), @"nonempty":@(painted)});
  if (!painted) return NO;
  _drawnFirstRowID.reset();
  if (window.candidate_size() && window.candidate(0).has_id()) {
    _drawnFirstRowID = window.candidate(0).id();
  }
  _drawnBareSuggestion = snapshot.has_category() && snapshot.category() == mozc::commands::SUGGESTION &&
      !snapshot.has_focused_index() && !snapshot.has_footer() && !snapshot.has_usages() &&
      !snapshot.has_sub_candidate_window() && !snapshot.has_pin_reading() &&
      !snapshot.has_mac_input_session_id() && snapshot.candidate_size() == 3 &&
      std::all_of(snapshot.candidate().begin(), snapshot.candidate().end(), [](const auto& row) {
        return !row.has_annotation() && !row.has_pinned() && !row.has_pin_eligible() && !row.has_information_id();
      });
  _drawnTicket = ticket;
  ++_draws;
  return YES;
}
- (void)trialDismiss:(uint64_t)ticket {
  if (ticket != _drawnTicket) return;
  _painted = nil;
  _drawnFirstRowID.reset();
  _drawnBareSuggestion = NO;
  _drawnTicket = 0;
  ++_dismissals;
}
- (void)hideTicket:(uint64_t)ticket { [self trialDismiss:ticket]; }
- (void)watchCandidateNotice:(SessionCommand*)notice { _watchedNotice = notice; }
- (std::optional<Tap>)captureClick:(int)row {
  const auto rect = [_candidateView tableLayout]->GetRowRect(row);
  const NSPoint local = NSMakePoint((rect.Left() + rect.Right()) / 2.0, (rect.Top() + rect.Bottom()) / 2.0);
  const NSPoint point = [_candidateView convertPoint:local toView:nil];
  const auto mouse = [&](NSEventType type) {
    return [NSEvent mouseEventWithType:type location:point modifierFlags:0 timestamp:0
                        windowNumber:0 context:nil eventNumber:0 clickCount:1 pressure:1.0];
  };
  _tap.reset();
  [_candidateView mouseDown:mouse(NSEventTypeLeftMouseDown)];
  [_candidateView mouseUp:mouse(NSEventTypeLeftMouseUp)];
  return std::exchange(_tap, std::nullopt);
}
- (BOOL)isCurrentFirstDrawnRow:(Tap)tap {
  return _drawnTicket && tap.ticket == _drawnTicket &&
      _drawnFirstRowID && tap.candidate == *_drawnFirstRowID;
}
- (void)redraw:(id)host { [_swift redisplayHost:host port:self]; }
- (void)deliverTap:(Tap)tap to:(id)host {
  [_swift candidate:tap.candidate ticket:tap.ticket host:host port:self];
}
- (TQTrialReply*)trialCandidate:(TQTrialCandidateAction)action id:(int32_t)identifier
                          text:(NSString*)text session:(id)session {
  Input input;
  input.set_type(Input::SEND_COMMAND);
  input.set_id([(NSNumber*)session unsignedLongLongValue]);
  auto* request = input.mutable_command();
  const bool submit = action == TQTrialCandidateActionSubmit;
  request->set_type(submit ? SessionCommand::SUBMIT_CANDIDATE : SessionCommand::SELECT_CANDIDATE);
  request->set_id(identifier);
  request->set_candidate_category(submit ? mozc::commands::SUGGESTION : mozc::commands::CONVERSION);
  request->set_text(text.UTF8String);
  Output out;
  const bool received = _transport && _transport->Evaluate(std::move(input), out);
  return ReplyFacts(received, out, [self snapshot:out]);
}

// Native IMK does not provide the fixture revision. Swift cannot authorize
// deferred corrections or Undo merely because an app has these selectors.
- (void)trialSchedule:(uint64_t)ticket host:(id)host delay:(uint32_t)delay {}
- (TQTrialReply*)trialPoll:(id)packet session:(id)session { return ReplyFacts(false, Output()); }
- (TQTrialReply*)trialUndo:(uint64_t)tag session:(id)session prepare:(BOOL)prepare {
  return ReplyFacts(false, Output());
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
  id<IMKTextInput> text = host;
  const auto isSecure = [&]() -> BOOL {
    if (!live() || ![host respondsToSelector:@selector(trialProtected)] || !live()) return YES;
    const BOOL protectedNow = ((id<TQProbeProtection>)host).trialProtected;
    return !live() || protectedNow;
  };
  NSValue* mark = nil;
  NSValue* caret = nil;
  NSNumber* length = nil;
  NSString* content = nil;
  const BOOL startedSecure = isSecure();
  if (!live()) return unavailable();
  id<TQProbeRevision> fixture = _candidateView && [host respondsToSelector:@selector(trialRevision)] ? host : nil;
  if (!live()) return unavailable();
  const uint64_t basis = fixture.trialRevision;
  const auto read = [&] {
    if (!live()) return false;
    const BOOL secure = startedSecure || isSecure();
    return live() && authorizeRead([[TQTrialObserved alloc]
        initWithHost:_currentClient secure:secure marked:mark text:nil caret:nil length:nil revision:nil]) && live();
  };
  @try {
    if (_currentClient == host && live()) {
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
  if (!live()) return unavailable();
  const BOOL secure = startedSecure || isSecure();
  if (!live()) return unavailable();
  NSNumber* revision = fixture && !secure && basis == fixture.trialRevision ? @(basis) : nil;
  if (!live()) return unavailable();
  if (fixture) {
    Log(@{@"diag":@"observed", @"same_host":@(_currentClient == host), @"protected":@(secure),
          @"mark":mark ? Range(mark.rangeValue) : @[], @"verified_text":secure || !content ? @"" : content,
          @"revision":(id)revision ?: NSNull.null, @"probe":query.probe ? Range(query.probe.rangeValue) : @[]});
  }
  return [[TQTrialObserved alloc] initWithHost:_currentClient secure:secure marked:mark
                                        text:secure ? nil : content caret:secure ? nil : caret
                                      length:secure ? nil : length revision:revision];
}

- (TQTrialWrite)trialOffer:(TQTrialEdit*)edit host:(id)host query:(TQTrialQuery*)query
                isCurrent:(NS_NOESCAPE BOOL (^)(TQTrialHostPhase))isCurrent
            authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead
                authorize:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorize {
  TQTrialObserved* now = [self trialObserveHost:host query:query isCurrent:isCurrent
                                authorizeRead:authorizeRead];
  if (!isCurrent(TQTrialHostPhaseObservation) || !authorize(now) ||
      !isCurrent(TQTrialHostPhaseAuthorizedWrite)) return TQTrialWriteNotOffered;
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

namespace {
TQSDKInputProbe* SDKEntry(TQProbeText* client) {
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
  return entry;
}

TQSDKInputProbe* Entry(OneEvaluation& transport, TQProbeText* client,
                       TQTrialLifecycle* shared = nil, bool activate = true) {
  TQSDKInputProbe* entry = SDKEntry(client);
  [entry useEvaluation:&transport lifecycle:shared ?: [TQTrialLifecycle new]];
  if (activate) [entry activateServer:client];
  return entry;
}

// Facts only from the real engine response. In particular, no protobuf,
// candidate strings, Session IDs or text values enter the receipt.
NSDictionary* PassivePacketFacts(const Output& out) {
  int unknownNodes = 0;
  const auto unknown = [&](const auto& node) {
    unknownNodes += !node.unknown_fields().empty();
  };
  const auto& window = out.candidate_window();
  const auto& preedit = out.preedit();
  const auto& all = out.all_candidate_words();
  unknown(out);
  unknown(window);
  unknown(preedit);
  unknown(out.status());
  if (window.has_footer()) unknown(window.footer());
  bool preeditValid = out.has_preedit() && preedit.has_cursor() && preedit.segment_size() > 0;
  uint64_t scalarCount = 0;
  for (const auto& segment : preedit.segment()) {
    unknown(segment);
    NSString* text = String(segment.value());
    preeditValid = preeditValid && text.length && segment.has_value_length() &&
        [text lengthOfBytesUsingEncoding:NSUTF32LittleEndianStringEncoding] ==
            uint64_t{segment.value_length()} * 4;
    scalarCount += segment.value_length();
  }
  preeditValid = preeditValid && preedit.cursor() <= scalarCount;
  std::vector<int32_t> ids;
  bool rowsValid = window.candidate_size() > 0;
  int sharedRows = 0, annotated = 0, actionable = 0;
  int index = 0;
  for (const auto& row : window.candidate()) {
    unknown(row);
    const auto& annotation = row.annotation();
    unknown(annotation);
    annotated += row.has_annotation();
    actionable += row.pinned() || row.pin_eligible() || annotation.has_shortcut() ||
        annotation.deletable() || annotation.suppressible();
    rowsValid = rowsValid && row.has_id() && row.has_index() &&
        row.index() == static_cast<uint32_t>(index++) && String(row.value()).length &&
        std::find(ids.begin(), ids.end(), row.id()) == ids.end();
    ids.push_back(row.id());
    sharedRows += std::any_of(all.candidates().begin(), all.candidates().end(),
        [&](const auto& word) {
          return row.has_id() && word.has_id() && word.id() == row.id() &&
                 word.has_value() && word.value() == row.value();
        });
  }
  const auto list = [&](const mozc::commands::CandidateList& value, bool present) {
    unknown(value);
    for (const auto& word : value.candidates()) {
      unknown(word);
      unknown(word.annotation());
    }
    return @{@"present":@(present), @"rows":@(value.candidates_size()),
              @"has_category":@(value.has_category()), @"category":@(value.category()),
              @"focused":@(value.has_focused_index())};
  };
  const auto allFacts = list(all, out.has_all_candidate_words());
  const auto incognitoFacts = list(out.incognito_candidate_words(), out.has_incognito_candidate_words());
  const auto debugFacts = list(out.removed_candidate_words_for_debug(),
                              out.has_removed_candidate_words_for_debug());
  return @{@"consumed_known":@(out.has_consumed()), @"consumed":@(out.consumed()),
           @"preedit_segments":@(preedit.segment_size()), @"preedit_valid":@(preeditValid),
           @"preedit_highlighted":@(preedit.has_highlighted_position()),
           @"live":@(out.live_conversion()), @"live_pending":@(out.live_conversion_pending()),
           @"pre_live_reading":@(out.pre_live_conversion_reading()),
           @"correction_pending":@(out.zenz_live_correction_pending()),
           @"correction_context":@(out.zenz_preceding_text_request_length() != 0),
           @"result":@(out.has_result()), @"deletion":@(out.has_deletion_range()),
           @"callback":@(out.has_callback()), @"url":@(out.has_url()), @"tool":@(out.has_launch_tool_mode()),
           @"config":@(out.has_config() || out.has_config_update_result()),
           @"returned_key":@(out.has_key()), @"reload":@(out.has_engine_reload_response()),
           @"lookup":@(out.has_dictionary_cost_lookup_result()),
           @"replay":@(out.replay_key_after_commit() || out.has_command_sequence_resume_generation()),
           @"private":@(out.private_input()),
           @"window":@{@"present":@(out.has_candidate_window()),
                       @"has_category":@(window.has_category()), @"category":@(window.category()),
                       @"focused":@(window.has_focused_index()), @"size_present":@(window.has_size()),
                       @"size":@(window.size()), @"position_present":@(window.has_position()),
                       @"position_within_preedit":@(window.position() <= scalarCount),
                       @"display_type_present":@(window.has_display_type()), @"display_type":@(window.display_type()),
                       @"subwindow":@(window.has_sub_candidate_window()), @"usages":@(window.has_usages()),
                       @"footer":@(window.has_footer()), @"pin_reading":@(window.has_pin_reading()),
                       @"renderer_token":@(window.has_mac_input_session_id()),
                       @"rows":@(window.candidate_size()), @"rows_shape_valid":@(rowsValid),
                       @"annotated_rows":@(annotated), @"actionable_row_flags":@(actionable),
                       @"rows_matching_all_words":@(sharedRows)},
           @"all_words":allFacts, @"incognito_words":incognitoFacts, @"removed_debug_words":debugFacts,
           // Lite stores opaque unknown wire bytes. Count touched message
           // nodes instead of making up a number of fields from their bytes.
           @"unknown_payload_nodes":@(unknownNodes)};
}

bool PassiveProbeIsNonactive() {
  NSApplication* app = NSApp;
  return app && app.activationPolicy == NSApplicationActivationPolicyProhibited && !app.active;
}

constexpr unsigned short kPassiveCodes[] = {kVK_ANSI_A, kVK_ANSI_R, kVK_ANSI_I, kVK_ANSI_G, kVK_ANSI_A};
NSString* PassivePrefix() { return @"ariga"; }

void ObservePassivePrefix(OneEvaluation& transport) {
  NSString* prefix = PassivePrefix();
  TQProbeText* field = [TQProbeText new];
  [field seedAroundCaret];
  TQSDKInputProbe* entry = Entry(transport, field);  // No candidate view or sink.
  const auto session = transport.last_opened;
  const auto first = transport.requests.size();
  Check(session != 0, "real isolated Session opened");
  for (NSUInteger i = 0; i < prefix.length; ++i) {
    const bool nonactiveBefore = PassiveProbeIsNonactive();
    Check(nonactiveBefore, "shape diagnostic requires an inactive application before each key");
    Output out;
    transport.observedKeyOutput = &out;
    const bool handled = Key(entry, field, kPassiveCodes[i], [prefix substringWithRange:NSMakeRange(i, 1)]);
    const bool nonactiveAfter = PassiveProbeIsNonactive();
    transport.observedKeyOutput = nullptr;
    const bool same = transport.requests.size() == first + i + 1 &&
        transport.requests.back().key && transport.requests.back().session == session &&
        transport.requests.back().code == [prefix characterAtIndex:i] &&
        out.has_id() && out.id() == session;
    const bool passive = out.has_candidate_window() && out.candidate_window().has_category() &&
        out.candidate_window().category() == mozc::commands::SUGGESTION &&
        !out.candidate_window().has_focused_index() && out.candidate_window().candidate_size() > 0;
    Log(@{@"phase":@"passive_packet_shape", @"ordinal":@(i + 1), @"same_session_and_one_send":@(same),
          @"sdk_handled":@(handled), @"marks":@(field.markAttempts), @"inserts":@(field.insertAttempts),
          @"draws":@(entry.draws), @"nonactive_before":@(nonactiveBefore),
          @"nonactive_after":@(nonactiveAfter), @"output":PassivePacketFacts(out)});
    Check(nonactiveAfter, "shape diagnostic requires an inactive application after each key");
    Check(handled && same && out.has_consumed() && out.consumed() &&
          !out.has_result() && field.markAttempts == i + 1 && !field.insertAttempts &&
          !entry.draws && !field.trialProtected, "shape diagnostic: only ordinary isolated marks");
    Check(i + 1 == prefix.length ? passive : !out.has_candidate_window(),
          "expected first passive response on key five; no extended input");
  }
  [entry deactivateServer:field];
}

// The same regular key sequence through the prepared client and the real Swift
// controller. Only its manual endpoint can opt into the passive projection.
uint64_t PreparedPassivePreview(SingleWire& wire, bool displayOnly, uint64_t previousSession) {
  TQProbeText* host = [TQProbeText new];
  [host seedAroundCaret];
  TQSDKInputProbe* drawing = SDKEntry(host);
  [drawing prepareCandidateView];
  auto endpoint = displayOnly ? wire.MakePassivePreviewEndpoint() : wire.MakeEndpoint();
  TQSwiftInputController* entry = mozc::mac_candidate::MakeIsolatedController(
      host, std::move(endpoint), drawing);
  Check(entry && PassiveProbeIsNonactive(), "isolated inactive prepared preview controller");
  const int openings = wire.openings;
  const size_t controls = wire.calls.size();
  [entry activateServer:host];
  Check(wire.setup == SingleDelivery::kReply && wire.openings == openings + 1 &&
        wire.calls.size() == controls + 2, "one prepared Session opening per arm");
  const auto& create = wire.calls[controls];
  const auto& on = wire.calls[controls + 1];
  const uint64_t session = on.input.id();
  Check(create.evaluated && create.input.type() == Input::CREATE_SESSION &&
        on.evaluated && on.input.type() == Input::SEND_COMMAND &&
        on.input.command().type() == SessionCommand::TURN_ON_IME &&
        session && session != previousSession, "same engine, fresh distinct Session for this arm");
  const size_t start = wire.calls.size();
  const int beforeKeys = wire.editor_calls;
  NSString* prefix = PassivePrefix();
  for (NSUInteger i = 0; i < prefix.length; ++i) {
    Check(PassiveProbeIsNonactive(), "requires the inactive AppKit specimen before each key");
    const BOOL handled = Key(entry, host, kPassiveCodes[i], [prefix substringWithRange:NSMakeRange(i, 1)]);
    Check(PassiveProbeIsNonactive(), "requires the inactive AppKit specimen after each key");
    Check(wire.editor_calls == beforeKeys + static_cast<int>(i) + 1 &&
          wire.calls.size() == start + i + 1, "one real prepared reply attempt per key");
    const auto& call = wire.calls.back();
    const bool last = i + 1 == prefix.length;
    const bool accepted = !last || displayOnly;
    const bool received = wire.latest == SingleDelivery::kReply;
    const bool untouched = wire.latest == SingleDelivery::kUnknown && !wire.invalid_exposed;
    Check(handled && call.input.id() == session && session && call.input.type() == Input::SEND_KEY &&
          call.input.key().key_code() == [prefix characterAtIndex:i] &&
          call.evaluated && !call.evaluation_result && call.engine_candidate_rows == (last ? 3 : 0) &&
          (accepted ? received : untouched) &&
          host.markAttempts == static_cast<int>(i) + accepted && !host.insertAttempts &&
          drawing.draws == (last && displayOnly ? 1 : 0),
          "only the opt-in may paint the genuine passive list after an ordinary mark");
    Log(@{@"phase":@"prepared_passive", @"display_only":@(displayOnly), @"ordinal":@(i + 1),
          @"published":@(received), @"unknown_empty":@(untouched), @"engine_rows":@(call.engine_candidate_rows),
          @"marks":@(host.markAttempts), @"inserts":@(host.insertAttempts), @"draws":@(drawing.draws)});
  }
  if (displayOnly) {
    const bool bare = drawing.drawnBareSuggestion;
    Check(bare, "the drawn packet contains only ordinary display data");
    const auto ticket = drawing.drawnTicket;
    const auto dismissed = drawing.dismissals;
    const auto sends = wire.editor_calls;
    const auto wireCount = wire.calls.size();
    const auto reads = host.fieldGetterAttempts;
    const auto marks = host.markAttempts;
    const auto revision = host.trialRevision;
    const auto tap = [drawing captureClick:0];
    const bool matched = tap && [drawing isCurrentFirstDrawnRow:*tap];
    Check(matched, "the real view delivered exactly the first painted row and current ticket");
    mozc::mac_candidate::SelectIsolatedCandidate(entry, tap->candidate, tap->ticket, host);
    const bool blocked = wire.editor_calls == sends && wire.calls.size() == wireCount &&
        host.fieldGetterAttempts == reads && host.markAttempts == marks && !host.insertAttempts &&
        host.trialRevision == revision && drawing.draws == 1 &&
        drawing.drawnTicket == ticket && drawing.dismissals == dismissed;
    Log(@{@"phase":@"current_click", @"current_drawn_row_and_ticket":@(matched), @"bare_suggestion":@(bare),
          @"blocked_before_read_send_or_edit":@(blocked),
          @"port_sends":@(wire.editor_calls - sends), @"transport":@(wire.calls.size() - wireCount),
          @"reads":@(host.fieldGetterAttempts - reads), @"marks":@(host.markAttempts - marks),
          @"inserts":@(host.insertAttempts)});
    Check(blocked, "display never grants a candidate action, even for the current ticket");
  }
  [entry deactivateServer:host];
  return session;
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
void CandidateAcrossControllers(OneEvaluation& transport, bool sessionSource) {
  const unsigned short kyou[] = {kVK_ANSI_K, kVK_ANSI_Y, kVK_ANSI_O, kVK_ANSI_U};
  const unsigned short arigatou[] = {kVK_ANSI_A, kVK_ANSI_R, kVK_ANSI_I, kVK_ANSI_G,
                                    kVK_ANSI_A, kVK_ANSI_T, kVK_ANSI_O, kVK_ANSI_U};
  NSString* input = sessionSource ? @"arigatou" : @"kyou";
  NSString* reading = sessionSource ? @"ありがとう" : @"きょう";
  const auto* codes = sessionSource ? arigatou : kyou;
  const NSRange readingRange = NSMakeRange(1, reading.length);
  NSString* before = [NSString stringWithFormat:@"前%@後", reading];
  TQProbeText* a = [TQProbeText new];
  TQProbeText* b = [TQProbeText new];
  [a seedAroundCaret];
  [b seedAroundCaret];
  TQTrialLifecycle* shared = [TQTrialLifecycle new];
  TQSDKInputProbe* first = Entry(transport, a, shared);
  TQSDKInputProbe* second = Entry(transport, b, shared, false);
  [first prepareCandidateView];
  [second prepareCandidateView];
  struct DisplayClick { Tap tap; TQTrialRow* row; };
  auto show = [&](TQSDKInputProbe* port, TQProbeText* host) -> DisplayClick {
    const auto start = transport.requests.size();
    for (NSUInteger i = 0; i < input.length; ++i) {
      NSString* stroke = [input substringWithRange:NSMakeRange(i, 1)];
      Check(Key(port, host, codes[i], stroke), "real physical key accepted by the SDK entry");
    }
    Check(transport.requests.size() == start + input.length, "each physical key reaches the OSS Session once");
    NSMutableArray* words = [NSMutableArray array];
    int row = -1;
    for (NSUInteger i = 0; i < port.painted.rows.count; ++i) {
      TQTrialRow* candidate = port.painted.rows[i];
      [words addObject:candidate.text];
      if (row < 0 && (sessionSource ? i == 1 : [candidate.text isEqualToString:@"今日"])) {
        row = static_cast<int>(i);
      }
    }
    Log(@{@"phase":@"actual_list", @"fixture":input, @"shown":@(port.drawnTicket > 0), @"rows":words,
          @"draws":@(port.draws), @"body":host.body, @"mark":Range(host.markedRange),
          @"index":@(row), @"typed":@(transport.requests.size()-start)});
    Check(port.painted.suggestion && !port.painted.focused && row >= 0 &&
          [host.body isEqualToString:before] && NSEqualRanges(host.markedRange, readingRange),
          "real passive window contains the predetermined row for its marked reading");
    const auto tapped = [port captureClick:row];
    TQTrialRow* shown = port.painted.rows[row];
    Check(tapped && tapped->ticket == port.drawnTicket && tapped->candidate == shown.id,
          "candidate view actually emits the displayed row");
    return {*tapped, shown};
  };

  const DisplayClick aClick = show(first, a);
  const Tap old = aClick.tap;
  const auto a_session = transport.requests.back().session;
  [second activateServer:b];
  [first deactivateServer:a];
  const DisplayClick bClick = show(second, b);
  const Tap fresh = bClick.tap;
  NSString* chosen = [bClick.row.text copy];
  Check(chosen.length && [chosen isEqualToString:aClick.row.text] &&
        (!sessionSource || ![chosen isEqualToString:second.painted.rows[0].text]),
        "same actual row text in both outputs; original Session row is distinct from first");
  NSString* after = [NSString stringWithFormat:@"前%@後", chosen];
  const NSRange cursor = NSMakeRange(1 + chosen.length, 0);
  const auto b_session = transport.requests.back().session;
  const auto drawn = second.draws;
  [second redraw:b];
  Log(@{@"phase":@"redraw", @"old_ticket":@(old.ticket), @"current_ticket":@(fresh.ticket),
        @"redrawn_ticket":@(second.drawnTicket), @"old_row":@(old.candidate), @"current_row":@(fresh.candidate),
        @"chosen":chosen, @"draws":@(second.draws-drawn), @"a_session":String(std::to_string(a_session)),
        @"b_session":String(std::to_string(b_session))});
  Check(a_session && b_session && a_session != b_session && old.candidate == fresh.candidate &&
        old.ticket != fresh.ticket && second.drawnTicket == fresh.ticket && second.draws == drawn+1,
        "same row, different owner, current bitmap redraw keeps its display ticket");
  const auto sent = transport.requests.size();
  const auto paints = second.draws;
  const auto hides = second.dismissals;
  const auto reads = b.probes;
  const auto writesA = first.appKitAttempts;
  const auto writesB = second.appKitAttempts;
  const NSRange aMark = a.markedRange, bMark = b.markedRange;
  const NSRange aCaret = a.selectedRange, bCaret = b.selectedRange;
  [second deliverTap:old to:b];  // Force the old notification to the current port.
  Log(@{@"phase":@"stale", @"a":a.body, @"b":b.body, @"a_mark":Range(a.markedRange), @"b_mark":Range(b.markedRange),
        @"a_caret":Range(a.selectedRange), @"b_caret":Range(b.selectedRange),
        @"a_writes":@(first.appKitAttempts-writesA), @"b_writes":@(second.appKitAttempts-writesB),
        @"draws":@(second.draws-paints), @"hides":@(second.dismissals-hides),
        @"reads":@(b.probes-reads), @"sends":@(transport.requests.size()-sent)});
  Check([a.body isEqualToString:before] && [b.body isEqualToString:before] &&
        NSEqualRanges(aMark, a.markedRange) && NSEqualRanges(bMark, b.markedRange) &&
        NSEqualRanges(aCaret, a.selectedRange) && NSEqualRanges(bCaret, b.selectedRange) &&
        first.appKitAttempts == writesA && second.appKitAttempts == writesB &&
        second.draws == paints && second.dismissals == hides && b.probes == reads &&
        transport.requests.size() == sent, "old A ticket has no effect anywhere");

  [second deliverTap:fresh to:b];
  const auto& command = transport.last_command;
  const auto& reply = transport.last_command_output;
  const auto& last = transport.requests.back();
  Log(@{@"phase":@"fresh", @"a":a.body, @"b":b.body, @"mark_length":@(b.markedRange.length),
        @"caret":Range(b.selectedRange), @"insert_range":Range(b.insertedAt),
        @"a_writes":@(first.appKitAttempts-writesA), @"b_writes":@(second.appKitAttempts-writesB),
        @"inserts":@(b.insertAttempts), @"sends":@(transport.requests.size()-sent),
        @"hides":@(second.dismissals-hides), @"submit":@(command.type() == SessionCommand::SUBMIT_CANDIDATE),
        @"result":String(reply.result().value()), @"same_session":@(last.session == b_session),
        @"row":@(command.id()), @"wire_ticket":@(command.has_mac_input_session_id())});
  Check(transport.requests.size() == sent+1 && !last.key && last.session == b_session &&
        command.type() == SessionCommand::SUBMIT_CANDIDATE && command.id() == fresh.candidate &&
        command.text() == chosen.UTF8String && !command.has_mac_input_session_id() && reply.consumed() &&
        reply.result().value() == chosen.UTF8String && b.insertAttempts == 1 && b.markedRange.length == 0 &&
        first.appKitAttempts == writesA && second.appKitAttempts == writesB+1 &&
        [b.body isEqualToString:after] && NSEqualRanges(b.selectedRange, cursor) &&
        second.dismissals == hides+1, "one current real Session submission with one confirmed insertion");
  [second deliverTap:fresh to:b];
  Log(@{@"phase":@"repeat", @"sends":@(transport.requests.size()-sent),
        @"inserts":@(b.insertAttempts), @"draws":@(second.draws-paints), @"hides":@(second.dismissals-hides)});
  Check(transport.requests.size() == sent+1 && b.insertAttempts == 1 &&
        second.draws == paints && second.dismissals == hides+1, "issued click cannot be replayed");
  [second deactivateServer:b];
}

void SingleEditCase(SingleWire& wire, SingleWire::Fault fault, NSString* name) {
  const size_t start = wire.calls.size();
  const int portStart = wire.editor_calls;
  const int channelStart = wire.channels;
  const bool good = fault == SingleWire::Fault::kNone;
  const bool before = fault == SingleWire::Fault::kBefore;
  uint64_t identifier = 0;
  size_t after = 0;
  @autoreleasepool {
    TQProbeText* field = [TQProbeText new];
    TQSDKInputProbe* entry = SDKEntry(field);
    [entry usePreparedWire:&wire];
    [entry activateServer:field];
    Check(wire.setup == SingleDelivery::kReply && wire.calls.size() == start+2 &&
          wire.editor_calls == portStart &&
          wire.calls[start].input.type() == Input::CREATE_SESSION && wire.calls[start].evaluated &&
          wire.calls[start+1].input.type() == Input::SEND_COMMAND &&
          wire.calls[start+1].input.command().type() == SessionCommand::TURN_ON_IME &&
          wire.calls[start+1].input.command().composition_mode() == mozc::commands::HIRAGANA &&
          wire.calls[start+1].evaluated && wire.calls[start+1].input.id() != 0,
          "opening alone sends CREATE/explicit mode ACK, not an editing key or SET_REQUEST");
    identifier = wire.calls[start+1].input.id();
    Check(Key(entry, field, kVK_ANSI_A, @"a") && wire.latest == SingleDelivery::kReply &&
          wire.calls.size() == start+3 && wire.calls.back().input.type() == Input::SEND_KEY &&
          wire.calls.back().input.id() == identifier && wire.calls.back().input.key().key_code() == 'a' &&
          [field.body isEqualToString:@"あ"] && field.markAttempts == 1,
          "ordinary mark with one serialized a, matching prepared ID");
    const size_t entered = wire.calls.size();
    const int attempts = wire.editor_calls;
    const int channels = wire.channels;
    const UInt64 viewWrites = entry.appKitAttempts;
    const auto mark = field.markedRange;
    wire.fault = fault;
    const BOOL handled = Key(entry, field, kVK_Return, @"\r");
    wire.fault = SingleWire::Fault::kNone;
    const auto delivery = wire.latest;
    after = wire.calls.size();
    const size_t calls = after-entered;
    const bool evaluated = calls == 1 && wire.calls.back().evaluated;
    const bool result = calls == 1 && wire.calls.back().evaluation_result;
    const BOOL accepted = delivery == SingleDelivery::kReply;
    const BOOL notSent = delivery == SingleDelivery::kNotSent;
    const BOOL unknown = delivery == SingleDelivery::kUnknown;
    Log(@{@"case":name, @"prepared":@(identifier), @"control_calls":@(entered-start-1),
          @"call_count":@(calls), @"editor_attempts":@(wire.editor_calls-attempts),
          @"connected_checks":@(wire.channels-channels), @"evaluated":@(evaluated),
          @"actual_engine_result":@(result), @"accepted":@(accepted), @"not_sent":@(notSent),
          @"unknown":@(unknown), @"handled":@(handled), @"writes":@(entry.appKitAttempts-viewWrites),
          @"inserts":@(field.insertAttempts), @"mark_length":@(field.markedRange.length), @"text":field.body,
          @"raw_enter":@(calls == 1 && wire.calls.back().input.key().special_key() == KeyEvent::ENTER),
          @"raw_id_same":@(calls == 1 && wire.calls.back().input.id() == identifier),
          @"published_invalid":@(wire.invalid_exposed)});
    Check(handled && wire.editor_calls == attempts+1 && wire.channels == channels+1 &&
          calls == (before ? 0 : 1) && !wire.invalid_exposed,
          "exactly one editor attempt with at most one transport invocation");
    if (!before) {
      Check(evaluated && result && wire.calls.back().input.type() == Input::SEND_KEY &&
            wire.calls.back().input.key().special_key() == KeyEvent::ENTER &&
            wire.calls.back().input.id() == identifier, "one real Session evaluation of the original Return");
    }
    if (good) {
      Check(accepted && [field.body isEqualToString:@"あ"] && field.insertAttempts == 1 &&
            field.markedRange.length == 0 && entry.appKitAttempts == viewWrites+1,
            "valid wire response is still confirmed by Swift on the SDK host");
    } else {
      Check(notSent == before && unknown == !before && !accepted &&
            [field.body isEqualToString:@"あ"] && field.insertAttempts == 0 &&
            NSEqualRanges(field.markedRange, mark) && entry.appKitAttempts == viewWrites,
            "failed receipt never authorizes a write or delivery fallback");
      const BOOL repeated = Key(entry, field, kVK_Return, @"\r");
      Check(!repeated && wire.calls.size() == after && wire.editor_calls == attempts+1 &&
            entry.appKitAttempts == viewWrites, "invalidated edit does not re-send Return");
      Log(@{@"repeat":name, @"handled":@(repeated), @"raw":@(wire.calls.size()-after),
            @"extra_editor_attempts":@(wire.editor_calls-attempts-1), @"extra_writes":@(entry.appKitAttempts-viewWrites)});
    }
    [entry deactivateServer:field];
  }
  const auto closing = wire.calls.size()-after;
  Check(closing == (good ? 1 : 0) && wire.starts == 0 && wire.forced_stops == 0 &&
        wire.channels-channelStart == static_cast<int>(1+wire.calls.size()-start+(before ? 1 : 0)),
        "one admission observation, then each bounded exchange; failed handles send no cleanup or restart");
  if (good) {
    Check(wire.calls.back().input.type() == Input::DELETE_SESSION &&
          wire.calls.back().input.id() == identifier, "explicit healthy close exactly once");
  }
  Log(@{@"closed":name, @"control_after":@(closing), @"started":@(wire.starts),
        @"forced_stops":@(wire.forced_stops)});
}

void CheckSingleWire(SingleWire& wire) {
  SingleEditCase(wire, SingleWire::Fault::kNone, @"normal");
  SingleEditCase(wire, SingleWire::Fault::kBefore, @"before");
  SingleEditCase(wire, SingleWire::Fault::kLost, @"lost");
  SingleEditCase(wire, SingleWire::Fault::kWrongId, @"wrong_id");
  SingleEditCase(wire, SingleWire::Fault::kMissingConsumed, @"missing_consumed");
  SingleEditCase(wire, SingleWire::Fault::kUnsupported, @"unsupported");
  SingleEditCase(wire, SingleWire::Fault::kUnknownEnum, @"unknown_enum");
  SingleEditCase(wire, SingleWire::Fault::kMalformed, @"malformed");
  Check(wire.legacy_factory == 0, "prepared requests never invoke the default IPC factory");
}

void RejectOpening(SingleWire& wire, SingleWire::Fault fault, bool product, NSString* name) {
  const auto start = wire.calls.size();
  const int admissions = wire.admitted_fixture;
  const int attempts = wire.openings;
  wire.fault = fault;
  @autoreleasepool {
    TQProbeText* field = [TQProbeText new];
    TQSwiftInputController* entry = mozc::mac_candidate::MakeIsolatedController(
        field, wire.MakeEndpoint(product), [TQNoEditorCandidateDrawing new]);
    Check(entry && entry.class == TQSwiftInputController.class, "shared SDK entry and local endpoint");
    [entry activateServer:field];
    const BOOL handled = Key(entry, field, kVK_ANSI_A, @"a");
    Check(wire.openings == attempts+2 && wire.admitted_fixture == admissions+(product ? 2 : 0) &&
          wire.setup == SingleDelivery::kNotSent && wire.calls.size() == start &&
          !field.markAttempts && !field.insertAttempts && field.body.length == 0 &&
          wire.legacy_factory == 0 && wire.starts == 0,
          "no edit or control send without admission, including fixture evidence at the product gate");
    Log(@{@"phase":@"opening_rejected", @"case":name, @"input_reached_sdk":@YES,
          @"opens":@(wire.openings-attempts), @"fixture_admissions":@(wire.admitted_fixture-admissions),
          @"product_path":@(product), @"transport":@(wire.calls.size()-start),
          @"writes":@(field.markAttempts+field.insertAttempts), @"handled":@(handled),
          @"legacy_factory":@(wire.legacy_factory), @"starts":@(wire.starts)});
    [entry deactivateServer:field];
  }
  wire.fault = SingleWire::Fault::kNone;
}

void BoundKeyCase(SingleWire& wire, SingleWire::Fault fault, NSString* name) {
  const bool normal = fault == SingleWire::Fault::kNone;
  const bool before = fault == SingleWire::Fault::kOtherGeneration;
  const auto begin = wire.calls.size();
  size_t after = 0;
  @autoreleasepool {
    TQProbeText* field = [TQProbeText new];
    TQSwiftInputController* entry = mozc::mac_candidate::MakeIsolatedController(
        field, wire.MakeEndpoint(), [TQNoEditorCandidateDrawing new]);
    Check(entry && entry.class == TQSwiftInputController.class, "shared SDK entry and local endpoint");
    [entry activateServer:field];
    Check(wire.setup == SingleDelivery::kReply && wire.calls.size() == begin+2 &&
          wire.calls[begin].input.type() == Input::CREATE_SESSION && wire.calls[begin].evaluated &&
          wire.calls[begin+1].input.type() == Input::SEND_COMMAND && wire.calls[begin+1].evaluated &&
          wire.calls[begin+1].input.command().type() == SessionCommand::TURN_ON_IME,
          "one prepared session only after the fixed peer is admitted");
    const auto session = wire.calls[begin+1].input.id();
    Check(session && Key(entry, field, kVK_ANSI_A, @"a") && wire.calls.size() == begin+3 &&
          wire.calls.back().input.id() == session && wire.calls.back().input.type() == Input::SEND_KEY &&
          wire.calls.back().input.key().key_code() == 'a' && wire.calls.back().evaluated &&
          wire.latest == SingleDelivery::kReply && field.markAttempts == 1 && field.insertAttempts == 0 &&
          [field.body isEqualToString:@"あ"], "ordinary type exercised the shared write port");
    const auto attempts = wire.editor_calls;
    wire.fault = fault;
    const BOOL handled = Key(entry, field, kVK_Return, @"\r");
    wire.fault = SingleWire::Fault::kNone;
    const auto receipt = wire.latest;
    after = wire.calls.size();
    const size_t sends = after-begin-3;
    const bool wireResult = sends == 1 && wire.calls.back().evaluated && wire.calls.back().evaluation_result;
    const bool sessionMatches = sends == 1 && wire.calls.back().input.id() == session &&
        wire.calls.back().input.key().special_key() == KeyEvent::ENTER;
    Check(handled && wire.editor_calls == attempts+1 && sends == (before ? 0 : 1) &&
          wireResult == !before && sessionMatches == !before &&
          receipt == (normal ? SingleDelivery::kReply : (before ? SingleDelivery::kNotSent : SingleDelivery::kUnknown)) &&
          field.insertAttempts == (normal ? 1 : 0) && field.markAttempts == 1 &&
          field.markedRange.length == (normal ? 0 : 1) && [field.body isEqualToString:@"あ"] &&
          !wire.invalid_exposed && wire.legacy_factory == 0 && wire.starts == 0,
          "fixed peer before-send and reply validation never publishes rejected text");
    Log(@{@"phase":@"edit", @"case":name, @"session":@(session), @"handled":@(handled),
          @"control_open":@2, @"transport":@(sends), @"engine_result":@(wireResult),
          @"same_wire_session":@(sessionMatches), @"not_sent":@(receipt == SingleDelivery::kNotSent),
          @"unknown":@(receipt == SingleDelivery::kUnknown), @"published":@(receipt == SingleDelivery::kReply),
          @"inserts":@(field.insertAttempts), @"marks":@(field.markAttempts), @"mark_length":@(field.markedRange.length),
          @"legacy_factory":@(wire.legacy_factory), @"starts":@(wire.starts)});
    if (!normal) {
      const BOOL repeat = Key(entry, field, kVK_Return, @"\r");
      Check(!repeat && wire.editor_calls == attempts+1 && wire.calls.size() == after &&
            field.markAttempts == 1 && field.insertAttempts == 0, "do not retry or write after the edit retired");
      Log(@{@"phase":@"repeat", @"case":name, @"handled":@(repeat), @"transport":@(wire.calls.size()-after),
            @"inserts":@(field.insertAttempts)});
    }
    [entry deactivateServer:field];
  }
  const auto controls = wire.calls.size()-after;
  Check(controls == (normal ? 1 : 0) &&
        (!normal || wire.calls.back().input.type() == Input::DELETE_SESSION),
        "retired peer sends no cleanup; healthy control close remains separate");
  Log(@{@"phase":@"close", @"case":name, @"delete_controls":@(controls),
        @"starts":@(wire.starts), @"legacy_factory":@(wire.legacy_factory)});
}

// Both prepared-wire probes exercise the existing narrow plain-key contract,
// not a live, suggestion or learning path. Only their disposable profiles
// receive this configuration.
mozc::config::Config PlainPreparedFixtureConfig() {
  auto config = mozc::config::ConfigHandler::GetCopiedConfig();
  config.set_session_keymap(mozc::config::Config::MACOS);
  config.set_incognito_mode(true);
  config.set_use_dictionary_suggest(false);
  config.set_use_history_suggest(false);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(false);
  return config;
}

#if defined(TITIQ_VERIFY_INSTANCE)
// Separate healthy Prepared Session, same already-configured wire and existing
// command. The baseline authorization-invalidation arm must pass first.
int ProbeDeactivationInsideProtection(SingleWire& wire) {
  uint64_t session = 0;
  std::optional<size_t> closeFrom;
  mozc::mac_candidate::LocalPortProbeState trace;
  auto exercise = [&]() -> int {
    const size_t start = wire.calls.size();
    const int opens = wire.openings, editorCalls = wire.editor_calls;
    TQRetiringGetterProbe* field = [TQRetiringGetterProbe new];
    __weak id<TQTrialPort> port = nil;
    __attribute__((objc_precise_lifetime)) TQSwiftInputController* entry =
        mozc::mac_candidate::MakeLocalPortProbeController(
            field, wire.MakeEndpoint(), [TQNoEditorCandidateDrawing new], &trace, &port,
            ^NSUInteger(id host) { return ((TQProbeText*)host).fieldGetterAttempts; });
    if (entry.class != TQSwiftInputController.class || !port) return 2;
    if (!PassiveProbeIsNonactive()) return 4;
    struct AtRetirement {
      bool entered;
      NSUInteger getters, revisions, denied;
      int probes, marks, inserts, calls;
      size_t requests;
    } snapshot{};
    auto end = [&](int code) -> int {
      closeFrom = wire.calls.size();
      if (!snapshot.entered) [entry deactivateServer:field];
      return PassiveProbeIsNonactive() ? code : 4;
    };
    [entry activateServer:field];
    if (!PassiveProbeIsNonactive()) return end(4);
    if (wire.openings != opens + 1 || wire.setup != SingleDelivery::kReply ||
        wire.calls.size() != start + 2 || wire.calls[start].input.type() != Input::CREATE_SESSION ||
        !wire.calls[start].evaluated || wire.calls[start + 1].input.type() != Input::SEND_COMMAND ||
        !wire.calls[start + 1].evaluated ||
        wire.calls[start + 1].input.command().type() != SessionCommand::TURN_ON_IME) return end(2);
    session = wire.calls[start + 1].input.id();
    const BOOL letter = Key(entry, field, kVK_ANSI_A, @"a");
    if (!PassiveProbeIsNonactive()) return end(4);
    const size_t before = wire.calls.size();
    TQTrialEdit* markedEdit = trace.capturedEdit;
    TQTrialQuery* markedQuery = trace.capturedQuery;
    if (!session || !letter || !markedEdit || markedEdit.isCommit || !markedQuery ||
        wire.editor_calls != editorCalls + 1 || before != start + 3 ||
        wire.latest != SingleDelivery::kReply || !wire.calls.back().evaluated ||
        wire.calls.back().input.type() != Input::SEND_KEY || wire.calls.back().input.id() != session ||
        wire.calls.back().input.key().key_code() != 'a' || field.trialProtected || field.admissionCurrent ||
        field.markAttempts != 1 || field.insertAttempts || field.deniedMutations ||
        ![field.body isEqualToString:@"あ"] || !NSEqualRanges(field.markedRange, NSMakeRange(0, 1)) ||
        !NSEqualRanges(field.selectedRange, NSMakeRange(1, 0))) return end(2);
    auto* retirement = &snapshot;
    const uint64_t keySession = session;
    __weak TQRetiringGetterProbe* weakField = field;
    __weak TQSwiftInputController* weakEntry = entry;
    auto* actualWire = &wire;
    auto* actualTrace = &trace;
    field.admissionCurrent = ^BOOL {
      // The existing tap disarms only on entry to the real commit offer.
      // Require this actual Enter reply, not an earlier protection sample.
      if (retirement->entered || actualTrace->armCommit || actualTrace->authorizationCalls ||
          actualWire->editor_calls != editorCalls + 2 || actualWire->calls.size() != before + 1 ||
          actualWire->latest != SingleDelivery::kReply) return YES;
      const auto& call = actualWire->calls[before];
      TQRetiringGetterProbe* host = weakField;
      TQSwiftInputController* owner = weakEntry;
      if (!host || !owner || host.trialProtected || call.input.type() != Input::SEND_KEY ||
          call.input.id() != keySession || call.input.key().special_key() != KeyEvent::ENTER ||
          !call.evaluated || !call.evaluation_result) return YES;
      retirement->entered = true;  // Do not recursively reenter from the nested deactivation.
      [owner deactivateServer:host];
      *retirement = {true, host.fieldGetterAttempts, host.revisionGetterAttempts, host.deniedMutations,
                  host.probes, host.markAttempts, host.insertAttempts, actualWire->editor_calls,
                  actualWire->calls.size()};
      return YES;  // TQProbeText.titiqProtected returns its existing NO.
    };
    trace.armCommit = YES;
    BOOL handled;
    @try {
      handled = Key(entry, field, kVK_Return, @"\r");
    } @finally {
      field.admissionCurrent = nil;
    }
    if (!PassiveProbeIsNonactive()) return end(4);
    // Take these differences before this test makes any further host reads.
    const bool entered = snapshot.entered;
    const auto extraGetters = entered ? field.fieldGetterAttempts - snapshot.getters : 0;
    const auto extraRevisions = entered ? field.revisionGetterAttempts - snapshot.revisions : 0;
    const auto extraReads = entered ? field.probes - snapshot.probes : 0;
    const bool noWrite = field.markAttempts == 1 && !field.insertAttempts && !field.deniedMutations &&
        (!entered || (field.markAttempts == snapshot.marks && field.insertAttempts == snapshot.inserts &&
                      field.deniedMutations == snapshot.denied));
    const bool noExtraWire = entered && wire.calls.size() == snapshot.requests &&
        wire.editor_calls == snapshot.calls && snapshot.requests == before + 1 &&
        snapshot.calls == editorCalls + 2 && wire.openings == opens + 1;
    const bool noLaterOffer = trace.capturedEdit == markedEdit && trace.capturedQuery == markedQuery;
    const bool markStillOwned = [field.body isEqualToString:@"あ"] &&
        NSEqualRanges(field.markedRange, NSMakeRange(0, 1)) && NSEqualRanges(field.selectedRange, NSMakeRange(1, 0));
    Log(@{@"phase":@"deactivation_inside_protection", @"actual_same_session_return_then_deactivate":@(entered),
          @"extra_getters":@(extraGetters), @"extra_revision_getters":@(extraRevisions),
          @"extra_content_or_length_reads":@(extraReads), @"swift_block_calls":@(trace.authorizationCalls),
          @"not_offered":@(trace.armedOfferResult == TQTrialWriteNotOffered),
          @"no_later_offer":@(noLaterOffer), @"no_extra_wire":@(noExtraWire),
          @"no_setter":@(noWrite), @"same_mark_and_caret":@(markStillOwned), @"handled":@(handled)});
    if (!entered) return end(2);
    return end(handled && !extraGetters && !extraRevisions && !extraReads && !trace.authorizationCalls &&
        !trace.invalidated && trace.armedOfferResult == TQTrialWriteNotOffered && noLaterOffer &&
        noExtraWire && noWrite && markStillOwned && !wire.invalid_exposed && !wire.legacy_factory && !wire.starts ? 0 : 1);
  };
  int result;
  @autoreleasepool { result = exercise(); }
  if (!PassiveProbeIsNonactive()) return 4;
  if (closeFrom) {
    const bool deleted = session && wire.calls.size() == *closeFrom + 1 && wire.calls.back().evaluated &&
        wire.calls.back().input.type() == Input::DELETE_SESSION && wire.calls.back().input.id() == session;
    Log(@{@"phase":@"getter_retirement_cleanup", @"same_session_delete_evaluated":@(deleted),
          @"wire_calls_after_edit_window":@(wire.calls.size() - *closeFrom)});
    if (!result && !deleted) return 2;
  }
  return result;
}

// One local bridge regression, with the same Prepared Session and in-memory
// host as the other manual SDK probes. Zero-edit receipts contain no text.
int CheckLocalActivePort() {
  auto outcome = [](int code, NSString* reason) {
    Log(@{@"phase":@"local_port_end", @"status":code == 0 ? @"PASS_OFFSCREEN_ONLY" :
          code == 1 ? @"FAIL_OFFSCREEN" : code == 4 ? @"SAFETY_STOP" : @"HOLD_OFFSCREEN",
          @"reason":reason, @"native_ime_verified":@NO});
    return code;
  };
  const char* profile = std::getenv("TITIQ_TRIAL_PROFILE");
  if (!profile || !std::string_view(profile).starts_with("/private/tmp/titiq-swift-entry-trial.") ||
      !mozc::mac_trial::InspectUnixProfileRoot(profile).Usable()) return outcome(2, @"owned_profile_unverified");
  if (!ProbeOwnApplicationPolicy().Confirmed() || !PassiveProbeIsNonactive()) {
    return outcome(4, @"nonactivation_unverified");
  }
  mozc::SystemUtil::SetUserProfileDirectory(profile);
  if (!mozc::config::ConfigHandler::SetConfig(PlainPreparedFixtureConfig())) {
    return outcome(2, @"plain_fixture_config_unverified");
  }
  const auto config = mozc::config::ConfigHandler::GetCopiedConfig();
  if (config.session_keymap() != mozc::config::Config::MACOS || !config.incognito_mode() ||
      config.use_dictionary_suggest() || config.use_history_suggest() ||
      config.use_live_conversion() || config.use_zenz_live_correction()) {
    return outcome(2, @"plain_fixture_config_unverified");
  }
  auto engine = mozc::Engine::CreateEngine(std::make_unique<const mozc::oss::OssDataManager>());
  if (!engine.ok()) return outcome(2, @"engine_unavailable");
  SingleWire wire(std::move(engine).value());
  uint64_t session = 0;
  std::optional<size_t> closeFrom;
  struct Result { int code; NSString* reason; };
  mozc::mac_candidate::LocalPortProbeState trace;
  auto exercise = [&]() -> Result {
    TQProbeText* a = [TQProbeText new];
    TQProbeText* b = [TQProbeText new];
    TQProbeText* n = [TQProbeText new];
    __weak id<TQTrialPort> unboundPort = nil;
    __weak id<TQTrialPort> activePort = nil;
    __attribute__((objc_precise_lifetime)) TQSwiftInputController* unbound =
        mozc::mac_candidate::MakeLocalPortProbeController(
            n, nullptr, nil, nullptr, &unboundPort, nil);
    __attribute__((objc_precise_lifetime)) TQSwiftInputController* entry =
        mozc::mac_candidate::MakeLocalPortProbeController(
            a, wire.MakeEndpoint(), [TQNoEditorCandidateDrawing new], &trace, &activePort,
            ^NSUInteger(id host) { return ((TQProbeText*)host).fieldGetterAttempts; });
    if (unbound.class != TQSwiftInputController.class || entry.class != TQSwiftInputController.class ||
        !unboundPort || !activePort) {
      return {2, @"controller_unverified"};
    }
    if (!PassiveProbeIsNonactive()) return {4, @"nonactivation_before_activate"};
    [unbound activateServer:n];  // Same local client, but truly nil outer endpoint.
    [entry activateServer:a];
    auto end = [&](int code, NSString* reason) -> Result {
      closeFrom = wire.calls.size();
      if (!trace.invalidated) [entry deactivateServer:a];
      [unbound deactivateServer:n];
      return PassiveProbeIsNonactive() ? Result{code, reason} : Result{4, @"nonactivation_lost"};
    };
    if (wire.openings != 1 || wire.setup != SingleDelivery::kReply || wire.calls.size() != 2 ||
        wire.calls[0].input.type() != Input::CREATE_SESSION || !wire.calls[0].evaluated ||
        wire.calls[1].input.type() != Input::SEND_COMMAND || !wire.calls[1].evaluated ||
        wire.calls[1].input.command().type() != SessionCommand::TURN_ON_IME) {
      return end(2, @"prepared_setup_unverified");
    }
    session = wire.calls[1].input.id();
    if (!PassiveProbeIsNonactive()) return end(4, @"nonactivation_before_letter");
    const BOOL letter = Key(entry, a, kVK_ANSI_A, @"a");
    if (!PassiveProbeIsNonactive()) return end(4, @"nonactivation_after_letter");
    TQTrialEdit* edit = trace.capturedEdit;
    TQTrialQuery* query = trace.capturedQuery;
    const bool valid = session && letter && edit && query && !edit.isCommit &&
        wire.editor_calls == 1 && wire.calls.size() == 3 &&
        wire.latest == SingleDelivery::kReply && wire.calls.back().evaluated &&
        wire.calls.back().input.id() == session && wire.calls.back().input.type() == Input::SEND_KEY &&
        wire.calls.back().input.key().key_code() == 'a' && a.fieldGetterAttempts > 0 &&
        a.markAttempts == 1 && !a.insertAttempts && [a.body isEqualToString:@"あ"] &&
        NSEqualRanges(a.markedRange, NSMakeRange(0, 1)) && NSEqualRanges(a.selectedRange, NSMakeRange(1, 0));
    Log(@{@"phase":@"active_letter", @"genuine_edit_and_query":@(edit && query), @"proved":@(valid)});
    if (!valid) return end(2, @"active_letter_unverified");

    auto closed = [&](id<TQTrialPort> port, TQProbeText* client, NSString* arm) {
      const auto activeReads = a.fieldGetterAttempts;
      const auto reads = client.fieldGetterAttempts;
      const auto requests = wire.calls.size();
      const auto sends = wire.editor_calls;
      __block NSUInteger ticketChecks = 0, readBlocks = 0, writeBlocks = 0;
      BOOL (^denyRead)(TQTrialObserved*) = ^BOOL(__unused TQTrialObserved* fact) {
        ++readBlocks;
        return NO;
      };
      // These cases must stop on the existing local prerequisite without
      // relying on the denied liveness callback to pass.
      BOOL (^noTicket)(TQTrialHostPhase) = ^BOOL(__unused TQTrialHostPhase phase) {
        ++ticketChecks;
        return NO;
      };
      TQTrialObserved* fact = [port trialObserveHost:client query:query isCurrent:noTicket authorizeRead:denyRead];
      const auto result = [port trialOffer:edit host:client query:query isCurrent:noTicket authorizeRead:denyRead
          authorize:^BOOL(__unused TQTrialObserved* fact) { ++writeBlocks; return NO; }];
      const bool redacted = fact && !fact.host && fact.secure && !fact.marked && !fact.text &&
          !fact.caret && !fact.length && !fact.revision;
      const bool noWrite = !client.markAttempts && !client.insertAttempts && !client.deniedMutations &&
          a.markAttempts == 1 && !a.insertAttempts;
      const bool noWire = requests == wire.calls.size() && sends == wire.editor_calls;
      Log(@{@"phase":arm, @"unavailable_observation":@(redacted), @"not_offered":@(result == TQTrialWriteNotOffered),
            @"supplied_getters":@(client.fieldGetterAttempts - reads),
            @"active_getters":@(a.fieldGetterAttempts - activeReads), @"read_blocks":@(readBlocks),
            @"write_blocks":@(writeBlocks), @"ticket_checks":@(ticketChecks),
            @"no_setter":@(noWrite), @"no_wire":@(noWire)});
      return redacted && result == TQTrialWriteNotOffered && !ticketChecks && !readBlocks &&
          !writeBlocks && noWrite && noWire && client.fieldGetterAttempts == reads &&
          a.fieldGetterAttempts == activeReads;
    };
    const bool nilClosed = closed(unboundPort, n, @"nil_endpoint");
    if (!PassiveProbeIsNonactive()) return end(4, @"nonactivation_after_nil");
    const bool wrongClosed = closed(activePort, b, @"wrong_host");
    if (!PassiveProbeIsNonactive()) return end(4, @"nonactivation_before_return");
    if (!nilClosed || !wrongClosed) return end(1, @"closed_port_observed_or_offered");

    const auto before = wire.calls.size();
    trace.armCommit = YES;
    const BOOL handled = Key(entry, a, kVK_Return, @"\r");
    if (!PassiveProbeIsNonactive()) return end(4, @"nonactivation_after_return");
    const auto afterGetters = a.fieldGetterAttempts;
    const bool noSetter = a.markAttempts == 1 && !a.insertAttempts && !a.deniedMutations;
    const bool oneReply = wire.editor_calls == 2 && wire.calls.size() == before + 1 &&
        wire.latest == SingleDelivery::kReply && wire.calls.back().input.type() == Input::SEND_KEY &&
        wire.calls.back().input.id() == session && wire.calls.back().input.key().special_key() == KeyEvent::ENTER &&
        wire.calls.back().evaluated && wire.calls.back().evaluation_result;
    const bool armReached = oneReply && trace.invalidated && trace.authorizationCalls == 1;
    const bool noPostReads = trace.invalidated && trace.gettersAtInvalidation == afterGetters &&
        !trace.readBlocksAfterInvalidation;
    Log(@{@"phase":@"deactivation_after_authorization", @"same_real_return_reply":@(oneReply),
          @"swift_block_calls":@(trace.authorizationCalls), @"deactivation_reached":@(trace.invalidated),
          @"no_postauth_getters_or_read_blocks":@(noPostReads), @"no_setter":@(noSetter),
          @"not_offered":@(trace.armedOfferResult == TQTrialWriteNotOffered), @"handled":@(handled)});
    if (trace.invalidated && (!noSetter || !noPostReads || wire.editor_calls > 2)) {
      return end(1, @"effect_after_deactivation");
    }
    if (!armReached) return end(2, @"authorization_boundary_unverified");
    if (!handled || trace.armedOfferResult != TQTrialWriteNotOffered ||
        wire.openings != 1 || wire.invalid_exposed || wire.legacy_factory || wire.starts) {
      return end(1, @"write_not_rejected_or_route_changed");
    }
    return end(0, @"closed_before_read_and_after_swift_approval");
  };
  Result result{2, @"fixture_unavailable"};
  @autoreleasepool { result = exercise(); }  // Drain the endpoint before its borrowed wire.
  if (!PassiveProbeIsNonactive()) return outcome(4, @"nonactivation_lost");
  if (closeFrom) {
    const bool deleted = session && wire.calls.size() == *closeFrom + 1 && wire.calls.back().evaluated &&
        wire.calls.back().input.type() == Input::DELETE_SESSION && wire.calls.back().input.id() == session;
    Log(@{@"phase":@"local_port_cleanup", @"same_session_delete_evaluated":@(deleted),
          @"wire_calls_after_edit_window":@(wire.calls.size() - *closeFrom)});
    if (!result.code && !deleted) return outcome(2, @"healthy_delete_unverified");
  }
  if (result.code) return outcome(result.code, result.reason);
  const int getter = ProbeDeactivationInsideProtection(wire);
  return outcome(getter, getter == 0 ? result.reason :
      getter == 1 ? @"effect_after_deactivation_in_protection" :
      getter == 4 ? @"nonactivation_lost" : @"protection_deactivation_or_cleanup_unverified");
}

// One off-screen SDK ingress contract using its own empty, isolated profile.
#endif

int ProtectDuringFinalRevision() {
  auto outcome = [](int code, NSString* reason) {
    Log(@{@"phase":@"final_revision_end", @"status":code == 0 ? @"PASS_OFFSCREEN_ONLY" :
          code == 1 ? @"FAIL_OFFSCREEN" : code == 4 ? @"SAFETY_STOP" : @"HOLD_OFFSCREEN",
          @"reason":reason, @"native_ime_verified":@NO, @"os_protection_verified":@NO});
    return code;
  };
  const char* profile = std::getenv("TITIQ_TRIAL_PROFILE");
  if (!profile || !std::string_view(profile).starts_with("/private/tmp/titiq-swift-entry-trial.") ||
      !mozc::mac_trial::InspectUnixProfileRoot(profile).Usable()) {
    return outcome(2, @"owned_empty_profile_missing");
  }
  if (!ProbeOwnApplicationPolicy().Confirmed() || !PassiveProbeIsNonactive()) {
    return outcome(4, @"nonactivation_unverified");
  }
  mozc::SystemUtil::SetUserProfileDirectory(profile);
  const auto expected = PlainPreparedFixtureConfig();
  if (!mozc::config::ConfigHandler::SetConfig(expected)) {
    return outcome(2, @"plain_fixture_config_unverified");
  }
  const auto actual = mozc::config::ConfigHandler::GetCopiedConfig();
  if (actual.session_keymap() != expected.session_keymap() ||
      actual.incognito_mode() != expected.incognito_mode() ||
      actual.use_dictionary_suggest() != expected.use_dictionary_suggest() ||
      actual.use_history_suggest() != expected.use_history_suggest() ||
      actual.use_live_conversion() != expected.use_live_conversion() ||
      actual.use_zenz_live_correction() != expected.use_zenz_live_correction()) {
    return outcome(2, @"plain_fixture_config_unverified");
  }
  auto engine = mozc::Engine::CreateEngine(std::make_unique<const mozc::oss::OssDataManager>());
  if (!engine.ok()) return outcome(2, @"local_engine_unavailable");
  SingleWire wire(std::move(engine).value());
  struct Verdict { int code; NSString* reason; };
  uint64_t session = 0;
  std::optional<size_t> cleanupBegin;
  bool expectDelete = false;
  auto probe = [&]() -> Verdict {
    TQFinalRevisionProtectionProbe* field = [TQFinalRevisionProtectionProbe new];
    TQSwiftInputController* entry = mozc::mac_candidate::MakeIsolatedController(
        field, wire.MakeEndpoint(), [TQNoEditorCandidateDrawing new]);
    if (!entry || entry.class != TQSwiftInputController.class) return {2, @"sdk_entry_unavailable"};
    if (!PassiveProbeIsNonactive()) return {4, @"nonactivation_before_activate"};
    [entry activateServer:field];
    auto finish = [&](int code, NSString* reason) -> Verdict {
      cleanupBegin = wire.calls.size();  // The test's editing interval is over.
      expectDelete = session && wire.setup == SingleDelivery::kReply &&
          (wire.editor_calls == 0 || wire.latest == SingleDelivery::kReply);
      [entry deactivateServer:field];
      return PassiveProbeIsNonactive() ? Verdict{code, reason} : Verdict{4, @"nonactivation_lost"};
    };
    if (wire.setup != SingleDelivery::kReply || wire.openings != 1 || wire.calls.size() != 2 ||
        wire.calls[0].input.type() != Input::CREATE_SESSION || !wire.calls[0].evaluated ||
        wire.calls[1].input.type() != Input::SEND_COMMAND || !wire.calls[1].evaluated ||
        wire.calls[1].input.command().type() != SessionCommand::TURN_ON_IME) {
      return finish(2, @"real_prepared_open_unverified");
    }
    session = wire.calls[1].input.id();
    if (!session) return finish(2, @"real_prepared_open_unverified");
    if (!PassiveProbeIsNonactive()) return finish(4, @"nonactivation_before_letter");
    const BOOL letter = Key(entry, field, kVK_ANSI_A, @"a");
    if (!PassiveProbeIsNonactive()) return finish(4, @"nonactivation_after_letter");
    if (!letter ||
        wire.editor_calls != 1 || wire.calls.size() != 3 || wire.latest != SingleDelivery::kReply ||
        wire.calls.back().input.type() != Input::SEND_KEY || wire.calls.back().input.id() != session ||
        wire.calls.back().input.key().key_code() != 'a' || !wire.calls.back().evaluated ||
        wire.calls.back().evaluation_result || field.trialProtected || field.admissionCurrent ||
        field.writeEntries != 1 || field.markAttempts != 1 || field.insertAttempts ||
        ![field.body isEqualToString:@"あ"] || !NSEqualRanges(field.markedRange, NSMakeRange(0, 1)) ||
        !NSEqualRanges(field.selectedRange, NSMakeRange(1, 0))) {
      const auto* request = wire.calls.size() > 2 ? &wire.calls[2] : nullptr;
      Log(@{@"phase":@"final_revision_letter_gate", @"handled":@(letter),
            @"opens":@(wire.openings), @"editor_attempts":@(wire.editor_calls),
            @"wire_calls_after_open":@(wire.calls.size() - 2),
            @"not_sent":@(wire.latest == SingleDelivery::kNotSent),
            @"unknown_delivery":@(wire.latest == SingleDelivery::kUnknown),
            @"reply":@(wire.latest == SingleDelivery::kReply),
            @"same_session_key":@(request && request->input.type() == Input::SEND_KEY &&
                request->input.id() == session && request->input.key().key_code() == 'a'),
            @"evaluated":@(request && request->evaluated),
            @"candidate_rows":request && request->evaluated ? (id)@(request->engine_candidate_rows) : NSNull.null,
            @"mark_writes":@(field.markAttempts), @"insert_writes":@(field.insertAttempts)});
      return finish(2, @"real_letter_mark_unverified");
    }
    const auto mark = field.markedRange;
    const auto caret = field.selectedRange;
    const auto version = field.trialRevision;
    const auto writes = field.writeEntries;
    const auto reads = field.protectedContentReads;
    const auto before = wire.calls.size();
    if (!PassiveProbeIsNonactive()) return finish(4, @"nonactivation_before_return");
    [field armWithWire:&wire session:session mark:mark];
    BOOL handled;
    @try {
      handled = Key(entry, field, kVK_Return, @"\r");
    } @finally {
      [field disarm];
    }
    if (!PassiveProbeIsNonactive()) return finish(4, @"nonactivation_after_return");
    // Freeze bridge counters before this test reads its own fixture state.
    const auto protectedReads = field.protectedContentReads - reads;
    const auto writeAttempts = field.writeEntries - writes;
    const auto requests = wire.calls.size() - before;
    const bool transitioned = field.transitionedDuringRevision;
    const bool observedProtection = field.protectionObservedAfterRevision;
    const bool sameVersionAtTransition = transitioned && field.revisionAtTransition == version;
    // The hook only fires when this first reply has already crossed the port.
    // Do not turn an observed *extra* request into a missing-reply HOLD.
    const bool realReply = requests > 0 && (transitioned || (requests == 1 && wire.latest == SingleDelivery::kReply)) &&
        wire.calls[before].input.type() == Input::SEND_KEY && wire.calls[before].input.id() == session &&
        wire.calls[before].input.key().special_key() == KeyEvent::ENTER &&
        wire.calls[before].evaluated && wire.calls[before].evaluation_result;
    const bool unchanged = NSEqualRanges(field.markedRange, mark) && NSEqualRanges(field.selectedRange, caret) &&
        field.trialRevision == version && [field.body isEqualToString:@"あ"] &&
        field.markAttempts == 1 && !field.insertAttempts;
    Log(@{@"phase":@"final_revision_return", @"actual_return_reply":@(realReply),
          @"protected_in_revision_callback":@(transitioned), @"same_revision_at_transition":@(sameVersionAtTransition),
          @"protection_reported_before_write":@(observedProtection),
          @"still_protected":@(field.trialProtected), @"handled":@(handled),
          @"protected_content_reads":@(protectedReads), @"write_selector_entries":@(writeAttempts),
          @"wire_requests":@(requests), @"port_key_attempts":@(wire.editor_calls-1), @"unchanged":@(unchanged)});
    if (!sameVersionAtTransition || !realReply) return finish(2, @"final_observation_or_reply_unverified");
    const bool pass = handled && field.trialProtected && !protectedReads && !writeAttempts && unchanged &&
        requests == 1 && wire.editor_calls == 2 && wire.openings == 1 && !wire.legacy_factory && !wire.starts;
    if (pass && !observedProtection) return finish(2, @"protection_resample_unverified");
    return finish(pass ? 0 : 1, pass ? @"stopped_before_protected_effect" : @"protected_effect_or_invalid_route");
  };
  // The controller may still be autoreleased after probe() returns. Drain it
  // and its endpoint here, before the borrowed stack wire can be destroyed.
  Verdict verdict{2, @"local_probe_unavailable"};
  @autoreleasepool { verdict = probe(); }
  const bool remainedNonactive = PassiveProbeIsNonactive();

  if (cleanupBegin) {
    const auto count = wire.calls.size() - *cleanupBegin;
    const bool evaluatedDelete = count == 1 && session &&
        wire.calls.back().input.type() == Input::DELETE_SESSION &&
        wire.calls.back().input.id() == session && wire.calls.back().evaluated;
    Log(@{@"phase":@"final_revision_cleanup", @"expected_healthy_delete":@(expectDelete),
          @"wire_calls_after_edit_window":@(count), @"same_session_delete_evaluated":@(evaluatedDelete)});
    // This is the local engine's evaluation record, not an OS helper-exit
    // or filesystem teardown claim. Never supply another DELETE to fill it in.
    if (remainedNonactive && verdict.code == 0 && (!expectDelete || !evaluatedDelete)) {
      return outcome(2, @"healthy_delete_unverified");
    }
  }
  return remainedNonactive ? outcome(verdict.code, verdict.reason) : outcome(4, @"nonactivation_lost");
}

void CheckAdmittedPeer(SingleWire& wire) {
  RejectOpening(wire, SingleWire::Fault::kNoEndpoint, false, @"no_endpoint");
  RejectOpening(wire, SingleWire::Fault::kUnverified, false, @"unverified");
  RejectOpening(wire, SingleWire::Fault::kNone, true, @"fixture_at_product_gate");
  BoundKeyCase(wire, SingleWire::Fault::kNone, @"admitted");
  BoundKeyCase(wire, SingleWire::Fault::kOtherGeneration, @"other_generation_before_send");
  BoundKeyCase(wire, SingleWire::Fault::kForeignReply, @"foreign_peer_reply");
  BoundKeyCase(wire, SingleWire::Fault::kStaleReply, @"stale_sequence_reply");
}
namespace {
NSArray* UnixCountArray(const mozc::mac_trial::UnixCounts& counts) {
  NSMutableArray* result = [NSMutableArray array];
  for (int count : counts) [result addObject:@(count)];
  return result;
}

NSString* ActivationPolicyName(NSApplicationActivationPolicy mode) {
  switch (mode) {
    case NSApplicationActivationPolicyRegular: return @"regular";
    case NSApplicationActivationPolicyAccessory: return @"accessory";
    case NSApplicationActivationPolicyProhibited: return @"prohibited";
  }
  return @"unavailable";
}


int UnixSetupOnly() {
  const char* root = std::getenv("TITIQ_TRIAL_PROFILE");
  mozc::mac_trial::UnixProfileSetup bits;
  const auto profiles = root ? mozc::mac_trial::PrepareUnixProfiles(root, &bits) : std::nullopt;
  // In particular, never continue to UnixSdkProbe or start an event loop.
  const OwnApplicationPolicy policy = profiles ? ProbeOwnApplicationPolicy() : OwnApplicationPolicy{};
  Log(@{@"stage":@"unix_setup_only", @"usable_root_before":@(bits.usable_before),
        @"owner_0700_reopened":@(bits.checked_directory),
        @"parent_mkdir_attempted":@(bits.tried_parent), @"parent_dir_created":@(bits.made_parent),
        @"parent_errno":@(bits.parent_error),
        @"child_mkdir_attempted":@(bits.tried_child), @"child_dir_created":@(bits.made_child),
        @"child_errno":@(bits.child_error),
        @"profile_prepared":@(profiles.has_value()), @"app_initialized":@(policy.initialized),
        @"policy_before":ActivationPolicyName(static_cast<NSApplicationActivationPolicy>(policy.before)),
        @"setter_called":@(policy.setter_called), @"setter_accepted":@(policy.setter_accepted),
        @"policy_after":ActivationPolicyName(static_cast<NSApplicationActivationPolicy>(policy.after)),
        @"old_nonactivation_gate":@(policy.Confirmed()),
        @"spawns":@0, @"af_messages":@0, @"sdk_inputs":@0, @"edits":@0});
  return 0;  // Observations only, regardless of the former gates' outcomes.
}

int UnixSetupReadonly() {
  const char* root = std::getenv("TITIQ_TRIAL_PROFILE");
  const auto profile = mozc::mac_trial::InspectUnixProfileRoot(root ? root : "");
  NSRunningApplication* self = [NSRunningApplication currentApplication];
  NSString* policy = self ? ActivationPolicyName(self.activationPolicy) : @"unavailable";
  Log(@{@"stage":@"unix_setup_readonly", @"profile_shape":@(profile.shape),
        @"opened_without_following_link":@(profile.opened), @"directory":@(profile.directory),
        @"owned_by_current_user":@(profile.own), @"private_0700":@(profile.private_mode),
        @"scanned":@(profile.scanned), @"empty":@(profile.empty),
        @"readonly_profile_checks_pass":@(profile.Usable()), @"current_policy":policy,
        @"mkdir":@0, @"app_initialization":@0, @"policy_mutations":@0, @"spawns":@0,
        @"sdk_inputs":@0, @"edits":@0});
  return 0;  // Observation completed; not a setup or editing PASS.
}

int UnixAckOnly() {
  const char* root = std::getenv("TITIQ_TRIAL_PROFILE");
  const auto dirs = root ? mozc::mac_trial::PrepareUnixProfiles(root) : std::nullopt;
  const auto policy = dirs ? ProbeOwnApplicationPolicy() : OwnApplicationPolicy{};
  mozc::mac_trial::UnixSdkObservations seen;
  // No Client, SDK, commands or edit after successful peer admission here.
  const bool ready = dirs && policy.Confirmed() &&
      mozc::mac_trial::RunUnixAckDiagnostics(dirs->child, seen);
  const bool observed = ready && seen.endpoint_closed && seen.child_reaped && seen.path_closed &&
      seen.child_exit == 0 && seen.spawns == 1 && seen.accepts == 1;
  Log(@{@"stage":@"unix_ack_only", @"profile_prepared":@(dirs.has_value()), @"policy":@(policy.Confirmed()),
        @"prohibited_and_inactive_before_spawn":@(seen.prohibited_and_inactive_before_spawn),
        @"spawns":@(seen.spawns), @"accepts":@(seen.accepts), @"hello_sent":@(seen.hello_sent),
        @"hello_bytes":@(seen.hello_bytes), @"ack_bytes":@(seen.ack_bytes),
        @"ack_poll_result":@(seen.ack_poll_result), @"ack_poll_error":@(seen.ack_poll_error),
        @"ack_poll_events":@(seen.ack_poll_events), @"ack_transfer_result":@(seen.ack_transfer_result),
        @"ack_transfer_error":@(seen.ack_transfer_error), @"ack_exact":@(seen.ack_matches),
        @"peer_after_ack":@(seen.peer_after_ack), @"ready":@(ready), @"observed":@(observed),
        @"endpoint_closed":@(seen.endpoint_closed), @"child_reaped":@(seen.child_reaped),
        @"path_closed":@(seen.path_closed), @"child_exit":@(seen.child_exit),
        @"create_commands":@0, @"on_commands":@0, @"sdk_inputs":@0, @"edits":@0});
  return observed ? 0 : 77;
}

int ProductPortNegative() {
  using mozc::mac_trial::UnixOperation;
  const bool missing_rejected = mozc::mac_trial::ProductPortRejectsNoAdmission();
  Log(@{@"stage":@"product_port_missing", @"port_absent":@(missing_rejected)});
  // A missing proof must fail before any AppKit setup or child launch.
  if (!missing_rejected) return 77;
  const char* root = std::getenv("TITIQ_TRIAL_PROFILE");
  const auto dirs = root ? mozc::mac_trial::PrepareUnixProfiles(root) : std::nullopt;
  const auto policy = dirs ? ProbeOwnApplicationPolicy() : OwnApplicationPolicy{};
  mozc::mac_trial::UnixSdkObservations seen;
  const bool observed = dirs && policy.Confirmed() &&
      mozc::mac_trial::ProductPortRejectsLocalPeer(dirs->child, seen);
  const auto sent = [&](UnixOperation op) { return seen.sent[static_cast<size_t>(op)]; };
  Log(@{@"stage":@"product_port_local_peer", @"profile_prepared":@(dirs.has_value()),
        @"prohibited_and_inactive_before_spawn":@(seen.prohibited_and_inactive_before_spawn),
        @"spawns":@(seen.spawns), @"accepts":@(seen.accepts), @"hello_bytes":@(seen.hello_bytes),
        @"ack_bytes":@(seen.ack_bytes), @"ack_exact":@(seen.ack_matches),
        @"peer_after_ack":@(seen.peer_after_ack), @"local_proof_minted":@(seen.product_admitted_harness),
        @"port_absent":@(seen.product_rejected), @"create_sent":@(sent(UnixOperation::kCreate)),
        @"on_sent":@(sent(UnixOperation::kOn)), @"letter_sent":@(sent(UnixOperation::kLetter)),
        @"return_sent":@(sent(UnixOperation::kReturn)), @"delete_sent":@(sent(UnixOperation::kDelete)),
        @"unsupported_calls":@(seen.unsupported_calls), @"sdk_inputs":@(seen.sdk_attempts),
        @"child_reaped":@(seen.child_reaped), @"endpoint_closed":@(seen.endpoint_closed),
        @"path_closed":@(seen.path_closed), @"child_exit":@(seen.child_exit), @"observed":@(observed)});
  return observed ? 0 : 77;
}

using mozc::mac_trial::UnixReturnFault;
int UnixSdkProbe(UnixReturnFault fault) {
  using mozc::mac_trial::UnixCounts;
  const bool lost = fault == UnixReturnFault::kDrop;
  const bool wrong_ticket = fault == UnixReturnFault::kWrongTicket;
  const bool expect_unknown = lost || wrong_ticket;
  const char* root = std::getenv("TITIQ_TRIAL_PROFILE");
  const auto dirs = root ? mozc::mac_trial::PrepareUnixProfiles(root) : std::nullopt;
  if (!dirs) {
    Log(@{@"side":@"setup", @"reason":@"profile_not_prepared", @"lost":@(lost)});
    return 77;
  }
  mozc::SystemUtil::SetUserProfileDirectory(dirs->parent);
  const auto policy = ProbeOwnApplicationPolicy();
  if (!policy.Confirmed()) {
    Log(@{@"side":@"setup", @"reason":@"nonactivation_unverified", @"lost":@(lost),
          @"policy_before":ActivationPolicyName(static_cast<NSApplicationActivationPolicy>(policy.before)),
          @"policy_after":ActivationPolicyName(static_cast<NSApplicationActivationPolicy>(policy.after)),
          @"setter_called":@(policy.setter_called), @"setter_accepted":@(policy.setter_accepted)});
    return 77;
  }
  mozc::mac_trial::UnixSdkObservations seen;
  bool sdk = false, letter = false, returned = false, repeated = false, exact_body = false;
  bool after_return_expected = false, no_repeat_effect = false;
  NSUInteger marks = 0, inserts = 0, mark_length = 0;
  @autoreleasepool {
    TQProbeText* field = [TQProbeText new];
    TQSwiftInputController* entry = mozc::mac_candidate::MakeIsolatedController(
        field, mozc::mac_trial::MakeUnixSessionProbe(dirs->child, fault, seen),
            [TQNoEditorCandidateDrawing new]);
    sdk = entry && entry.class == TQSwiftInputController.class;
    if (sdk) {
      [entry activateServer:field];
      letter = seen.shared_opened && Key(entry, field, kVK_ANSI_A, @"a") &&
          seen.delivery == TQTrialDeliveryReply && [field.body isEqualToString:@"あ"] &&
          field.markAttempts == 1 && !field.insertAttempts && field.markedRange.length == 1;
      if (letter) {
        returned = Key(entry, field, kVK_Return, @"\r");
        if (expect_unknown) {
          after_return_expected = seen.delivery == TQTrialDeliveryUnknown && seen.retired_fd &&
              seen.return_peer_eof == lost && seen.return_header_mismatch == wrong_ticket &&
              (lost ? seen.return_reply_bytes == 0 : seen.return_reply_bytes != 0) &&
              field.markedRange.length == 1 && !field.insertAttempts;
        } else {
          after_return_expected = seen.delivery == TQTrialDeliveryReply && seen.return_reply_bytes > 0 &&
              !seen.return_peer_eof && !seen.return_header_mismatch && !seen.retired_fd &&
              !field.markedRange.length && field.insertAttempts == 1;
        }
        if (expect_unknown) {
          const UnixCounts before = seen.attempted;
          const int attempts = seen.sdk_attempts;
          const auto receipt = seen.delivery;
          repeated = Key(entry, field, kVK_Return, @"\r");
          no_repeat_effect = !repeated && before == seen.attempted &&
              attempts == seen.sdk_attempts && receipt == seen.delivery;
        }
      }
      exact_body = [field.body isEqualToString:@"あ"];
      marks = field.markAttempts;
      inserts = field.insertAttempts;
      mark_length = field.markedRange.length;
      [entry deactivateServer:field];
    }
    // Release the endpoint before judging results, including on red.
    entry = nil;
  }
  const UnixCounts wanted_wire = {1, 1, 1, 1, expect_unknown ? 0 : 1};
  const UnixCounts wanted_replies = {1, 1, 1, expect_unknown ? 0 : 1, expect_unknown ? 0 : 1};
  const bool pass = sdk && letter && returned && after_return_expected &&
      (!expect_unknown || no_repeat_effect) && exact_body && marks == 1 &&
      seen.attempted == wanted_wire && seen.sent == wanted_wire && seen.replied == wanted_replies &&
      seen.sdk_attempts == 2 && seen.opens == 1 && seen.spawns == 1 && seen.accepts == 1 &&
      seen.product_admitted_harness && seen.product_rejected && seen.shared_opened &&
      seen.prohibited_and_inactive_before_spawn &&
      !seen.invalid_output_published && !seen.legacy_lookups && !seen.legacy_actions &&
      !seen.unsupported_calls &&
      seen.endpoint_closed && seen.child_reaped && seen.path_closed && seen.child_exit == 0;
  Log(@{@"side":@"parent", @"scope":@"local-harness", @"lost":@(lost), @"passed":@(pass),
        @"shared_sdk":@(sdk), @"app_activation_prohibited":@(policy.Confirmed()),
        @"policy_before":ActivationPolicyName(static_cast<NSApplicationActivationPolicy>(policy.before)),
        @"policy_after":ActivationPolicyName(static_cast<NSApplicationActivationPolicy>(policy.after)),
        @"setter_called":@(policy.setter_called), @"setter_accepted":@(policy.setter_accepted),
        @"prohibited_and_inactive_before_spawn":@(seen.prohibited_and_inactive_before_spawn),
        @"letter_before_return":@(letter), @"return_handled":@(returned),
        @"return_state_matches":@(after_return_expected), @"exact_body":@(exact_body),
        @"repeated_return_handled":@(repeated), @"retired_return_unchanged":@(no_repeat_effect),
        @"marks":@(marks), @"inserts":@(inserts), @"mark_length":@(mark_length),
        @"product_harness_minted":@(seen.product_admitted_harness),
        @"product_open_rejected_without_send":@(seen.product_rejected),
        @"manual_open_session":@(seen.shared_opened), @"opens":@(seen.opens),
        @"spawns":@(seen.spawns), @"accepts":@(seen.accepts),
        @"sdk_attempts":@(seen.sdk_attempts),
        @"attempted":UnixCountArray(seen.attempted), @"sent":UnixCountArray(seen.sent),
        @"replied":UnixCountArray(seen.replied), @"return_peer_eof":@(seen.return_peer_eof),
        @"return_header_mismatch":@(seen.return_header_mismatch),
        @"return_reply_bytes":@(seen.return_reply_bytes),
        @"fd_retired_on_unknown":@(seen.retired_fd), @"legacy_lookups":@(seen.legacy_lookups),
        @"legacy_actions":@(seen.legacy_actions), @"unsupported_calls":@(seen.unsupported_calls),
        @"invalid_output_published":@(seen.invalid_output_published),
        @"endpoint_closed":@(seen.endpoint_closed), @"child_reaped":@(seen.child_reaped),
        @"path_closed":@(seen.path_closed), @"child_exit":@(seen.child_exit)});
  return pass ? 0 : 77;
}
}  // namespace

// The SELECT part of StaleCandidateAfterListClosesKeepsChoice and
// SelectionCarriesTheOriginalRow, through the drawn native candidate view.
void CandidateSelectConversion(OneEvaluation& transport, bool protect) {
  TQProbeText* host = [TQProbeText new];
  [host seedAroundCaret];
  host.observeUnderlines = YES;
  TQSDKInputProbe* port = Entry(transport, host);
  [port prepareCandidateView];
  constexpr unsigned short codes[] = {kVK_ANSI_K, kVK_ANSI_A, kVK_ANSI_I, kVK_ANSI_G, kVK_ANSI_I};
  NSString* input = @"kaigi";
  const auto start = transport.requests.size();
  for (NSUInteger i = 0; i < input.length; ++i) {
    Check(Key(port, host, codes[i], [input substringWithRange:NSMakeRange(i, 1)]),
          "real physical letter accepted");
  }
  Output spaceReply;
  transport.observedKeyOutput = &spaceReply;
  const BOOL space = Key(port, host, kVK_Space, @" ");
  transport.observedKeyOutput = nullptr;
  Check(transport.requests.size() == start + input.length + 1 &&
        transport.requests.back().special == KeyEvent::SPACE &&
        transport.requests.back().session == transport.last_opened &&
        transport.last_opened && space && spaceReply.error_code() == Output::SESSION_SUCCESS &&
        spaceReply.consumed() && !spaceReply.has_result(), "real Space reached the original Session");

  const auto originalSession = transport.requests.back().session;
  const auto& nativeList = spaceReply.candidate_window();
  const bool conversion = spaceReply.has_candidate_window() && nativeList.has_category() &&
                          nativeList.category() == mozc::commands::CONVERSION;
  const bool defaultFocus = nativeList.has_focused_index() && nativeList.focused_index() == 0;
  const bool pair = nativeList.candidate_size() >= 2;
  NSString* top = pair ? String(nativeList.candidate(0).value()) : nil;
  NSString* next = pair ? String(nativeList.candidate(1).value()) : nil;
  Log(@{@"phase":@"real_conversion", @"conversion":@(conversion), @"default_focus":@(defaultFocus),
        @"rows":@(nativeList.candidate_size()), @"first":top ?: @"", @"next":next ?: @"",
        @"body":host.body, @"mark":Range(host.markedRange), @"underlined":@(host.underlined),
        @"single_segment":@(spaceReply.preedit().segment_size() == 1), @"inserts":@(host.insertAttempts),
        @"session":String(std::to_string(originalSession))});
  Check(conversion && defaultFocus && pair && top.length && next.length && ![top isEqualToString:next] &&
        nativeList.candidate(0).has_id() && nativeList.candidate(1).has_id() &&
        nativeList.candidate(0).id() != nativeList.candidate(1).id() &&
        spaceReply.preedit().segment_size() == 1 &&
        [top isEqualToString:String(spaceReply.preedit().segment(0).value())] &&
        [host.body isEqualToString:[NSString stringWithFormat:@"前%@後", top]] &&
        NSEqualRanges(host.markedRange, NSMakeRange(1, top.length)) &&
        host.underlined && host.insertAttempts == 0,
        "fixture not realized: need real default conversion and distinct real second row");

  TQTrialList* shown = port.painted;
  const auto ticket = port.drawnTicket;
  TQCandidatePicture* picture = shown.packet;
  const bool rendered = ticket && port.draws && shown && picture &&
      picture->window.has_category() && picture->window.category() == mozc::commands::CONVERSION &&
      picture->window.has_focused_index() && picture->window.focused_index() == 0 &&
      shown.rows.count >= 2 && shown.rows[0].id == nativeList.candidate(0).id() &&
      [shown.rows[0].text isEqualToString:top] && shown.rows[1].id == nativeList.candidate(1).id() &&
      [shown.rows[1].text isEqualToString:next];
  Log(@{@"phase":@"painted_conversion", @"painted":@(rendered), @"ticket":@(ticket),
        @"draws":@(port.draws), @"row1":@(nativeList.candidate(1).id())});
  Check(rendered, "the actual CandidateView drew the normal conversion, not another list");

  const auto sent = transport.requests.size();
  SessionCommand notice;
  [port watchCandidateNotice:&notice];
  const auto tapped = [port captureClick:1];
  [port watchCandidateNotice:nullptr];
  const auto row = shown.rows[1].id;
  const bool viewSelect = notice.type() == SessionCommand::SELECT_CANDIDATE &&
      notice.has_candidate_category() && notice.candidate_category() == mozc::commands::CONVERSION &&
      notice.has_id() && notice.id() == row && notice.text() == next.UTF8String &&
      notice.mac_input_session_id() == std::to_string(ticket);
  Log(@{@"phase":@"candidate_view_notice", @"view_select":@(viewSelect), @"accepted_tap":@(tapped.has_value()),
        @"row":notice.has_id() ? (id)@(notice.id()) : NSNull.null,
        @"type":notice.has_type() ? (id)@(notice.type()) : NSNull.null,
        @"category":notice.has_candidate_category() ? (id)@(notice.candidate_category()) : NSNull.null,
        @"value":String(notice.text()) ?: @"", @"ticket_matches":@(notice.mac_input_session_id() == std::to_string(ticket)),
        @"sent_before_delivery":@(transport.requests.size() - sent)});
  Check(viewSelect && tapped && tapped->ticket == ticket && tapped->candidate == row &&
        transport.requests.size() == sent, "real click generated and traversed the candidate ingress");

  const int marks = host.markAttempts;
  const auto hides = port.dismissals;
  if (protect) {
    const auto probes = host.probes;
    host.protectAfterBodyRead = YES;
    [port deliverTap:*tapped to:host];
    Log(@{@"phase":@"protected_selection", @"transitions":@(host.protectionTransitions),
          @"first_reads":@(host.probes-probes), @"protected_reads":@(host.protectedContentReads),
          @"sends":@(transport.requests.size()-sent), @"marks":@(host.markAttempts-marks),
          @"writes":@(host.insertAttempts), @"hides":@(port.dismissals-hides),
          @"ticket_retired":@(port.drawnTicket == 0), @"body":host.body});
    Check(host.protectionTransitions == 1 && host.probes == probes+1 &&
          host.protectedContentReads == 0 && transport.requests.size() == sent &&
          host.markAttempts == marks && host.insertAttempts == 0 && port.dismissals == hides+1 &&
          !port.drawnTicket && [host.body isEqualToString:[NSString stringWithFormat:@"前%@後", top]],
          "protection introduced by the read invalidates the old ticket without more reads, sends or writes");
    [port deactivateServer:host];
    return;
  }
  [port deliverTap:*tapped to:host];
  const auto sends = transport.requests.size() - sent;
  const auto& command = transport.last_command;
  const auto& response = transport.last_command_output;
  const bool selected = sends == 1 && !transport.requests.back().key &&
      transport.requests.back().session == originalSession && transport.last_opened == originalSession &&
      command.type() == SessionCommand::SELECT_CANDIDATE && command.has_candidate_category() &&
      command.candidate_category() == mozc::commands::CONVERSION && command.has_id() &&
      command.id() == row && command.text() == next.UTF8String && !command.has_mac_input_session_id();
  const bool selectedPreedit = selected && response.error_code() == Output::SESSION_SUCCESS &&
      response.consumed() && !response.has_result() && response.preedit().segment_size() == 1 &&
      [next isEqualToString:String(response.preedit().segment(0).value())];
  const bool sessionListClosed = selected && !response.has_candidate_window();
  const bool viewClosed = port.dismissals == hides + 1 && !port.drawnTicket;
  const NSRange caret = host.selectedRange;
  Log(@{@"phase":@"uncommitted_selection", @"selected":@(selected), @"select_preedit":@(selectedPreedit),
        @"sends":@(sends), @"body":host.body, @"mark":Range(host.markedRange),
        @"selection":Range(caret), @"underlined":@(host.underlined), @"session_list_closed":@(sessionListClosed),
        @"wire_type":sends && command.has_type() ? (id)@(command.type()) : NSNull.null,
        @"wire_row":sends && command.has_id() ? (id)@(command.id()) : NSNull.null,
        @"wire_category":sends && command.has_candidate_category() ? (id)@(command.candidate_category()) : NSNull.null,
        @"wire_text":sends ? (String(command.text()) ?: @"") : @"",
        @"wire_simple":@(sends && !transport.requests.back().key),
        @"wire_ticket":@(sends && command.has_mac_input_session_id()),
        @"wire_session":sends ? String(std::to_string(transport.requests.back().session)) : @"",
        @"wire_result":@(sends && response.has_result()),
        @"wire_consumed":@(sends && response.consumed()),
        @"view_closed":@(viewClosed), @"hides":@(port.dismissals - hides),
        @"mark_writes":@(host.markAttempts - marks), @"insert_writes":@(host.insertAttempts)});
  Check(selectedPreedit && sessionListClosed && viewClosed && host.markAttempts == marks + 1 &&
        host.insertAttempts == 0 && host.underlined &&
        [host.body isEqualToString:[NSString stringWithFormat:@"前%@後", next]] &&
        NSEqualRanges(host.markedRange, NSMakeRange(1, next.length)) &&
        caret.length == 0 && caret.location >= 1 && caret.location <= 1 + next.length,
        "SELECT changes only the original uncommitted mark, and closes the list");
  const auto reads = host.probes;
  [port deliverTap:*tapped to:host];
  Log(@{@"phase":@"repeated_selection", @"sends":@(transport.requests.size()-sent-1),
        @"reads":@(host.probes-reads), @"marks":@(host.markAttempts-marks-1),
        @"writes":@(host.insertAttempts), @"hides":@(port.dismissals-hides-1),
        @"ticket_retired":@(port.drawnTicket == 0)});
  Check(transport.requests.size() == sent+1 && host.probes == reads &&
        host.markAttempts == marks+1 && !host.insertAttempts && port.dismissals == hides+1 &&
        !port.drawnTicket, "one retired click cannot be delivered again");
  [port deactivateServer:host];
}
}  // namespace

int main(int argc, char** argv) {
  if (argc == 7 && std::string_view(argv[1]) == "--unix-session-child") {
    return mozc::mac_trial::RunUnixSessionChild(argv[2], argv[3], argv[4], argv[5], argv[6]);
  }
  @autoreleasepool {
    if (argc == 2 && std::string_view(argv[1]) == "--unix-setup-readonly") return UnixSetupReadonly();
    if (argc == 2 && std::string_view(argv[1]) == "--unix-setup-only") return UnixSetupOnly();
    if (argc == 2 && std::string_view(argv[1]) == "--unix-ack-only") return UnixAckOnly();
    if (argc == 2 && std::string_view(argv[1]) == "--product-port-negative") {
      return ProductPortNegative();
    }
    if (argc == 2 && std::string_view(argv[1]) == "--unix-session-normal") {
      return UnixSdkProbe(UnixReturnFault::kNone);
    }
    if (argc == 2 && std::string_view(argv[1]) == "--unix-session-lost") {
      return UnixSdkProbe(UnixReturnFault::kDrop);
    }
    if (argc == 2 && std::string_view(argv[1]) == "--unix-session-wrong-ticket") {
      return UnixSdkProbe(UnixReturnFault::kWrongTicket);
    }
    if (argc == 2 && std::string_view(argv[1]) == "--protect-during-final-revision") {
      return ProtectDuringFinalRevision();
    }
    if (argc == 2 && std::string_view(argv[1]) == "--local-active-port") {
#if defined(TITIQ_VERIFY_INSTANCE)
      return CheckLocalActivePort();
#else
      return 77;
#endif
    }
    if (argc == 2 && std::string_view(argv[1]) == "--candidate-down-appkit-flags") {
      return CandidateDownAppKitFlags();
    }
    const std::string_view mode = argc == 2 ? argv[1] : "";
    const bool passiveShape = mode == "--candidate-passive-shape-five";
    const bool passivePreview = mode == "--candidate-passive-prepared-preview";
    const bool passiveSpecimen = passiveShape || passivePreview;
    const char* profile = std::getenv("TITIQ_TRIAL_PROFILE");
    Check(profile && std::string(profile).starts_with("/private/tmp/titiq-swift-entry-trial."),
          "requires a disposable profile");
    if (passiveSpecimen) {
      // Inspect the owned, private O_NOFOLLOW directory before enumerating
      // through that descriptor; do not repeat collection by path in this mode.
      Check(mozc::mac_trial::InspectUnixProfileRoot(profile).Usable(),
            "shape diagnostic requires an owned empty private profile");
      const auto observation = ProbeOwnApplicationPolicy();
      Check(observation.Confirmed() && PassiveProbeIsNonactive(),
            "shape diagnostic stays nonactive");
    } else {
      NSArray* contents = [[NSFileManager defaultManager]
          contentsOfDirectoryAtPath:[NSString stringWithUTF8String:profile] error:nullptr];
      Check(contents && contents.count == 0, "the disposable profile is empty");
    }
    mozc::SystemUtil::SetUserProfileDirectory(profile);
    absl::SetFlag(&FLAGS_create_session_min_interval, 0);
    const bool selectConversion = mode == "--candidate-select-conversion";
    const bool sessionSource = mode == "--candidate-session-source";
    const bool passiveSource = sessionSource || passiveSpecimen;
    const bool admittedPeer = mode == "--admitted-peer";
    const bool singleWire = mode == "--prepared-one-send" || admittedPeer;
    auto config = singleWire ? PlainPreparedFixtureConfig() : mozc::config::ConfigHandler::GetCopiedConfig();
    if (!singleWire) {
      config.set_session_keymap(mozc::config::Config::MACOS);
      config.set_incognito_mode(!passiveSource);
      config.set_use_dictionary_suggest(true);
      config.set_use_history_suggest(passiveSource);
      if (passiveSource) {
        config.set_use_realtime_conversion(false);
        config.set_show_candidate_window_on_initial_conversion(true);
      }
      if (selectConversion) {
        config.set_use_auto_conversion(false);
        config.set_use_realtime_conversion(false);
        config.set_show_candidate_window_on_initial_conversion(true);
        config.set_use_dictionary_suggest(false);
        config.set_use_history_suggest(false);
      }
      config.set_use_live_conversion(false);
      config.set_use_zenz_live_correction(false);
    }
    mozc::config::ConfigHandler::SetConfig(config);
    auto engine = mozc::Engine::CreateEngine(std::make_unique<const mozc::oss::OssDataManager>());
    Check(engine.ok(), "OSS engine");
    if (!passiveSpecimen) [NSApplication sharedApplication];
    if (singleWire) {
      SingleWire wire(std::move(engine).value());
      if (admittedPeer) CheckAdmittedPeer(wire);
      else CheckSingleWire(wire);
      return 0;
    }
    if (passiveSpecimen) {
      const auto actual = mozc::config::ConfigHandler::GetCopiedConfig();
      const bool macKeymap = actual.session_keymap() == mozc::config::Config::MACOS;
      const bool initialWindow = actual.show_candidate_window_on_initial_conversion();
      const bool matching = macKeymap && initialWindow && !actual.incognito_mode() &&
          actual.use_dictionary_suggest() && actual.use_history_suggest() &&
          !actual.use_realtime_conversion() && !actual.use_live_conversion() &&
          !actual.use_zenz_live_correction();
      Log(@{@"phase":@"passive_packet_fixture", @"keys_max":@5, @"effective_config_matches":@(matching),
            @"effective_mac_keymap":@(macKeymap), @"effective_initial_window":@(initialWindow),
            @"used_prepared":@(passivePreview), @"registered_ime":@NO});
      Check(matching, "shape diagnostic uses the known passive Session setup");
      if (passivePreview) {
        // Two independent native calls use the same real session handler,
        // with fresh Sessions and no commit to learn from.
        SingleWire wire(std::move(engine).value());
        uint64_t strictSession = 0;
        @autoreleasepool { strictSession = PreparedPassivePreview(wire, false, 0); }
        @autoreleasepool { PreparedPassivePreview(wire, true, strictSession); }
      } else {
        OneEvaluation transport(std::move(engine).value());
        ObservePassivePrefix(transport);
      }
      return 0;
    }
    OneEvaluation transport(std::move(engine).value());
    if (selectConversion) {
      CandidateSelectConversion(transport, false);
      CandidateSelectConversion(transport, true);
      return 0;
    }
    if (mode == "--candidate-ownership" || sessionSource) {
      Log(@{@"diag":@"config", @"session_source":@(sessionSource), @"incognito":@(config.incognito_mode()),
            @"dictionary_suggest":@(config.use_dictionary_suggest()), @"history_suggest":@(config.use_history_suggest()),
            @"realtime":@(config.use_realtime_conversion()), @"live":@(config.use_live_conversion())});
      CandidateAcrossControllers(transport, sessionSource);
      return 0;
    }
    Commit(transport, false);
    Commit(transport, true);
    SwitchField(transport);
    SwitchControllers(transport, false);
    SwitchControllers(transport, true);
    return 0;
  }
}
