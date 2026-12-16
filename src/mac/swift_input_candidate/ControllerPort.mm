// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "mac/swift_input_candidate/Controller.h"
#import "mac/swift_input_candidate/ControllerSDKInternal.h"

#include <utility>
#import "mac/KeyCodeMap.h"
#import "mac/lifecycle_trial/WireFacts.h"

namespace {
using mozc::commands::Context;
using mozc::commands::Input;
using mozc::commands::Output;
using mozc::mac_candidate::Connection;

// Local prerequisites and Swift's live ticket, not read/write authorization.
bool HasCurrentHost(const Connection* endpoint, id current, id host,
                    TQTrialHostPhase phase,
                    NS_NOESCAPE BOOL (^isCurrent)(TQTrialHostPhase)) {
  return endpoint && host && current == host && isCurrent(phase);
}

TQTrialObserved* UnavailableHostObservation() {
  return [[TQTrialObserved alloc] initWithHost:nil secure:YES
      marked:nil text:nil caret:nil length:nil revision:nil];
}

TQTrialLifecycle* SharedLifecycle() {
  static TQTrialLifecycle* lifecycle = [TQTrialLifecycle new];
  return lifecycle;
}
}  // namespace

@interface TQCandidatePacket : NSObject {
 @public
  mozc::commands::CandidateWindow window;
}
@end
@implementation TQCandidatePacket
@end

// This object never serves as the IMK controller or points back to it.
@interface TQSwiftTrialPort : NSObject <TQTrialPort> {
 @package
  std::unique_ptr<Connection> _endpoint;
  TQTrialOwner* _trialOwner;
  __weak id _currentClient;
  id<TQSwiftCandidateDisplay> _display;
  KeyCodeMap* _keyMap;
}
- (instancetype)initWithEndpoint:(std::unique_ptr<Connection>)endpoint
                         display:(id<TQSwiftCandidateDisplay>)display;
@end

@implementation TQSwiftTrialPort
- (instancetype)initWithEndpoint:(std::unique_ptr<Connection>)endpoint
                         display:(id<TQSwiftCandidateDisplay>)display {
  self = [super init];
  if (self) {
    _endpoint = std::move(endpoint);
    _display = display;
    _trialOwner = [TQTrialOwner new];
  }
  return self;
}

- (TQTrialOwner*)trialOwner { return _trialOwner; }

- (id)trialOpenSession {
  const uint64_t id = _endpoint ? _endpoint->Open() : 0;
  return id != 0 ? @(id) : nil;
}

- (TQTrialList*)candidateSnapshot:(const Output&)output {
  if (!output.has_candidate_window()) return nil;
  const auto& window = output.candidate_window();
  NSMutableArray<TQTrialRow*>* rows = [NSMutableArray array];
  for (const auto& child : window.candidate()) {
    NSString* value = String(child.value());
    if (!child.has_id() || !value.length) return nil;
    [rows addObject:[[TQTrialRow alloc] initWithID:child.id() text:value]];
  }
  TQCandidatePacket* packet = [TQCandidatePacket new];
  packet->window = window;
  TQTrialListCategory category = TQTrialListCategoryOther;
  if (window.has_category() && window.category() == mozc::commands::CONVERSION) {
    category = TQTrialListCategoryConversion;
  } else if (window.has_category() && window.category() == mozc::commands::SUGGESTION) {
    category = TQTrialListCategorySuggestion;
  }
  return [[TQTrialList alloc] initWithRows:rows packet:packet category:category
                                   focused:window.has_focused_index()
                               displayOnly:_endpoint->ProvidesDisplayOnlyCandidates()];
}

- (TQTrialReply*)exchange:(const Input&)input {
  Output output;
  const auto delivery = _endpoint ? _endpoint->Send(input, output) : TQTrialDeliveryNotSent;
  if (delivery != TQTrialDeliveryReply) return ReplyFacts(false, Output(), nil, delivery);
  return ReplyFacts(true, output, [self candidateSnapshot:output], delivery);
}

- (TQTrialReply*)trialSend:(id)key session:(id)handle secure:(BOOL)secure {
  Input input;
  input.set_type(Input::SEND_KEY);
  input.set_id([(NSNumber*)handle unsignedLongLongValue]);
  *input.mutable_key() = static_cast<TQKeyPacket*>(key)->key;
  if (secure) input.mutable_context()->set_input_field_type(Context::PASSWORD);
  return [self exchange:input];
}

