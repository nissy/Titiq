// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "mac/swift_input_candidate/Controller.h"

#include <utility>
#import "mac/KeyCodeMap.h"
#import "mac/lifecycle_trial/WireFacts.h"

namespace {
using mozc::commands::Context;
using mozc::commands::Input;
using mozc::commands::Output;
using mozc::mac_candidate::Connection;

// Only a local prerequisite, not Swift's read/write authorization.
bool HasActiveEndpointForHost(const Connection* endpoint, id current, id host) {
  return endpoint && host && current == host;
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
                               authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead {
  if (!HasActiveEndpointForHost(_endpoint.get(), _currentClient, host)) {
    return UnavailableHostObservation();
  }
  id<TQSwiftHostEvidence> evidence = [host conformsToProtocol:@protocol(TQSwiftHostEvidence)] ? host : nil;
  id<IMKTextInput> client = host;
  const auto metadataTicket = [&] {
    return _currentClient == host && evidence && authorizeRead([[TQTrialObserved alloc]
        initWithHost:host secure:NO marked:nil text:nil caret:nil length:nil revision:nil
        readPurpose:TQTrialReadPurposeSelectionMetadata]);
  };
  const auto metadataAllowed = [&] {
    return metadataTicket() && !evidence.titiqProtected && metadataTicket();
  };
  const auto missing = [&] {
    return [[TQTrialObserved alloc] initWithHost:_currentClient secure:YES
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
    if (length < 0 || length == NSNotFound || !metadataAllowed() ||
        ![revision isEqualToNumber:evidence.titiqRevision] || !metadataAllowed()) return nil;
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
    if (!before || !authorizeRead(before)) return missing();
    NSAttributedString* value = [textClient attributedSubstringForProposedRange:range actualRange:&actual];
    if (!metadataAllowed() || !NSEqualRanges(actual, range) || value.length != range.length) return missing();
    NSString* body = value.string;
    TQTrialObserved* after = facts();
    if (!after || ![before.revision isEqualToNumber:after.revision] || !authorizeRead(after)) return missing();
    return [[TQTrialObserved alloc] initWithHost:host secure:NO marked:after.marked
        text:body caret:after.caret length:after.length revision:after.revision];
  } @catch (NSException* exception) {
    return missing();
  }
}

- (TQTrialObserved*)trialObserveHost:(id)host query:(TQTrialQuery*)query
                         authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead {
  if (!HasActiveEndpointForHost(_endpoint.get(), _currentClient, host)) {
    return UnavailableHostObservation();
  }
  if (query.selection != TQTrialSelectionReadNone) {
    return [self observeFixtureSelection:host query:query authorizeRead:authorizeRead];
  }
  id<IMKTextInput> client = host;
  id<TQSwiftHostEvidence> evidence = [host conformsToProtocol:@protocol(TQSwiftHostEvidence)] ? host : nil;
  BOOL secure = !evidence;
  const auto protectedNow = [&] {
    if (!secure) secure = evidence.titiqProtected;
    return secure;
  };
  const auto initialRevision = protectedNow() ? nil : evidence.titiqRevision;
  NSValue* mark = nil;
  NSValue* caret = nil;
  NSNumber* length = nil;
  NSString* body = nil;
  const auto read = [&] {
    return authorizeRead([[TQTrialObserved alloc] initWithHost:_currentClient secure:protectedNow()
        marked:mark text:nil caret:nil length:nil revision:nil]);
  };
  @try {
    if (_currentClient == host) {
      const NSRange before = [client markedRange];
      mark = [NSValue valueWithRange:before];
      const NSRange inspect = query.probe ? query.probe.rangeValue : before;
      if (inspect.location != NSNotFound && inspect.length > 0 && read()) {
        NSAttributedString* value = [client attributedSubstringFromRange:inspect];
        if (value.length == inspect.length) body = value.string;
      }
      if (query.needsLength && read()) {
        const NSInteger n = [client length];
        if (n >= 0 && n != NSNotFound) length = @(n);
      }
      if (read() && !NSEqualRanges(before, [client markedRange])) mark = nil;
      if ((before.length == 0 || query.needsCaret) && read()) caret = [NSValue valueWithRange:[client selectedRange]];
    }
  } @catch (NSException* exception) {
    mark = nil; caret = nil; body = nil; length = nil;
  }
  NSNumber* revision = nil;
  if (!secure && _currentClient == host) {
    NSNumber* finalRevision = evidence.titiqRevision;
    if ([initialRevision isEqualToNumber:finalRevision]) revision = initialRevision;
  }
  // Revision can call back into the host. Protection is the last host
  // getter for this observation, and once seen it cannot be cleared here.
  if (_currentClient == host) protectedNow();
  const BOOL sameHost = _currentClient == host;
  const BOOL redact = secure || !sameHost;
  return [[TQTrialObserved alloc] initWithHost:sameHost ? host : nil secure:redact
      marked:sameHost ? mark : nil text:redact ? nil : body caret:redact ? nil : caret
      length:redact ? nil : length revision:redact ? nil : revision];
}

- (TQTrialWrite)trialOffer:(TQTrialEdit*)edit host:(id)host query:(TQTrialQuery*)query
             authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead
                 authorize:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorize {
  if (!HasActiveEndpointForHost(_endpoint.get(), _currentClient, host) ||
      !authorize([self trialObserveHost:host query:query authorizeRead:authorizeRead]) ||
      !HasActiveEndpointForHost(_endpoint.get(), _currentClient, host)) {
    return TQTrialWriteNotOffered;
  }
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
// Use C++ storage so an Objective-C ivar lookup isn't a port accessor.
struct SDKEntryState {
  TQSwiftTrialPort* port = nil;
  KeyCodeMap* keyMap = nil;
};
}  // namespace

@implementation TQSwiftInputController {
 @package
  SDKEntryState _entry;
}

- (instancetype)initWithServer:(IMKServer*)server delegate:(id)delegate client:(id)client {
  if (!server) return nil;
  self = [super initWithServer:server delegate:delegate client:client];
  if (self) {
    // Normal SDK initialization does not discover or admit an endpoint.
    _entry.port = [[TQSwiftTrialPort alloc] initWithEndpoint:nullptr display:nil];
    _entry.keyMap = [KeyCodeMap new];
  }
  return self;
}

- (void)activateServer:(id)sender {
  __attribute__((objc_precise_lifetime)) TQSwiftTrialPort* port = _entry.port;
  if (!port) return;
  port->_currentClient = sender;
  if (port->_endpoint && sender) [SharedLifecycle() activateHost:sender port:port];
}

- (void)deactivateServer:(id)sender {
  __attribute__((objc_precise_lifetime)) TQSwiftTrialPort* port = _entry.port;
  if (!port) return;
  if (port->_currentClient == sender) port->_currentClient = nil;
  if (port->_endpoint && sender) [SharedLifecycle() deactivateHost:sender port:port];
}

- (NSUInteger)recognizedEvents:(id)sender {
  __attribute__((objc_precise_lifetime)) TQSwiftTrialPort* port = _entry.port;
  if (!port || !port->_endpoint) return 0;
  return NSEventMaskKeyDown | (port->_endpoint->SelectionFixture() ? NSEventMaskLeftMouseDown : 0);
}

// Only trialOffer, after Swift's authorization, may write the document.
// Native composition callbacks and selector commands remain unsupported until
// they are routed through Swift. Ordinary key handling follows handleEvent.
- (void)updateComposition {}
- (void)cancelComposition {}
- (void)commitComposition:(id)sender {}
- (void)doCommandBySelector:(SEL)action commandDictionary:(NSDictionary*)parameters {}

- (BOOL)handleEvent:(NSEvent*)event client:(id)sender {
  __attribute__((objc_precise_lifetime)) TQSwiftTrialPort* port = _entry.port;
  if (!port || !port->_endpoint || !sender || !event) return NO;
  TQTrialKeyIntent intent = TQTrialKeyIntentOrdinary;
  TQKeyPacket* packet = TrialKey(_entry.keyMap, event, intent);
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

- (void)setValue:(id)value forTag:(long)tag client:(id)sender {
  __attribute__((objc_precise_lifetime)) TQSwiftTrialPort* port = _entry.port;
  if (port && port->_endpoint && sender && [value isKindOfClass:[NSString class]]) {
    [SharedLifecycle() inputSourceModeIdentifier:(NSString*)value host:sender port:port];
  }
}

@end

namespace {
TQSwiftInputController* MakeOffscreenEntry(TQSwiftTrialPort* port) {
  if (!port) return nil;
  TQSwiftInputController* controller = [TQSwiftInputController new];
  if (controller) {
    controller->_entry.port = port;
    controller->_entry.keyMap = [KeyCodeMap new];
  }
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
             authorizeRead:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorizeRead
                 authorize:(NS_NOESCAPE BOOL (^)(TQTrialObserved*))authorize {
  if (!_trace->armCommit) {
    _trace->capturedEdit = edit;
    _trace->capturedQuery = query;
    return [super trialOffer:edit host:host query:query authorizeRead:authorizeRead authorize:authorize];
  }
  _trace->armCommit = NO;
  _trace->armedOfferResult = [super trialOffer:edit host:host query:query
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
  __attribute__((objc_precise_lifetime)) TQSwiftTrialPort* port =
      controller ? controller->_entry.port : nil;
  if (port && port->_endpoint && client) {
    [SharedLifecycle() candidate:row ticket:ticket host:client port:port];
  }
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
