// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
// Private implementation shared by two separate manual executables only.
#include "mac/swift_input_candidate/Controller.h"
#import <AppKit/AppKit.h>

@protocol TQProbeProtection
@property(nonatomic, readonly) BOOL trialProtected;
@end

// Test-only. A nil server never contacts the installed input services.
@protocol TQProbeRevision <NSObject>
@property(nonatomic, readonly) uint64_t trialRevision;
@end

// Like an IMK proxy, implements the subset of selectors that this manual
// experiment sends. No NSTextView API is used by the bridge or this fake.
@interface TQNoEditorCandidateDrawing : NSObject <TQSwiftCandidateDisplay>
@end
@implementation TQNoEditorCandidateDrawing
- (BOOL)drawWindow:(const mozc::commands::CandidateWindow&)window ticket:(uint64_t)ticket { return NO; }
- (void)hideTicket:(uint64_t)ticket {}
@end

@interface TQProbeText : NSObject <TQProbeProtection, TQProbeRevision, TQSwiftHostEvidence>
@property(nonatomic, readonly) uint64_t trialRevision;
@property(nonatomic, readonly) NSUInteger fieldGetterAttempts;
@property(nonatomic) int probes;
@property(nonatomic) BOOL observeUnderlines;
@property(nonatomic) BOOL protectAfterBodyRead;
@property(nonatomic, readonly) int protectionTransitions;
@property(nonatomic, readonly) int protectedContentReads;
@property(nonatomic, readonly) BOOL underlined;
- (void)seedAroundCaret;
@property(nonatomic, readonly) NSString* body;
@property(nonatomic) NSRange markedRange;
@property(nonatomic) NSRange selectedRange;
@property(nonatomic) BOOL trialProtected;
// This optional check is supplied only by the short-lived signed fixture.
@property(nonatomic, copy) BOOL (^admissionCurrent)(void);
@property(nonatomic, readonly) NSUInteger deniedMutations;
@property(nonatomic) BOOL dropInsert;
@property(nonatomic) int markAttempts;
@property(nonatomic) int insertAttempts;
@property(nonatomic) int returnedInserts;
@property(nonatomic) int verificationReads;
@property(nonatomic) NSRange insertedAt;
@end

@implementation TQProbeText
- (BOOL)titiqProtected {
  ++_fieldGetterAttempts;
  return self.trialProtected || (self.admissionCurrent && !self.admissionCurrent());
}
- (NSNumber*)titiqRevision { ++_fieldGetterAttempts; return @(self.trialRevision); }
@synthesize markedRange = _markedRange;
@synthesize selectedRange = _selectedRange;

- (NSRange)markedRange { ++_fieldGetterAttempts; return _markedRange; }
- (NSRange)selectedRange {
  ++_fieldGetterAttempts;
  if (_trialProtected) ++_protectedContentReads;
  return _selectedRange;
}
- (instancetype)init {
  self = [super init];
  if (self) {
    _body = @"";
    _markedRange = NSMakeRange(NSNotFound, 0);
    _selectedRange = NSMakeRange(0, 0);
  }
  return self;
}

- (void)seedAroundCaret {
  _body = @"前後";
  _selectedRange = NSMakeRange(1, 0);
  ++_trialRevision;
}
- (NSInteger)length {
  ++_fieldGetterAttempts;
  ++_probes;
  if (_trialProtected) ++_protectedContentReads;
  return _body.length;
}
- (NSAttributedString*)attributedSubstringFromRange:(NSRange)range {
  ++_fieldGetterAttempts;
  ++_probes;
  if (_trialProtected) ++_protectedContentReads;
  if (_returnedInserts > 0) ++_verificationReads;
  if (range.location > _body.length || range.length > _body.length - range.location) return nil;
  NSAttributedString* value = [[NSAttributedString alloc] initWithString:[_body substringWithRange:range]];
  if (_protectAfterBodyRead) {
    _protectAfterBodyRead = NO;
    _trialProtected = YES;
    ++_protectionTransitions;
  }
  return value;
}
- (void)requireAdmissionForMutation {
  // The ordinary off-screen harness has no additional admission callback.
  // Report denial as an unknown own-SDK write, not as a successful no-op.
  if (self.admissionCurrent && self.titiqProtected) {
    ++_deniedMutations;
    @throw [NSException exceptionWithName:@"TQOffscreenMutationDenied" reason:nil userInfo:nil];
  }
}
- (void)setMarkedText:(id)value selectionRange:(NSRange)selection replacementRange:(NSRange)range {
  [self requireAdmissionForMutation];
  ++_markAttempts;
  ++_trialRevision;
  NSString* marked = [value isKindOfClass:NSAttributedString.class] ? [value string] : value;
  if (_observeUnderlines) {
    NSAttributedString* styled = [value isKindOfClass:NSAttributedString.class] ? value : nil;
    __block BOOL covered = styled.length > 0;
    [styled enumerateAttribute:NSUnderlineStyleAttributeName inRange:NSMakeRange(0, styled.length)
                      options:0 usingBlock:^(id style, NSRange range, BOOL* stop) {
      if ([style integerValue] == NSUnderlineStyleNone) { covered = NO; *stop = YES; }
    }];
    _underlined = covered;
  }
  _body = [_body stringByReplacingCharactersInRange:range withString:marked];
  _markedRange = NSMakeRange(range.location, marked.length);
  _selectedRange = NSMakeRange(range.location + (selection.location == NSNotFound ?
                                   marked.length : selection.location), selection.length);
}
- (void)insertText:(id)value replacementRange:(NSRange)range {
  [self requireAdmissionForMutation];
  ++_insertAttempts;
  _insertedAt = range;
  if (!_dropInsert) {
    ++_trialRevision;
    _body = [_body stringByReplacingCharactersInRange:range withString:value];
    _markedRange = NSMakeRange(NSNotFound, 0);
    _selectedRange = NSMakeRange(range.location + [value length], 0);
  }
  ++_returnedInserts;
}
@end

namespace {
BOOL Key(IMKInputController* entry, TQProbeText* client, unsigned short code, NSString* chars) {
  return [entry handleEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
      modifierFlags:0 timestamp:0 windowNumber:0 context:nil characters:chars
      charactersIgnoringModifiers:chars isARepeat:NO keyCode:code] client:client];
}

struct OwnApplicationPolicy {
  bool initialized = false, setter_called = false, setter_accepted = false;
  NSInteger before = -1, after = -1;
  bool Confirmed() const {
    if (!initialized || after != NSApplicationActivationPolicyProhibited) return false;
    if (before == NSApplicationActivationPolicyProhibited) return !setter_called;
    return setter_called && setter_accepted;
  }
};

OwnApplicationPolicy ProbeOwnApplicationPolicy() {
  OwnApplicationPolicy facts;
  NSApplication* app = [NSApplication sharedApplication];
  facts.initialized = app != nil;
  if (!facts.initialized) return facts;
  facts.before = app.activationPolicy;
  if (facts.before == NSApplicationActivationPolicyProhibited) {
    facts.after = app.activationPolicy;
    return facts;
  }
  if (facts.before != NSApplicationActivationPolicyRegular &&
      facts.before != NSApplicationActivationPolicyAccessory) return facts;
  facts.setter_called = true;
  facts.setter_accepted = [app setActivationPolicy:NSApplicationActivationPolicyProhibited];
  facts.after = app.activationPolicy;
  return facts;
}

}  // namespace