- (TQTrialReply*)trialStartFixtureSelection:(NSString*)selection session:(id)handle {
  auto* endpoint = _endpoint ? _endpoint->SelectionFixture() : nullptr;
  if (!endpoint) return ReplyFacts(false, Output(), nil, TQTrialDeliveryNotSent);
  NSData* bytes = [selection dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
  if (bytes.length == 0) return ReplyFacts(false, Output(), nil, TQTrialDeliveryNotSent);
  const std::string_view text(static_cast<const char*>(bytes.bytes), bytes.length);
  Output out;
  const auto delivery = endpoint->Start([(NSNumber*)handle unsignedLongLongValue], text, out);
  return ReplyFacts(delivery == TQTrialDeliveryReply, out, nil, delivery);
}

- (void)trialFixtureSelectionReflected {
  if (_endpoint) {
    if (auto* endpoint = _endpoint->SelectionFixture()) endpoint->RecordReflection();
  }
}

- (BOOL)trialPresent:(TQTrialList*)list ticket:(uint64_t)ticket {
  if (!_display) return NO;
  TQCandidatePacket* snapshot = list.packet;
  return [_display drawWindow:snapshot->window ticket:ticket];
}
- (void)trialDismiss:(uint64_t)ticket { [_display hideTicket:ticket]; }

// Unwired controls deliberately return no acknowledgement. In particular
// this slice does not use the mock or legacy application as a fallback.
- (void)trialSchedule:(uint64_t)ticket host:(id)host delay:(uint32_t)delay {}
- (TQTrialReply*)trialPoll:(id)packet session:(id)session { return ReplyFacts(false, Output()); }
- (TQTrialReply*)trialUndo:(uint64_t)tag session:(id)session prepare:(BOOL)prepare {
  return ReplyFacts(false, Output());
}

// Unlike the ordinary probe this path collects metadata before the body.
- (TQTrialObserved*)observeFixtureSelection:(id)host query:(TQTrialQuery*)query
                                   isCurrent:(NS_NOESCAPE BOOL (^)(TQTrialHostPhase))isCurrent
                               authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead {
  const auto live = [&] {
    return HasCurrentHost(_endpoint.get(), _currentClient, host, TQTrialHostPhaseObservation, isCurrent);
  };
  if (!live()) return UnavailableHostObservation();
  id<TQSwiftHostEvidence> evidence = [host conformsToProtocol:@protocol(TQSwiftHostEvidence)] ? host : nil;
  id<IMKTextInput> client = host;
  const auto metadataTicket = [&] {
    return live() && evidence && authorizeRead([[TQTrialObserved alloc]
        initWithHost:host secure:NO marked:nil text:nil caret:nil length:nil revision:nil
        readPurpose:TQTrialReadPurposeSelectionMetadata]) && live();
  };
  const auto metadataAllowed = [&] {
    return metadataTicket() && !evidence.titiqProtected && metadataTicket();
  };
  const auto missing = [&] {
    if (!live()) return UnavailableHostObservation();
    return [[TQTrialObserved alloc] initWithHost:host secure:YES
        marked:nil text:nil caret:nil length:nil revision:nil];
  };
  const auto facts = [&]() -> TQTrialObserved* {
    if (!metadataAllowed()) return nil;
    NSNumber* revision = evidence.titiqRevision;
    if (!revision || !metadataAllowed()) return nil;
    const auto mark = [client markedRange];
    if (!metadataAllowed()) return nil;
    const auto selection = [client selectedRange];
    if (!metadataAllowed()) return nil;
    const auto length = [client length];
    if (length < 0 || length == NSNotFound || !metadataAllowed()) return nil;
    NSNumber* finalRevision = evidence.titiqRevision;
    if (!live() || ![revision isEqualToNumber:finalRevision] || !metadataAllowed()) return nil;
    return [[TQTrialObserved alloc] initWithHost:host secure:NO
        marked:[NSValue valueWithRange:mark] text:nil caret:[NSValue valueWithRange:selection]
        length:@(length) revision:revision readPurpose:TQTrialReadPurposeSelectionBody];
  };
  @try {
    if (!_endpoint || !_endpoint->SelectionFixture()) return missing();
    if (query.selection == TQTrialSelectionReadMetadata) {
      TQTrialObserved* fact = facts();
      return fact ?: missing();
    }
    if (!query.probe || !metadataAllowed() ||
        ![host respondsToSelector:@selector(attributedSubstringForProposedRange:actualRange:)]) return missing();
    const NSRange range = query.probe.rangeValue;
    NSRange actual = NSMakeRange(NSNotFound, 0);
    id<NSTextInputClient> textClient = host;
    TQTrialObserved* before = facts();
    if (!before || !authorizeRead(before) || !live()) return missing();
    NSAttributedString* value = [textClient attributedSubstringForProposedRange:range actualRange:&actual];
    if (!metadataAllowed() || !NSEqualRanges(actual, range) || value.length != range.length || !live()) {
      return missing();
    }
    NSString* body = value.string;
    TQTrialObserved* after = facts();
    if (!after || ![before.revision isEqualToNumber:after.revision] || !live() ||
        !authorizeRead(after) || !live()) return missing();
    return [[TQTrialObserved alloc] initWithHost:host secure:NO marked:after.marked
        text:body caret:after.caret length:after.length revision:after.revision];
  } @catch (NSException* exception) {
    return missing();
  }
}

- (TQTrialObserved*)trialObserveHost:(id)host query:(TQTrialQuery*)query
                             isCurrent:(NS_NOESCAPE BOOL (^)(TQTrialHostPhase))isCurrent
                         authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead {
  // Host callbacks can leave and return to the same client. Only the live
  // Swift observation ticket distinguishes that from uninterrupted ownership.
  const auto live = [&] {
    return HasCurrentHost(_endpoint.get(), _currentClient, host, TQTrialHostPhaseObservation, isCurrent);
  };
  if (query.selection != TQTrialSelectionReadNone) {
    return [self observeFixtureSelection:host query:query isCurrent:isCurrent authorizeRead:authorizeRead];
  }
  if (!live()) return UnavailableHostObservation();
  id<IMKTextInput> client = host;
  id<TQSwiftHostEvidence> evidence = [host conformsToProtocol:@protocol(TQSwiftHostEvidence)] ? host : nil;
  if (!live()) return UnavailableHostObservation();
  BOOL secure = !evidence;
  const auto protectedNow = [&] {
    if (!secure) secure = evidence.titiqProtected;
    return secure;
  };
  protectedNow();
  if (!live()) return UnavailableHostObservation();
  const auto initialRevision = secure ? nil : evidence.titiqRevision;
  if (!live()) return UnavailableHostObservation();
  NSValue* mark = nil;
  NSValue* caret = nil;
  NSNumber* length = nil;
  NSString* body = nil;
  const auto read = [&] {
    if (!live()) return false;
    const BOOL redacted = protectedNow();
    return live() && authorizeRead([[TQTrialObserved alloc] initWithHost:host secure:redacted
        marked:mark text:nil caret:nil length:nil revision:nil]) && live();
  };
  @try {
    const NSRange before = [client markedRange];
    if (!live()) return UnavailableHostObservation();
    mark = [NSValue valueWithRange:before];
    const NSRange inspect = query.probe ? query.probe.rangeValue : before;
    if (inspect.location != NSNotFound && inspect.length > 0 && read()) {
      NSAttributedString* value = [client attributedSubstringFromRange:inspect];
      if (!live()) return UnavailableHostObservation();
      if (value.length == inspect.length) {
        if (!live()) return UnavailableHostObservation();
        body = value.string;
      }
    }
    if (!live()) return UnavailableHostObservation();
    if (query.needsLength && read()) {
      const NSInteger n = [client length];
      if (n >= 0 && n != NSNotFound) length = @(n);
    }
    if (!live()) return UnavailableHostObservation();
    if (read()) {
      const NSRange after = [client markedRange];
      if (!NSEqualRanges(before, after)) mark = nil;
    }
    if (!live()) return UnavailableHostObservation();
    if ((before.length == 0 || query.needsCaret) && read()) {
      caret = [NSValue valueWithRange:[client selectedRange]];
    }
  } @catch (NSException* exception) {
    mark = nil; caret = nil; body = nil; length = nil;
  }
  if (!live()) return UnavailableHostObservation();
  NSNumber* revision = nil;
  if (!secure) {
    NSNumber* finalRevision = evidence.titiqRevision;
    if (!live()) return UnavailableHostObservation();
    if ([initialRevision isEqualToNumber:finalRevision]) revision = initialRevision;
  }
  // Revision can call back into the host. Protection is the last host
  // getter for this observation, and once seen it cannot be cleared here.
  if (!live()) return UnavailableHostObservation();
  protectedNow();
  if (!live()) return UnavailableHostObservation();
  return [[TQTrialObserved alloc] initWithHost:host secure:secure
      marked:mark text:secure ? nil : body caret:secure ? nil : caret
      length:secure ? nil : length revision:secure ? nil : revision];
}

- (TQTrialWrite)trialOffer:(TQTrialEdit*)edit host:(id)host query:(TQTrialQuery*)query
                 isCurrent:(NS_NOESCAPE BOOL (^)(TQTrialHostPhase))isCurrent
             authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead
                 authorize:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorize {
  const auto live = [&](TQTrialHostPhase phase) {
    return HasCurrentHost(_endpoint.get(), _currentClient, host, phase, isCurrent);
  };
  if (!live(TQTrialHostPhaseObservation)) return TQTrialWriteNotOffered;
  TQTrialObserved* fact = [self trialObserveHost:host query:query isCurrent:isCurrent authorizeRead:authorizeRead];
  if (fact.host != host || !live(TQTrialHostPhaseObservation) || !authorize(fact) ||
      !live(TQTrialHostPhaseAuthorizedWrite)) return TQTrialWriteNotOffered;
  @try {
    id<IMKTextInput> client = host;
    if (edit.isCommit) {
      [client insertText:edit.text replacementRange:edit.replacement];
    } else {
      [client setMarkedText:edit.styled ?: (id)edit.text selectionRange:edit.selection
           replacementRange:edit.replacement];
    }
    return TQTrialWriteReturned;
  } @catch (NSException* exception) {
    return TQTrialWriteUnknown;
  }
}
@end

namespace {
void BoundActivate(id bound, id sender) {
  TQSwiftTrialPort* port = bound;
  port->_currentClient = sender;
  if (port->_endpoint && sender) [SharedLifecycle() activateHost:sender port:port];
}

void BoundDeactivate(id bound, id sender) {
  TQSwiftTrialPort* port = bound;
  if (port->_currentClient == sender) port->_currentClient = nil;
  if (port->_endpoint && sender) [SharedLifecycle() deactivateHost:sender port:port];
}

NSUInteger BoundRecognizedEvents(id bound) {
  TQSwiftTrialPort* port = bound;
  if (!port->_endpoint) return 0;
  return NSEventMaskKeyDown | (port->_endpoint->SelectionFixture() ? NSEventMaskLeftMouseDown : 0);
}

BOOL BoundHandleEvent(id bound, NSEvent* event, id sender) {
  TQSwiftTrialPort* port = bound;
  if (!port->_endpoint || !sender || !event) return NO;
  TQTrialKeyIntent intent = TQTrialKeyIntentOrdinary;
  TQKeyPacket* packet = TrialKey(port->_keyMap, event, intent);
  if (port->_endpoint->SelectionFixture()) {
    if (packet && intent == TQTrialKeyIntentKana) {
      const NSTimeInterval time = event.timestamp > 0 ? event.timestamp : NSProcessInfo.processInfo.systemUptime;
      return [SharedLifecycle() selectionFixtureKanaAt:time host:sender port:port];
    }
    if (event.type == NSEventTypeKeyDown || event.type == NSEventTypeLeftMouseDown) {
      [SharedLifecycle() interruptFixtureSelectionHost:sender port:port];
    }
  }
  return packet && [SharedLifecycle() handleKey:packet code:packet->key.key_code()
                                        intent:intent host:sender port:port];
}

void BoundSetMode(id bound, id value, id sender) {
  TQSwiftTrialPort* port = bound;
  if (port->_endpoint && sender && [value isKindOfClass:[NSString class]]) {
    [SharedLifecycle() inputSourceModeIdentifier:(NSString*)value host:sender port:port];
  }
}

void BoundSelectFixtureCandidate(id bound, int32_t row, uint64_t ticket, id sender) {
  TQSwiftTrialPort* port = bound;
  if (port->_endpoint && sender) {
    [SharedLifecycle() candidate:row ticket:ticket host:sender port:port];
  }
}

constexpr mozc::mac_candidate::sdk_internal::InputCallbacks kInputCallbacks{
    BoundActivate, BoundDeactivate, BoundRecognizedEvents, BoundHandleEvent,
    BoundSetMode, BoundSelectFixtureCandidate,
};

TQSwiftInputController* MakeOffscreenEntry(TQSwiftTrialPort* port) {
  if (!port) return nil;
  TQSwiftInputController* controller =
      mozc::mac_candidate::sdk_internal::MakeBoundController(port, kInputCallbacks);
  if (controller) port->_keyMap = [KeyCodeMap new];
  return controller;
}
}  // namespace

#if defined(TITIQ_VERIFY_INSTANCE)
@interface TQLocalPortProbe : TQSwiftTrialPort {
 @package
  mozc::mac_candidate::LocalPortProbeState* _trace;
  __weak TQSwiftInputController* _controller;
  NSUInteger (^_getters)(id host);
}
@end

@implementation TQLocalPortProbe
- (TQTrialWrite)trialOffer:(TQTrialEdit*)edit host:(id)host query:(TQTrialQuery*)query
                 isCurrent:(NS_NOESCAPE BOOL (^)(TQTrialHostPhase))isCurrent
             authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead
                 authorize:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorize {
  if (!_trace->armCommit) {
    _trace->capturedEdit = edit;
    _trace->capturedQuery = query;
    return [super trialOffer:edit host:host query:query isCurrent:isCurrent
                 authorizeRead:authorizeRead authorize:authorize];
  }
  _trace->armCommit = NO;
  _trace->armedOfferResult = [super trialOffer:edit host:host query:query isCurrent:isCurrent
      authorizeRead:^BOOL(TQTrialObserved* fact) {
        if (_trace->invalidated) ++_trace->readBlocksAfterInvalidation;
        return authorizeRead(fact);
      } authorize:^BOOL(TQTrialObserved* fact) {
        if (++_trace->authorizationCalls != 1) return NO;
        const BOOL permitted = authorize(fact);  // The actual Swift willWrite, once.
        if (permitted && edit.isCommit && fact.host == host && !fact.secure) {
          _trace->gettersAtInvalidation = _getters(host);
          _trace->invalidated = YES;
          [_controller deactivateServer:host];  // Re-enter after actual Swift approval.
        }
        return permitted;
      }];
  return _trace->armedOfferResult;
}
@end

#endif

namespace mozc::mac_candidate {

TQSwiftInputController* MakeIsolatedController(
    id client, std::unique_ptr<Connection> endpoint,
    id<TQSwiftCandidateDisplay> display) {
  if (!endpoint || !client || !display) return nil;
  return MakeOffscreenEntry(
      [[TQSwiftTrialPort alloc] initWithEndpoint:std::move(endpoint) display:display]);
}

void SelectIsolatedCandidate(TQSwiftInputController* controller, int32_t row,
                             uint64_t ticket, id client) {
  sdk_internal::SelectBoundFixtureCandidate(controller, row, ticket, client);
}

#if defined(TITIQ_VERIFY_INSTANCE)
TQSwiftInputController* MakeLocalPortProbeController(
    id client, std::unique_ptr<Connection> endpoint,
    id<TQSwiftCandidateDisplay> display, LocalPortProbeState* trace,
    __weak id<TQTrialPort>* observed_port,
    NSUInteger (^getters)(id host)) {
  if (!client || !observed_port) return nil;
  if (trace ? !endpoint || !display || !getters : endpoint || display || getters) {
    return nil;
  }
  if (!trace) {
    TQSwiftTrialPort* port = [[TQSwiftTrialPort alloc] initWithEndpoint:nullptr display:nil];
    TQSwiftInputController* controller = MakeOffscreenEntry(port);
    if (controller) *observed_port = port;
    return controller;
  }
  TQLocalPortProbe* port =
      [[TQLocalPortProbe alloc] initWithEndpoint:std::move(endpoint) display:display];
  TQSwiftInputController* controller = MakeOffscreenEntry(port);
  if (controller) {
    port->_trace = trace;
    port->_controller = controller;
    port->_getters = [getters copy];
    *observed_port = port;
  }
  return controller;
}
#endif

}  // namespace mozc::mac_candidate
