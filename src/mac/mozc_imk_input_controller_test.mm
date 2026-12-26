// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#import "mac/mozc_imk_input_controller.h"

#import <Cocoa/Cocoa.h>
#import <Foundation/Foundation.h>

#import "mac/KeyCodeMap.h"
#import "mac/split_mark.h"
#import "mac/textedit_trace_fixture.h"

#include <objc/objc-class.h>

#include <array>
#include <cstdlib>
#include <initializer_list>
#include <memory>
#include <optional>
#include <string>
#include <utility>

#include "absl/container/flat_hash_map.h"
#include "absl/log/log.h"
#include "base/const.h"
#include "base/mac/mac_process.h"
#include "base/mac/mac_process_testing.h"
#include "base/mac/mac_util.h"
#include "client/client_mock.h"
#include "protocol/candidate_window.pb.h"
#include "renderer/renderer_interface.h"
#include "testing/gmock.h"
#include "testing/gunit.h"

@interface MockIMKServer : NSObject <ServerCallback> {
  // The controller which accepts user's clicks
  __weak id<ControllerCallback> expectedController_;
  int setCurrentController_count_;
}
@property(readwrite, weak) id<ControllerCallback> expectedController;
@end

@implementation MockIMKServer
@synthesize expectedController = expectedController_;

- (MockIMKServer *)init {
  self = [super init];
  expectedController_ = nil;
  setCurrentController_count_ = 0;
  return self;
}

- (void)sendData:(NSData *)data {
  // Do nothing
}
- (void)outputResult:(NSData *)data {
  // Do nothing
}

- (void)setCurrentController:(id<ControllerCallback>)controller {
  EXPECT_EQ(controller, expectedController_);
  ++setCurrentController_count_;
}
@end

@interface MockClient : NSObject {
  __weak NSString *bundleIdentifier;
  NSRect expectedCursor;
  NSRange expectedRange;
  NSDictionary *expectedAttributes;
  int lastCharacterIndex_;
  NSRange lastMarkedSelectionRange_;
  std::string selectedMode_;
  NSString *insertedText_;
  NSString *overriddenLayout_;
  NSAttributedString *attributedString_;
  absl::flat_hash_map<std::string, int> counters_;
}
@property(nonatomic, weak) NSString *bundleIdentifier;
@property(readwrite, assign) NSRect expectedCursor;
@property(readwrite) NSDictionary *expectedAttributes;
@property(readwrite, assign) NSRange expectedRange;
@property(nonatomic) NSUInteger wrapAt;
// When not 0, each character index is this far right of the one before it.
@property(nonatomic) CGFloat characterAdvance;
// When not 0, that many characters are on a line; the next ones are on the
// line below it.
@property(nonatomic) int charactersPerLine;
@property(readonly) int lastCharacterIndex;
@property(readonly) NSRange lastMarkedSelectionRange;
@property(nonatomic, readonly) NSRange lastMarkedReplacementRange;
@property(nonatomic, readonly) NSRange lastInsertedReplacementRange;
// When a document is supplied, apply edits as an IMK client would.
@property(nonatomic, copy) NSString *document;
@property(nonatomic) NSRange documentMarkedRange;
@property(nonatomic) NSUInteger moveBackAfterInsert;
@property(readonly) std::string selectedMode;
@property(readonly) NSString *insertedText;
@property(readonly) NSString *overriddenLayout;
// As web views do (Safari, Chrome, VS Code): the document length is 0.
@property(nonatomic) BOOL answersZeroLength;
// As Chrome does: text is answered from a copy, which has no marked text.
@property(nonatomic, copy) NSString *copiedText;
// As Chrome does: a mark that ended is still reported, until the next write.
@property(nonatomic) NSRange endedMarkedRange;
// When not 0, as Chromium does: a range longer than this many UTF-16 units
// gives nil.
@property(nonatomic) NSUInteger readLimit;
// Reading text raises an exception.
@property(nonatomic) BOOL throwsOnRead;
// Reading text gives nil.
@property(nonatomic) BOOL readsNil;
@property(nonatomic) BOOL refuseMark;
@property(nonatomic) BOOL refuseInsert;
@property(nonatomic) BOOL ignoresReplacementRange;
@property(nonatomic) BOOL claimsReplacementSupport;
@property(nonatomic) BOOL ignoresEmptyInsert;
@property(nonatomic) BOOL hideMarkedRange;
@property(nonatomic) BOOL hideSelection;
@property(nonatomic) BOOL markAtCaret;
@property(nonatomic) BOOL reportMarkAtEnd;
// IMK can reenter the controller while it waits for the application to reply.
@property(nonatomic, weak) MozcImkInputController *deactivateOnRead;
@property(nonatomic, copy) void (^onPositionRead)(void);
@property(nonatomic, copy) void (^onBundleRead)(void);
@property(nonatomic, copy) void (^onSelectionRead)(void);
@property(nonatomic, copy) void (^onMarkedRange)(void);
@property(nonatomic, copy) void (^onLengthRead)(void);
@property(nonatomic, copy) void (^beforeMark)(void);
@property(nonatomic, copy) void (^afterMark)(void);
@property(nonatomic, copy) void (^afterInsert)(void);
@property(nonatomic, copy) void (^onTextRead)(void);
@property(nonatomic, copy) void (^onSelectMode)(void);
@end

@implementation MockClient
@synthesize bundleIdentifier;
@synthesize expectedCursor;
@synthesize expectedAttributes;
@synthesize expectedRange;
@synthesize lastCharacterIndex = lastCharacterIndex_;
@synthesize lastMarkedSelectionRange = lastMarkedSelectionRange_;
@synthesize selectedMode = selectedMode_;
@synthesize insertedText = insertedText_;
@synthesize overriddenLayout = overriddenLayout_;

- (MockClient *)init {
  self = [super init];
  self.bundleIdentifier = @"com.google.exampleBundle";
  expectedRange = NSMakeRange(NSNotFound, NSNotFound);
  lastCharacterIndex_ = NSNotFound;
  lastMarkedSelectionRange_ = NSMakeRange(NSNotFound, NSNotFound);
  _endedMarkedRange = NSMakeRange(NSNotFound, 0);
  return self;
}

- (void)dealloc {
}

- (int)getCounter:(const char *)selector {
  return counters_[selector];
}

- (NSString *)bundleIdentifier {
  if (self.onBundleRead) self.onBundleRead();
  return bundleIdentifier;
}

- (NSConnection *)connectionForProxy {
  return nil;
}

- (NSDictionary *)attributesForCharacterIndex:(int)index lineHeightRectangle:(NSRect *)rect {
  counters_["attributesForCharacterIndex:lineHeightRectangle:"]++;
  counters_[std::string("attributesForCharacterIndex:") +
            std::to_string(index)]++;
  lastCharacterIndex_ = index;
  *rect = expectedCursor;
  if (self.onPositionRead) {
    NSDictionary *attributes = expectedAttributes;
    self.onPositionRead();
    return attributes;
  }
  if (self.characterAdvance != 0) {
    const NSPoint first = [expectedAttributes[@"IMKBaseline"] pointValue];
    const int per_line = self.charactersPerLine;
    const int column = per_line ? index % per_line : index, row = per_line ? index / per_line : 0;
    return @{
      @"IMKBaseline" :
          [NSValue valueWithPoint:NSMakePoint(first.x + column * self.characterAdvance,
                                              first.y + row * NSHeight(expectedCursor))]
    };
  }
  return expectedAttributes;
}

- (BOOL)supportsProperty:(TSMDocumentPropertyTag)property {
  return property == kTSMDocumentSupportDocumentAccessPropertyTag &&
         (!self.ignoresReplacementRange || self.claimsReplacementSupport);
}

- (NSRange)selectedRange {
  counters_["selectedRange"]++;
  if (self.onSelectionRead) self.onSelectionRead();
  if (self.hideSelection) return NSMakeRange(NSNotFound, NSNotFound);
  return expectedRange;
}

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actual {
  ++counters_["firstRectForCharacterRange"];
  ++counters_[std::string("rect:") + std::to_string(range.location) + ":" +
              std::to_string(range.length)];
  if (actual) {
    *actual = range;
    if (range.location < self.wrapAt && self.wrapAt < NSMaxRange(range)) {
      actual->length = self.wrapAt - range.location;
    }
  }
  return self.wrapAt && range.location >= self.wrapAt ? NSOffsetRect(expectedCursor, -10, -20)
                                                      : expectedCursor;
}

- (NSRange)markedRange {
  counters_["markedRange"]++;
  if (self.onMarkedRange) self.onMarkedRange();
  if (self.reportMarkAtEnd && self.documentMarkedRange.length) {
    return NSMakeRange(NSMaxRange(self.documentMarkedRange), self.documentMarkedRange.length);
  }
  if (self.markAtCaret) return NSMakeRange(expectedRange.location, self.documentMarkedRange.length);
  if (self.hideMarkedRange) return NSMakeRange(NSNotFound, NSNotFound);
  if (self.endedMarkedRange.length) return self.endedMarkedRange;
  if (self.document != nil) {
    return self.documentMarkedRange;
  }
  return expectedRange;
}

- (void)selectInputMode:(NSString *)mode {
  counters_["selectInputMode:"]++;
  selectedMode_.assign([mode UTF8String]);
  if (self.onSelectMode) self.onSelectMode();
}

- (void)setAttributedString:(NSAttributedString *)newString {
  attributedString_ = [newString copy];
}

- (void)setDocument:(NSString *)document {
  _document = [document copy];
  [self setAttributedString:[[NSAttributedString alloc] initWithString:document]];
}

- (NSInteger)length {
  counters_["length"]++;
  if (self.onLengthRead) self.onLengthRead();
  return self.answersZeroLength ? 0 : [attributedString_ length];
}

- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
  counters_["attributedSubstringFromRange:"]++;
  counters_[std::string("attributedSubstringFromRange:") +
            std::to_string(range.location) + ":" +
            std::to_string(range.length)]++;
  if (self.throwsOnRead) {
    [NSException raise:NSRangeException format:@"test"];
  }
  // Even a rejected range can change input protection before a shorter retry.
  if (self.onTextRead) self.onTextRead();
  if (self.readsNil || (self.readLimit != 0 && range.length > self.readLimit)) {
    return nil;
  }
  [self.deactivateOnRead deactivateServer:self];
  if (self.copiedText) {
    return NSMaxRange(range) > self.copiedText.length
               ? nil
               : [[NSAttributedString alloc]
                     initWithString:[self.copiedText substringWithRange:range]];
  }
  return [attributedString_ attributedSubstringFromRange:range];
}

- (void)replaceText:(NSString *)text range:(NSRange)range marked:(BOOL)marked {
  if (self.document == nil) {
    return;
  }
  self.endedMarkedRange = NSMakeRange(NSNotFound, 0);
  if (range.location == NSNotFound) {
    range = self.documentMarkedRange.length ? self.documentMarkedRange : expectedRange;
  }
  ASSERT_LE(range.location, self.document.length);
  ASSERT_LE(range.length, self.document.length - range.location);
  self.document = [self.document stringByReplacingCharactersInRange:range withString:text];
  self.documentMarkedRange = marked && text.length ? NSMakeRange(range.location, text.length)
                                                  : NSMakeRange(NSNotFound, 0);
  expectedRange = NSMakeRange(range.location + text.length, 0);
  if (!marked) {
    ASSERT_LE(self.moveBackAfterInsert, text.length);
    expectedRange.location -= self.moveBackAfterInsert;
    self.moveBackAfterInsert = 0;
  }
}

- (void)setMarkedText:(id)string
       selectionRange:(NSRange)selectionRange
     replacementRange:(NSRange)replacementRange {
  counters_["setMarkedText:selectionRange:replacementRange:"]++;
  lastMarkedSelectionRange_ = selectionRange;
  _lastMarkedReplacementRange = replacementRange;
  if (self.document != nil && !self.refuseMark) {
    if (self.beforeMark) self.beforeMark();
    if (self.ignoresReplacementRange) replacementRange = NSMakeRange(NSNotFound, 0);
    [self replaceText:[string string] range:replacementRange marked:YES];
    if (self.afterMark) self.afterMark();
  }
}

- (void)insertText:(NSString *)result replacementRange:(NSRange)range {
  counters_["insertText:replacementRange:"]++;
  _lastInsertedReplacementRange = range;
  insertedText_ = result;
  if (self.ignoresEmptyInsert && !result.length) return;
  if (self.ignoresReplacementRange) range = NSMakeRange(NSNotFound, 0);
  if (!self.refuseInsert) [self replaceText:result range:range marked:NO];
  if (self.afterInsert) self.afterInsert();
}

- (void)overrideKeyboardWithKeyboardNamed:(NSString *)newLayout {
  counters_["overrideKeyboardWithKeyboardNamed:"]++;
  overriddenLayout_ = newLayout;
}
@end

@interface EditBoundaryProbe : MozcImkInputController
@property(nonatomic, strong) NSMutableString *trace;
@property(nonatomic, weak) id mismatchingClient;
@property(nonatomic) NSUInteger mismatchAfterClientCalls;
@property(nonatomic) BOOL returnedMismatch;
@end

@implementation EditBoundaryProbe
- (id)client {
  id client = [super client];
  [self.trace appendString:@"Q"];
  if (self.mismatchAfterClientCalls && --_mismatchAfterClientCalls == 0) {
    self.returnedMismatch = YES;
    [self.trace appendString:@"X"];
    return self.mismatchingClient;
  }
  return client;
}
@end

@interface ToolResultProbe : MozcImkInputController
@property(nonatomic, strong) NSMutableString *events;
@property(nonatomic) NSUInteger callbackQuery;
@property(nonatomic, copy) void (^onClientQuery)(void);
@end

@implementation ToolResultProbe
- (id)client {
  id client = [super client];
  [self.events appendString:@"Q"];
  if (self.onClientQuery && --_callbackQuery == 0) {
    void (^callback)(void) = self.onClientQuery;
    self.onClientQuery = nil;
    [self.events appendString:@"["];
    callback();
    [self.events appendString:@"]"];
  }
  return client;
}
@end

@interface ToolResultDocument : MockClient
@property(nonatomic, strong) NSMutableString *events;
@property(nonatomic) BOOL otherField;
@end

@implementation ToolResultDocument
- (void)insertText:(NSString *)result replacementRange:(NSRange)range {
  [self.events appendString:self.otherField ? @"i" : @"I"];
  [super insertText:result replacementRange:range];
}
- (void)setMarkedText:(id)value selectionRange:(NSRange)selection replacementRange:(NSRange)range {
  [self.events appendString:self.otherField ? @"m" : @"M"];
  [super setMarkedText:value selectionRange:selection replacementRange:range];
}
@end

namespace mozc {
namespace {

using ::testing::_;
using ::testing::DoAll;
using ::testing::InSequence;
using ::testing::Mock;
using ::testing::NotNull;
using ::testing::Return;
using ::testing::SaveArg;
using ::testing::SetArgPointee;

MATCHER_P(HasSpecialKey, key, "") { return arg.has_special_key() && arg.special_key() == key; }
MATCHER_P(Type, type, "") { return arg.type() == type; }
MATCHER_P(CompositionMode, mode, "") { return arg.composition_mode() == mode; }
MATCHER_P(Text, text, "") { return arg.text() == text; }


class MockRenderer : public renderer::RendererInterface {
 public:
  MockRenderer() : Activate_counter_(0), IsAvailable_counter_(0), ExecCommand_counter_(0) {}

  bool Activate() override {
    Activate_counter_++;
    return true;
  }
  int counter_Activate() const { return Activate_counter_; }

  bool ExecCommand(const commands::RendererCommand &command) override {
    ExecCommand_counter_++;
    called_command_ = command;
    return true;
  }
  int counter_ExecCommand() const { return ExecCommand_counter_; }
  const commands::RendererCommand &CalledCommand() const { return called_command_; }

  bool IsAvailable() const override {
    IsAvailable_counter_++;
    return true;
  }
  int counter_IsAvailable() const { return IsAvailable_counter_; }

#undef MockMethod

 private:
  int Activate_counter_;
  mutable int IsAvailable_counter_;
  int ExecCommand_counter_;
  commands::RendererCommand called_command_;
};

class MozcImkInputControllerTest : public testing::Test {
 protected:
  void SetUp() override {
    mock_server_ = [[MockIMKServer alloc] init];
    mock_client_ = [[MockClient alloc] init];

    SetUpController();
  }

  void TearDown() override {
    [controller_ setMozcClient:std::unique_ptr<mozc::client::ClientMock>()];
    [controller_ setRenderer:std::unique_ptr<MockRenderer>()];
    mock_renderer_ = nullptr;
    mock_mozc_client_ = nullptr;
    mock_server_ = nil;
    mock_client_ = nil;
    controller_ = nil;
  }

  void SetUpController() {
    // Initialize MozcImkInputController for testing by setting initWithServer to nil.
    controller_ = [[MozcImkInputController alloc] initWithServer:nil
                                                        delegate:nil
                                                          client:mock_client_];
    mock_server_.expectedController = controller_;
    auto mock_mozc_client = std::make_unique<mozc::client::ClientMock>();
    mock_mozc_client_ = mock_mozc_client.get();
    [controller_ setMozcClient:std::move(mock_mozc_client)];
    auto mock_renderer = std::make_unique<MockRenderer>();
    mock_renderer_ = mock_renderer.get();
    [controller_ setRenderer:std::move(mock_renderer)];
    [controller_ activateServer:mock_client_];
  }

  void ResetClientBundleIdentifier(NSString *new_bundle_id) {
    controller_ = nil;
    mock_client_.bundleIdentifier = new_bundle_id;
    SetUpController();
  }

  void SetDocument(NSString *text, NSRange selection) {
    mock_client_.document = text;
    mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
    mock_client_.expectedRange = selection;
  }

  void PressKana(NSTimeInterval time);
  void StartReadingBeforeFocusChange(bool live, bool list);
  void StartInChrome(bool live, NSString *head, const char *word, NSString *tail);
  void LeaveChromeAndReturn(bool copied);
  void CheckDeclinedUndo(std::initializer_list<NSTimeInterval> times, int attempts);
  void FailReturnAsProtectionStarts(MockClient *client, NSRange moved = NSMakeRange(NSNotFound, 0));
  void InterruptRecovery(bool live, NSRange moved = NSMakeRange(NSNotFound, 0),
                         bool show_candidate = false);

  void ReconvertSelection() {
    commands::SessionCommand command;
    command.set_type(commands::SessionCommand::CONVERT_REVERSE);
    [controller_ invokeReconvert:&command client:mock_client_];
  }

  void ExpectNextCommitAtEnd(NSString *text) {
    EXPECT_TRUE([mock_client_.document isEqualToString:text]);
    mock_client_.expectedRange = NSMakeRange(text.length, 0);
    [controller_ commitText:"う" client:mock_client_];
    EXPECT_EQ(mock_client_.lastInsertedReplacementRange.location, NSNotFound);
    EXPECT_TRUE([mock_client_.document isEqualToString:[text stringByAppendingString:@"う"]]);
  }

  commands::Output CommitWithUndoId(NSString *text, int cursor_offset = 0) {
    commands::Output commit;
    commit.set_consumed(true);
    commit.mutable_result()->set_type(commands::Result::STRING);
    commit.mutable_result()->set_value(text.UTF8String);
    commit.mutable_result()->set_cursor_offset(cursor_offset);
    commit.mutable_result()->set_undo_id(++last_undo_id_);
    return commit;
  }

  void CommitForUndo(NSString *text, NSString *prefix = @"", NSString *suffix = @"",
                     int cursor_offset = 0, NSUInteger move_back_utf16 = 0,
                     const commands::Preedit *reading = nullptr) {
    SetDocument([prefix stringByAppendingString:suffix], NSMakeRange(prefix.length, 0));
    if (reading != nullptr) {
      [controller_ updateComposedString:reading];
    }
    mock_client_.moveBackAfterInsert = move_back_utf16;
    const auto commit = CommitWithUndoId(text, cursor_offset);
    [controller_ processOutput:&commit client:mock_client_];
    NSString *expected = [NSString stringWithFormat:@"%@%@%@", prefix, text, suffix];
    EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
  }

  void ExpectUndoRequest(const commands::SessionCommand &request) {
    EXPECT_TRUE(request.has_undo_id());
    EXPECT_EQ(request.undo_id(), last_undo_id_);
    EXPECT_FALSE(request.has_text());
  }

  void ExpectSuccessfulUndo(const commands::Output &undo) {
    InSequence ordered;
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
        .WillOnce([this, undo](const auto &request, const auto &, commands::Output *output) {
          ExpectUndoRequest(request);
          EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
          *output = undo;
          return true;
        });
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::UNDO), _, NotNull()))
        .WillOnce([this, undo](const auto &request, const auto &, commands::Output *output) {
          ExpectUndoRequest(request);
          EXPECT_NE(mock_client_.documentMarkedRange.location, NSNotFound);
          *output = undo;
          return true;
        });
  }

  static commands::Output PreeditOutput(const char *text, int length) {
    commands::Output output;
    output.set_consumed(true);
    output.mutable_preedit()->set_cursor(length);
    auto *segment = output.mutable_preedit()->add_segment();
    segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
    segment->set_value(text);
    segment->set_value_length(length);
    return output;
  }

  static commands::Output UndoOutput(int offset, int length) {
    commands::Output output = PreeditOutput("よみ", 2);
    output.mutable_deletion_range()->set_offset(offset);
    output.mutable_deletion_range()->set_length(length);
    return output;
  }

  client::ClientMock *mock_mozc_client_;
  MockClient *mock_client_;
  const MockRenderer *mock_renderer_;

  MozcImkInputController *controller_;

 private:
  uint64_t last_undo_id_ = 0xfedcba9876543210ULL;
  MockIMKServer *mock_server_;
};

#ifndef TITIQ_TEXTEDIT_STRESS_TEST
// The attributes the controller gives a run of marked text: those of
// markForStyle with the underline in a color that follows light and dark.
NSDictionary *Marked(MozcImkInputController *controller, NSInteger style) {
  NSMutableDictionary *result =
      [[controller markForStyle:style atRange:NSMakeRange(NSNotFound, 0)] mutableCopy];
  result[NSUnderlineColorAttributeName] = style == kTSMHiliteSelectedConvertedText
                                              ? NSColor.textColor
                                              : NSColor.tertiaryLabelColor;
  return result;
}

// Because preedit has NSMarkedClauseSegment attribute which has to
// change for each call of creating preedit, we can't use simple
// isEqualToAttributedString method.
bool ComparePreedit(NSAttributedString *expected, NSAttributedString *actual) {
  if ([expected length] != [actual length]) {
    LOG(ERROR) << "length is different";
    return false;
  }

  if (![[expected string] isEqualToString:[actual string]]) {
    LOG(ERROR) << "content string is different";
    return false;
  }

  // Check the attributes
  int cursor = 0;
  NSSet<NSAttributedStringKey> *knownAttributeNames =
      [NSSet setWithObjects:NSUnderlineStyleAttributeName, NSUnderlineColorAttributeName,
                            NSMarkedClauseSegmentAttributeName, nil];
  while (cursor < [expected length]) {
    NSRange expectedRange = NSMakeRange(NSNotFound, NSNotFound);
    NSRange actualRange = NSMakeRange(NSNotFound, NSNotFound);
    NSDictionary<NSAttributedStringKey, id> *expectedAttributes =
        [expected attributesAtIndex:cursor effectiveRange:&expectedRange];
    NSDictionary<NSAttributedStringKey, id> *actualAttributes =
        [actual attributesAtIndex:cursor effectiveRange:&actualRange];
    // false if attribute over different range.
    if (expectedRange.location != actualRange.location ||
        expectedRange.length != actualRange.length) {
      LOG(ERROR) << "range is different";
      return false;
    }

    // Check attributes for underlines
    NSNumber *expectedUnderlineStyle =
        [expectedAttributes valueForKey:NSUnderlineStyleAttributeName];
    NSNumber *actualUnderlineStyle = [actualAttributes valueForKey:NSUnderlineStyleAttributeName];
    if (![expectedUnderlineStyle isEqualToNumber:actualUnderlineStyle] ||
        actualUnderlineStyle == nil) {
      LOG(ERROR) << "underline style is different at range (" << expectedRange.location << ", "
                 << expectedRange.length << ")";
      return false;
    }
    NSColor *expectedUnderlineColor =
        [expectedAttributes valueForKey:NSUnderlineColorAttributeName];
    NSColor *actualUnderlineColor = [actualAttributes valueForKey:NSUnderlineColorAttributeName];
    if (![[NSString stringWithFormat:@"%@", expectedUnderlineColor]
            isEqualToString:[NSString stringWithFormat:@"%@", actualUnderlineColor]]) {
      LOG(ERROR) << "underline color is different at range (" << expectedRange.location << ", "
                 << expectedRange.length << ")";
      return false;
    }

    // Check if it contains unknown attributes
    for (NSString *key in [expectedAttributes keyEnumerator]) {
      if (![knownAttributeNames containsObject:key]) {
        LOG(ERROR) << "expected value contains an unknown key: " << [key UTF8String];
        return false;
      }
    }
    for (NSString *key in [actualAttributes keyEnumerator]) {
      if (![knownAttributeNames containsObject:key]) {
        LOG(ERROR) << "actual value contains an unknown key: " << [key UTF8String];
        return false;
      }
    }
    cursor += expectedRange.length;
  }

  // true if it passes every check
  return true;
}

#endif  // TITIQ_TEXTEDIT_STRESS_TEST

BOOL SendKeyEvent(unsigned short keyCode, MozcImkInputController *controller, MockClient *client,
                  NSString *characters = @" ",
                  NSTimeInterval timestamp = NSProcessInfo.processInfo.systemUptime) {
  NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                    location:NSZeroPoint
                               modifierFlags:0
                                   timestamp:timestamp
                                windowNumber:0
                                     context:nil
                                  characters:characters
                 charactersIgnoringModifiers:characters
                                   isARepeat:NO
                                     keyCode:keyCode];
  return [controller handleEvent:event client:client];
}

#ifndef TITIQ_TEXTEDIT_STRESS_TEST
void MozcImkInputControllerTest::PressKana(NSTimeInterval time) {
  EXPECT_TRUE(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_, @" ", time));
}

void MozcImkInputControllerTest::CheckDeclinedUndo(std::initializer_list<NSTimeInterval> times,
                                                 int attempts) {
  controller_.mode = commands::HIRAGANA;
  CommitForUndo(@"日");
  // Without a usable preview, no pair was consumed. Each further quick
  // press can try again while the same commit is still eligible.
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  if (attempts > 0) {
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
        .Times(attempts)
        .WillRepeatedly(Return(true));
  }
  for (NSTimeInterval time : times) PressKana(time);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"日"]);
  EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
}

NSEvent *LeftClick() {
  return [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                            location:NSZeroPoint
                       modifierFlags:0
                           timestamp:0
                        windowNumber:0
                             context:nil
                         eventNumber:0
                          clickCount:1
                            pressure:1];
}

TEST_F(MozcImkInputControllerTest, UpdateComposedString) {
  // If preedit is nullptr, it still calls setMarkedText, with an empty string.
  NSMutableAttributedString *expected = [[NSMutableAttributedString alloc] initWithString:@""];
  [controller_ updateComposedString:nullptr];
  EXPECT_TRUE([expected isEqualToAttributedString:[controller_ composedString:nil]]);

  // If preedit has some data, it returns a data with highlighting information
  commands::Preedit preedit;
  commands::Preedit::Segment *new_segment = preedit.add_segment();
  // UNDERLINE segment
  new_segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
  new_segment->set_value("a");
  new_segment->set_value_length(1);
  new_segment = preedit.add_segment();
  // Second segment is HIGHLIGHT
  new_segment->set_annotation(commands::Preedit::Segment::HIGHLIGHT);
  new_segment->set_value("bc");
  new_segment->set_value_length(2);
  // Third segment is NONE annotation but it seems same as UNDERLINE
  // at this time
  new_segment = preedit.add_segment();
  new_segment->set_annotation(commands::Preedit::Segment::NONE);
  new_segment->set_value("def");
  new_segment->set_value_length(2);

  NSDictionary *highlightAttributes = Marked(controller_, kTSMHiliteSelectedConvertedText);
  NSDictionary *underlineAttributes = Marked(controller_, kTSMHiliteConvertedText);
  expected = [[NSMutableAttributedString alloc] initWithString:@"abcdef"];
  [expected addAttributes:underlineAttributes range:NSMakeRange(0, 1)];
  [expected addAttributes:highlightAttributes range:NSMakeRange(1, 2)];
  [expected addAttributes:underlineAttributes range:NSMakeRange(3, 3)];
  [controller_ updateComposedString:&preedit];
  NSAttributedString *actual = [controller_ composedString:nil];
  EXPECT_TRUE(ComparePreedit(expected, actual))
      << [[NSString stringWithFormat:@"expected:%@ actual:%@", expected, actual] UTF8String];
}

TEST_F(MozcImkInputControllerTest, ExplicitConversionPreservesFocusedClauseCursor) {
  commands::Preedit preedit;
  preedit.set_cursor(4);

  commands::Preedit::Segment *segment = preedit.add_segment();
  segment->set_annotation(commands::Preedit::Segment::HIGHLIGHT);
  segment->set_value("どういう");
  segment->set_value_length(4);

  segment = preedit.add_segment();
  segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
  segment->set_value("こと");
  segment->set_value_length(2);

  [controller_ updateComposedString:&preedit];

  EXPECT_TRUE(NSEqualRanges(mock_client_.lastMarkedSelectionRange, NSMakeRange(4, 0)));
  NSDictionary *highlightAttributes =
      Marked(controller_, kTSMHiliteSelectedConvertedText);
  NSDictionary *underlineAttributes =
      Marked(controller_, kTSMHiliteConvertedText);
  NSMutableAttributedString *expected =
      [[NSMutableAttributedString alloc] initWithString:@"どういうこと"];
  [expected addAttributes:highlightAttributes range:NSMakeRange(0, 4)];
  [expected addAttributes:underlineAttributes range:NSMakeRange(4, 2)];
  NSAttributedString *actual = [controller_ composedString:nil];
  EXPECT_TRUE(ComparePreedit(expected, actual))
      << [[NSString stringWithFormat:@"expected:%@ actual:%@", expected, actual] UTF8String];
}

TEST_F(MozcImkInputControllerTest,
       LiveConversionUsesUnfocusedTextAndUnspecifiedSelection) {
  commands::Preedit preedit;
  preedit.set_cursor(4);

  commands::Preedit::Segment *segment = preedit.add_segment();
  segment->set_annotation(commands::Preedit::Segment::HIGHLIGHT);
  segment->set_value("どういう");
  segment->set_value_length(4);

  segment = preedit.add_segment();
  segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
  segment->set_value("こと");
  segment->set_value_length(2);

  [controller_ updateComposedString:&preedit liveConversion:true];

  EXPECT_TRUE(NSEqualRanges(mock_client_.lastMarkedSelectionRange,
                            NSMakeRange(NSNotFound, 0)));
  NSAttributedString *actual = [controller_ composedString:nil];
  EXPECT_EQ([actual length], 6);
  // The whole live text has the thin underline: no focused clause, but not
  // taken for committed text either.
  NSDictionary *thin =
      Marked(controller_, kTSMHiliteConvertedText);
  NSMutableAttributedString *expected =
      [[NSMutableAttributedString alloc] initWithString:@"どういうこと"];
  [expected addAttributes:thin range:NSMakeRange(0, 4)];
  [expected addAttributes:thin range:NSMakeRange(4, 2)];
  EXPECT_TRUE(ComparePreedit(expected, actual));
  EXPECT_EQ([mock_client_ getCounter:"attributesForCharacterIndex:lineHeightRectangle:"], 0);
}

TEST_F(MozcImkInputControllerTest, ProcessOutputAppliesLiveConversionPresentation) {
  commands::Output output;
  output.set_consumed(true);
  output.set_live_conversion(true);
  commands::Preedit *preedit = output.mutable_preedit();
  preedit->set_cursor(1);
  commands::Preedit::Segment *segment = preedit->add_segment();
  segment->set_annotation(commands::Preedit::Segment::HIGHLIGHT);
  segment->set_value("愛");
  segment->set_value_length(1);

  [controller_ processOutput:&output client:mock_client_];

  EXPECT_TRUE(NSEqualRanges(mock_client_.lastMarkedSelectionRange,
                            NSMakeRange(NSNotFound, 0)));
  NSAttributedString *actual = [controller_ composedString:nil];
  NSMutableAttributedString *expected = [[NSMutableAttributedString alloc] initWithString:@"愛"];
  [expected addAttributes:Marked(controller_, kTSMHiliteConvertedText)
                    range:NSMakeRange(0, 1)];
  EXPECT_TRUE(ComparePreedit(expected, actual));
}

TEST_F(MozcImkInputControllerTest, CompositionConvertsCodePointCursorToUtf16) {
  commands::Preedit preedit;
  preedit.set_cursor(1);

  commands::Preedit::Segment *segment = preedit.add_segment();
  segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
  segment->set_value("😀あ");
  segment->set_value_length(2);

  [controller_ updateComposedString:&preedit];

  EXPECT_TRUE(NSEqualRanges(mock_client_.lastMarkedSelectionRange, NSMakeRange(2, 0)));
}

TEST_F(MozcImkInputControllerTest, LiveConversionUsesDisplayedValueWithoutClauseFocus) {
  commands::Preedit preedit;
  preedit.set_cursor(2);

  commands::Preedit::Segment *segment = preedit.add_segment();
  segment->set_annotation(commands::Preedit::Segment::HIGHLIGHT);
  segment->set_key("あい");
  segment->set_value("愛");
  segment->set_value_length(1);

  [controller_ updateComposedString:&preedit liveConversion:true];

  EXPECT_TRUE(NSEqualRanges(mock_client_.lastMarkedSelectionRange,
                            NSMakeRange(NSNotFound, 0)));
  NSAttributedString *actual = [controller_ composedString:nil];
  EXPECT_TRUE([[actual string] isEqualToString:@"愛"]);
  NSMutableAttributedString *expected = [[NSMutableAttributedString alloc] initWithString:@"愛"];
  [expected addAttributes:Marked(controller_, kTSMHiliteConvertedText)
                    range:NSMakeRange(0, 1)];
  EXPECT_TRUE(ComparePreedit(expected, actual));
}

TEST_F(MozcImkInputControllerTest, ExplicitCompositionRestoresSpecifiedSelectionAfterLiveConversion) {
  commands::Preedit live_preedit;
  live_preedit.set_cursor(1);
  commands::Preedit::Segment *segment = live_preedit.add_segment();
  segment->set_annotation(commands::Preedit::Segment::HIGHLIGHT);
  segment->set_value("愛");
  segment->set_value_length(1);
  [controller_ updateComposedString:&live_preedit liveConversion:true];
  ASSERT_TRUE(NSEqualRanges(mock_client_.lastMarkedSelectionRange,
                            NSMakeRange(NSNotFound, 0)));

  commands::Preedit composition;
  composition.set_cursor(1);
  segment = composition.add_segment();
  segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
  segment->set_value("あ");
  segment->set_value_length(1);
  [controller_ updateComposedString:&composition];

  EXPECT_TRUE(NSEqualRanges(mock_client_.lastMarkedSelectionRange, NSMakeRange(1, 0)));
}

commands::Output FocusedCandidate(const char *value) {
  commands::Output output;
  auto *window = output.mutable_candidate_window();
  window->set_category(commands::CONVERSION);
  window->set_focused_index(0);
  window->set_size(1);
  auto *candidate = window->add_candidate();
  candidate->set_index(0);
  candidate->set_value(value);
  return output;
}

void SetCandidatePosition(MockClient *client, int left) {
  client.expectedCursor = NSMakeRect(left, 50, 1, 10);
  client.expectedAttributes = @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(left, 718)]};
}

void RunCandidateUpdates() {
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
}

void ExpectCandidate(const MockRenderer *renderer, const char *value, int left) {
  const auto &shown = renderer->CalledCommand();
  EXPECT_TRUE(shown.visible());
  EXPECT_EQ(shown.preedit_rectangle().left(), left);
  ASSERT_EQ(shown.output().candidate_window().candidate_size(), 1);
  EXPECT_EQ(shown.output().candidate_window().candidate(0).value(), value);
}

MozcImkInputController *OtherController(MockClient *other) {
  MozcImkInputController *second =
      [[MozcImkInputController alloc] initWithServer:nil delegate:nil client:other];
  [second setMozcClient:std::make_unique<client::ClientMock>()];
  [second setRenderer:std::make_unique<MockRenderer>()];
  return second;
}

TEST_F(MozcImkInputControllerTest, EditingRoutesKeepTheSameActiveEditChecks) {
  using Command = commands::SessionCommand;
  enum Route { kKey, kClick, kTimer };
  enum Change { kNone, kSecondClientChanged, kDifferentField, kNewEdit, kProtection, kProtectionStarts, kException };
  for (bool live : {false, true}) {
    for (Route route : {kKey, kClick, kTimer}) {
      for (Change change : {kNone, kSecondClientChanged, kDifferentField, kNewEdit,
                            kProtection, kProtectionStarts, kException}) {
        SCOPED_TRACE(testing::Message() << live << "/" << route << "/" << change);
        RendererReceiver *receiver = [[RendererReceiver alloc] init];  // No Mach connection.
        [MozcImkInputController setGlobalRendererReceiver:receiver];
        mock_client_ = [[MockClient alloc] init];
        EditBoundaryProbe *probe =
            [[EditBoundaryProbe alloc] initWithServer:nil delegate:nil client:mock_client_];
        controller_ = probe;
        auto client = std::make_unique<mozc::client::ClientMock>();
        mock_mozc_client_ = client.get();
        [controller_ setMozcClient:std::move(client)];
        auto renderer = std::make_unique<MockRenderer>();
        mock_renderer_ = renderer.get();
        [controller_ setRenderer:std::move(renderer)];
        [controller_ activateServer:mock_client_];
        controller_.mode = commands::HIRAGANA;
        controller_.useLiveConversionForTest = live;
        controller_.useZenzContextAcquisitionForTest = false;
        controller_.secureEventInputStateForTest = change == kProtection;
        SetDocument(@"前後", NSMakeRange(1, 0));
        SetCandidatePosition(mock_client_, 50);

        auto initial = PreeditOutput("仮", 1);
        initial.set_live_conversion(live);
        *initial.mutable_candidate_window() = FocusedCandidate("仮").candidate_window();
        initial.mutable_candidate_window()->mutable_candidate(0)->set_id(3);
        [controller_ processOutput:&initial client:mock_client_];
        RunCandidateUpdates();
        ExpectCandidate(mock_renderer_, "仮", 50);
        ASSERT_TRUE([mock_client_.document isEqualToString:@"前仮後"]);
        ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 1)));
        ASSERT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(2, 0)));
        Command click;
        if (route == kClick) {
          const auto &window = mock_renderer_->CalledCommand().output().candidate_window();
          ASSERT_FALSE(window.mac_input_session_id().empty());
          click.set_type(Command::SELECT_CANDIDATE);
          click.set_id(window.candidate(0).id());
          click.set_mac_input_session_id(window.mac_input_session_id());
          click.set_candidate_category(window.category());
        }
        if (route == kTimer) {
          initial.mutable_callback()->set_delay_millisec(1);
          auto *c = initial.mutable_callback()->mutable_session_command();
          c->set_type(Command::APPLY_ZENZ_LIVE_CORRECTION);
          c->set_live_conversion_key("かり");
          c->set_live_conversion_generation(2);
          [controller_ processOutput:&initial client:mock_client_];
        }

        MockClient *other = [[MockClient alloc] init];
        other.document = @"別欄";
        other.expectedRange = NSMakeRange(1, 0);
        other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
        probe.mismatchingClient = other;
        NSMutableString *trace = [NSMutableString string];
        probe.trace = trace;
        mock_client_.onSelectionRead = ^{ [trace appendString:@"S"]; };
        mock_client_.onTextRead = ^{ [trace appendString:@"T"]; };
        mock_client_.onMarkedRange = ^{ [trace appendString:@"D"]; };
        mock_client_.afterMark = ^{ [trace appendString:@"M"]; };
        mock_client_.afterInsert = ^{ [trace appendString:@"I"]; };
        const auto dispatch = [&](const auto &, const commands::Context &ctx, auto *reply) {
          [trace appendString:@"K"];
          EXPECT_EQ(ctx.input_field_type() == commands::Context::PASSWORD, change == kProtection);
          if (change == kProtection) {
            EXPECT_FALSE(ctx.has_preceding_text() || ctx.has_zenz_preceding_text());
          }
          if (change == kSecondClientChanged) {
            probe.mismatchAfterClientCalls = 2;
          } else if (change == kDifferentField) {
            [trace appendString:@"["];
            controller_.imkClientForTest = other;
            [controller_ activateServer:other];
            [trace appendString:@"]"];
          } else if (change == kNewEdit) {
            [trace appendString:@"["];
            auto newer = PreeditOutput("別", 1);
            newer.set_live_conversion(live);
            *newer.mutable_candidate_window() = FocusedCandidate("別").candidate_window();
            [controller_ processOutput:&newer client:mock_client_];
            [trace appendString:@"]"];
          } else if (change == kProtection) {
            // A protected request stays protected through dispatch and reply.
            EXPECT_EQ([mock_client_ getCounter:"selectedRange"], 0);
            EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
          } else if (change == kProtectionStarts) {
            controller_.secureEventInputStateForTest = true;
          } else if (change == kException) {
            mock_client_.onMarkedRange = ^{
              [trace appendString:@"E"];
              [NSException raise:NSRangeException format:@"Synthetic mark metadata query"];
            };
          }
          *reply = PreeditOutput("新", 1);
          reply->set_live_conversion(live);
          *reply->mutable_candidate_window() = FocusedCandidate("新").candidate_window();
          return true;
        };
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
        if (change == kDifferentField) {
          EXPECT_CALL(*mock_mozc_client_,
                      SendCommandWithContext(Type(Command::RESET_CONTEXT), _, NotNull()))
              .WillOnce([&](const auto &, const auto &, auto *) {
                [trace appendString:@"R"];
                return true;
              });
        }
        if (route == kKey) {
          EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull())).WillOnce(dispatch);
          EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
        } else {
          EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
          const auto kind = route == kClick ? Command::SELECT_CANDIDATE
                                          : Command::APPLY_ZENZ_LIVE_CORRECTION;
          EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(kind), _, NotNull()))
              .WillOnce([&](const auto &req, const auto &ctx, auto *reply) {
                if (route == kClick) EXPECT_FALSE(req.has_mac_input_session_id());
                else EXPECT_EQ(req.live_conversion_generation(), 2);
                return dispatch(req, ctx, reply);
              });
          if (route == kClick) {
            const std::string bytes = click.SerializeAsString();
            [receiver sendData:[NSData dataWithBytes:bytes.data() length:bytes.size()]];
          } else {
            RunCandidateUpdates();
          }
        }
        const bool noOldReply = change == kSecondClientChanged || change == kDifferentField ||
                                change == kNewEdit;
        NSString *expected = change == kNewEdit ? @"前別後"
                            : noOldReply ? @"前仮後" : @"前新後";
        EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
        EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 1)));
        EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(2, 0)));
        EXPECT_TRUE([other.document isEqualToString:@"別欄"]);
        EXPECT_EQ(other.documentMarkedRange.length, 0);
        EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
        EXPECT_EQ(probe.returnedMismatch, change == kSecondClientChanged);
        if (change == kSecondClientChanged) {
          EXPECT_TRUE([trace containsString:@"KQQX"]);
        }
        if (change == kException) EXPECT_TRUE([trace containsString:@"E"]);
        if (change == kProtection) {
          EXPECT_FALSE([trace containsString:@"S"] || [trace containsString:@"T"]);
        }
        if (change == kProtectionStarts) {
          NSString *tail = [trace componentsSeparatedByString:@"K"].lastObject;
          EXPECT_FALSE([tail containsString:@"S"] || [tail containsString:@"T"]);
        }
        if (change != kDifferentField) {
          const auto &window = controller_.rendererCommand.output().candidate_window();
          ASSERT_EQ(window.candidate_size(), 1);
          EXPECT_EQ(window.candidate(0).value(), change == kNewEdit ? "別"
                                       : noOldReply ? "仮" : "新");
        }
        std::fprintf(stderr,
                     "EDIT24 live=%d route=%d change=%d trace=%s body=%s sel=%lu,%lu mark=%lu,%lu\n",
                     live, route, change, trace.UTF8String, mock_client_.document.UTF8String,
                     (unsigned long)mock_client_.expectedRange.location,
                     (unsigned long)mock_client_.expectedRange.length,
                     (unsigned long)mock_client_.documentMarkedRange.location,
                     (unsigned long)mock_client_.documentMarkedRange.length);
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
      }
    }
  }
}

TEST_F(MozcImkInputControllerTest, CandidateFocusRejectsDelayedRendererActions) {
  using Command = commands::SessionCommand;
  enum Route { kOtherController, kReturnToFirst, kEndedMark, kReusedController, kAfterRedisplay };
  RendererReceiver *receiver = [[RendererReceiver alloc] init];  // No IPC connection.
  [MozcImkInputController setGlobalRendererReceiver:receiver];
  const auto deliver = [&](const Command &command) {
    const std::string bytes = command.SerializeAsString();
    [receiver sendData:[NSData dataWithBytes:bytes.data() length:bytes.size()]];
  };
  const auto check = [&](Command::CommandType type, Route route, bool live) {
    SCOPED_TRACE(testing::Message() << type << "/" << route << "/" << live);
    const bool submit = type == Command::SUBMIT_CANDIDATE;
    const bool pin = type == Command::PIN_CANDIDATE || type == Command::UNPIN_CANDIDATE;
    auto output = PreeditOutput("きょう", 3);
    output.set_live_conversion(live);
    auto *window = output.mutable_candidate_window();
    *window = FocusedCandidate("今日").candidate_window();
    window->set_position(0);
    window->mutable_candidate(0)->set_id(7);
    if (submit) {
      window->set_category(commands::SUGGESTION);
      window->clear_focused_index();
    } else if (pin) {
      window->set_pin_reading("きょう");
      window->mutable_candidate(0)->set_pin_eligible(true);
      window->mutable_candidate(0)->set_pinned(type == Command::UNPIN_CANDIDATE);
    }
    const auto show = [&](MozcImkInputController *owner, MockClient *field) {
      owner.useLiveConversionForTest = live;
      field.document = @"前後";
      field.documentMarkedRange = NSMakeRange(NSNotFound, 0);
      field.expectedRange = NSMakeRange(1, 0);
      SetCandidatePosition(field, 50);
      [owner processOutput:&output client:field];
      RunCandidateUpdates();
    };
    // Copy the ID from what the renderer received, never from the receiver.
    const auto capture = [&](MozcImkInputController *owner) {
      const auto *renderer = static_cast<const MockRenderer *>(owner.renderer);
      ExpectCandidate(renderer, "今日", 50);
      const auto &shown = renderer->CalledCommand().output().candidate_window();
      Command command;
      command.set_type(type);
      if (!shown.candidate_size()) return command;
      command.set_id(shown.candidate(0).id());
      command.set_text(shown.candidate(0).value());
      if (pin) {
        command.set_pin_reading(shown.pin_reading());
      } else {
        command.set_candidate_category(shown.category());
      }
      EXPECT_FALSE(shown.mac_input_session_id().empty());
      command.set_mac_input_session_id(shown.mac_input_session_id());
      return command;
    };

    mock_client_ = [[MockClient alloc] init];
    SetUpController();
    show(controller_, mock_client_);
    const Command delayed = capture(controller_);
    MockClient *other = [[MockClient alloc] init];
    MozcImkInputController *second = controller_;
    if (route == kReusedController) {
      second.imkClientForTest = other;
    } else {
      second = OtherController(other);
    }
    [second activateServer:other];
    [controller_ deactivateServer:mock_client_];  // A late notification from A.
    show(second, other);
    Command current = capture(second);
    const bool ended = route == kEndedMark || route == kAfterRedisplay;
    const bool returning = route == kReturnToFirst || ended;
    int resets = 0;
    const auto endMark = [&] {
      // Same client and session as kReturnToFirst. The application alone
      // has removed the underline and selected a different word.
      mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
      mock_client_.expectedRange = NSMakeRange(4, 1);
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(Command::RESET_CONTEXT), _, NotNull()))
          .WillOnce([&](const auto &, const auto &, auto *) {
            ++resets;
            return true;
          });
    };
    if (route == kEndedMark) endMark();
    if (returning) {
      [controller_ activateServer:mock_client_];
      EXPECT_EQ(resets, route == kEndedMark ? 1 : 0);
      RunCandidateUpdates();  // Restore A's existing list, without new conversion output.
      if (route != kEndedMark || mock_renderer_->CalledCommand().visible()) {
        current = capture(controller_);
      } else {
        current.Clear();  // No current action exists without a new list.
      }
    }
    EXPECT_TRUE(delayed.mac_input_session_id() != current.mac_input_session_id());
    MozcImkInputController *active = returning ? controller_ : second;
    if (route == kOtherController) {
      // Repainting an unchanged list in B must preserve a click already in flight.
      [active updateCandidates:&output];
      RunCandidateUpdates();
      EXPECT_TRUE(capture(active).mac_input_session_id() == current.mac_input_session_id());
    }

    int candidate_sends = 0;
    const auto observe = [&](client::ClientMock *converter) {
      EXPECT_CALL(*converter,
                  SendCommandWithContext(testing::Not(Type(Command::RESET_CONTEXT)), _, _))
          .WillRepeatedly([&, converter](const Command &sent, const auto &, commands::Output *reply) {
            ++candidate_sends;
            EXPECT_EQ(converter, active.mozcClient);
            EXPECT_FALSE(sent.has_mac_input_session_id());
            Command expected = current;
            expected.clear_mac_input_session_id();
            EXPECT_TRUE(sent.SerializeAsString() == expected.SerializeAsString());
            if (submit) {
              reply->set_consumed(true);
              reply->mutable_result()->set_type(commands::Result::STRING);
              reply->mutable_result()->set_value("今日");
            } else {
              *reply = PreeditOutput(pin ? "きょう" : "今日", pin ? 3 : 2);
            }
            return true;
          });
    };
    observe(mock_mozc_client_);
    auto *other_converter = static_cast<client::ClientMock *>(second.mozcClient);
    if (second != controller_) observe(other_converter);
    if (route == kAfterRedisplay) endMark();
    deliver(delayed);
    EXPECT_EQ(candidate_sends, 0);
    if (ended) {
      // The new ID is valid only for the input field. The edit can end
      // between displaying its list and receiving the first click.
      EXPECT_EQ(resets, route == kEndedMark ? 1 : 0);
      EXPECT_EQ(current.has_mac_input_session_id(), route == kAfterRedisplay);
      if (current.has_mac_input_session_id()) deliver(current);
      EXPECT_EQ(resets, 1);
      EXPECT_EQ(candidate_sends, 0);
      EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょう後"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(4, 1)));
      EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
      EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 1);
    } else {
      for (MockClient *field in @[mock_client_, other]) {
        EXPECT_TRUE([field.document isEqualToString:@"前きょう後"]);
        EXPECT_TRUE(NSEqualRanges(field.documentMarkedRange, NSMakeRange(1, 3)));
        EXPECT_EQ([field getCounter:"insertText:replacementRange:"], 0);
      }
      deliver(current);
      EXPECT_EQ(candidate_sends, 1);
      MockClient *target = returning ? mock_client_ : other;
      EXPECT_TRUE([target.document isEqualToString:(pin ? @"前きょう後" : @"前今日後")]);
      EXPECT_EQ([target getCounter:"insertText:replacementRange:"], submit ? 1 : 0);
    }
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
    if (second != controller_) Mock::VerifyAndClearExpectations(other_converter);
    [second deactivateServer:other];
  };
  for (bool live : {false, true}) {
    for (auto type : {Command::SELECT_CANDIDATE, Command::SUBMIT_CANDIDATE,
                      Command::PIN_CANDIDATE, Command::UNPIN_CANDIDATE}) {
      for (auto route : {kOtherController, kReturnToFirst, kEndedMark, kReusedController,
                         kAfterRedisplay}) {
        check(type, route, live);
      }
    }
  }
}

void MozcImkInputControllerTest::StartReadingBeforeFocusChange(bool live, bool list) {
  mock_client_ = [[MockClient alloc] init];
  SetUpController();
  controller_.mode = commands::HIRAGANA;
  controller_.useLiveConversionForTest = live;
  SetDocument(@"前後", NSMakeRange(1, 0));
  auto reading = PreeditOutput("きょう", 3);
  reading.set_live_conversion(live);
  if (list) {
    SetCandidatePosition(mock_client_, 50);
    *reading.mutable_candidate_window() = FocusedCandidate("今日").candidate_window();
  }
  [controller_ processOutput:&reading client:mock_client_];
  ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 3)));
  if (list) {
    RunCandidateUpdates();
    ExpectCandidate(mock_renderer_, "今日", 50);
  }
  [controller_ deactivateServer:mock_client_];
}

TEST_F(MozcImkInputControllerTest, ReturningToAnEndedMarkCannotSubmitTheOldEdit) {
  using Command = commands::SessionCommand;
  enum FirstAction { kEnter, kSubmit, kType, kDirect, kInactiveSubmit,
                     kDuringPosition, kNoPosition, kDuringReply, kDuringReset };
  const auto check = [&](bool live, bool list, FirstAction first) {
    SCOPED_TRACE(testing::Message() << live << "/" << list << "/" << first);
    StartReadingBeforeFocusChange(live, list);
    // B has its own controller. A keeps its client and conversion session.
    MockClient *other = [[MockClient alloc] init];
    MozcImkInputController *second = OtherController(other);
    [second activateServer:other];
    auto endMark = ^{
      mock_client_.onPositionRead = nil;
      mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
      mock_client_.expectedRange = NSMakeRange(4, 1);
    };
    if (first == kDuringPosition) {
      mock_client_.onPositionRead = endMark;
    } else if (first != kDuringReply) {
      endMark();
    }
    if (first == kNoPosition) {
      mock_client_.expectedAttributes = nil;
      mock_client_.expectedCursor = NSZeroRect;
    }

    // Until reset, a healthy session can still commit the old conversion.
    int resets = 0;
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce([&](const auto &key, const auto &, commands::Output *reply) {
          EXPECT_EQ(key.key_code(), 'i');
          EXPECT_EQ(resets, 1);
          *reply = resets ? PreeditOutput("い", 1) : PreeditOutput("きょうい", 4);
          reply->set_live_conversion(live);
          if (first == kDuringReset) {
            *reply->mutable_candidate_window() = FocusedCandidate("井").candidate_window();
          }
          return true;
        });
    const auto type = [&] {
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょう後"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(4, 1)));
      EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
      EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 1);
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
    };
    const auto oldCommit = CommitWithUndoId(@"今日");
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
        .WillRepeatedly([&](const Command &request, const auto &, commands::Output *reply) {
          EXPECT_EQ(request.type(), Command::RESET_CONTEXT);
          if (request.type() == Command::RESET_CONTEXT) {
            ++resets;
            if (first == kDuringReset && resets == 1) type();
          }
          if (request.type() == Command::SUBMIT) *reply = oldCommit;
          return true;
        });
    if (first == kInactiveSubmit) [controller_ commitComposition:mock_client_];
    [controller_ activateServer:mock_client_];
    [second deactivateServer:other];
    if (list) RunCandidateUpdates();
    EXPECT_TRUE(mock_client_.onPositionRead == nil);
    if (first == kDuringReset) {
      // Cleanup of the abandoned list must not hide the newer edit's list.
      ExpectCandidate(mock_renderer_, "井", 50);
    } else {
      EXPECT_EQ(mock_renderer_->CalledCommand().visible(), first == kDuringReply);
    }
    if (first == kEnter || first == kDirect || first == kDuringReply) {
      const auto key = first == kDirect ? commands::KeyEvent::OFF : commands::KeyEvent::ENTER;
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(HasSpecialKey(key), _, NotNull()))
          .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
            EXPECT_EQ(resets, first == kDuringReply ? 0 : 1);
            if (first == kDuringReply) endMark();
            if (!resets) *reply = oldCommit;
            return true;
          });
      if (first == kDirect) {
        EXPECT_TRUE([controller_ switchMode:commands::DIRECT client:mock_client_]);
        EXPECT_EQ(controller_.mode, commands::DIRECT);
        controller_.mode = commands::HIRAGANA;
      } else {
        // A consumed Enter was dispatched before the application ended
        // the mark. Neither apply the stale reply nor repeat that key.
        EXPECT_EQ(SendKeyEvent(kVK_Return, controller_, mock_client_), first == kDuringReply);
      }
    } else if (first == kSubmit) {
      [controller_ commitComposition:mock_client_];
    }
    if (first != kDuringReset) type();
    EXPECT_EQ(resets, 1);
    EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうい"]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(4, 1)));
    EXPECT_TRUE([[controller_ originalString:nil].string isEqualToString:@"i"]);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  };
  for (bool live : {false, true}) {
    for (bool list : {false, true}) {
      for (auto first : {kEnter, kSubmit, kType, kDirect, kInactiveSubmit}) check(live, list, first);
    }
    check(live, true, kDuringPosition);
    check(live, true, kNoPosition);
    check(live, true, kDuringReply);
    check(live, true, kDuringReset);
  }
}

TEST_F(MozcImkInputControllerTest, SameFieldEndedMarkDoesNotReplaceCurrentSelection) {
  using Command = commands::SessionCommand;
  enum Action { kTyping, kEnter, kCursorRedraw, kHostSubmit, kDelayedCorrection };
  const auto check = [&](bool live, bool protected_input, Action action, bool notified,
                         NSUInteger empty_mark_location) {
    SCOPED_TRACE(testing::Message() << live << "/" << protected_input
                                   << "/" << action << "/" << notified << "/"
                                   << empty_mark_location);
    mock_client_ = [[MockClient alloc] init];
    SetUpController();
    controller_.mode = commands::HIRAGANA;
    controller_.useLiveConversionForTest = live;
    SetDocument(@"前後", NSMakeRange(1, 0));
    auto shown = PreeditOutput("この箸", 3);
    shown.set_live_conversion(live);
    if (action == kDelayedCorrection) {
      auto *callback = shown.mutable_callback();
      callback->set_delay_millisec(1);
      callback->mutable_session_command()->set_type(Command::APPLY_ZENZ_LIVE_CORRECTION);
    }
    [controller_ processOutput:&shown client:mock_client_];
    ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 3)));
    controller_.secureEventInputStateForTest = protected_input;
    const int range_reads = [mock_client_ getCounter:"selectedRange"];
    const int text_reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
    if (notified) EXPECT_FALSE([controller_ handleEvent:LeftClick() client:mock_client_]);
    // Replace only the host's local mark/selection, without changing
    // input client or asking Titiq to commit the existing preedit.
    mock_client_.documentMarkedRange = NSMakeRange(empty_mark_location, 0);
    mock_client_.expectedRange = NSMakeRange(4, 1);

    const auto old_commit = CommitWithUndoId(@"この箸");
    int stale_dispatch = 0;
    int fresh_keys = 0;
    int resets = 0;
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
        .WillRepeatedly([&](const auto &request, const auto &, commands::Output *reply) {
          if (request.type() == Command::RESET_CONTEXT) {
            ++resets;
          } else {
            ++stale_dispatch;
            *reply = request.type() == Command::SUBMIT
                         ? old_commit
                         : PreeditOutput("このはし", 4);
          }
          return true;
        });
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillRepeatedly([&](const auto &key, const auto &context, commands::Output *reply) {
          // A new Enter can be offered once to the reset IME, which
          // leaves the application's Return key available.
          if (resets) {
            ++fresh_keys;
            if (protected_input) {
              EXPECT_EQ(context.input_field_type(), commands::Context::PASSWORD);
              EXPECT_FALSE(context.has_preceding_text() || context.has_zenz_preceding_text());
            }
            if (action == kTyping) {
              EXPECT_EQ(key.key_code(), 'a');
              *reply = PreeditOutput("あ", 1);
              reply->set_live_conversion(live);
            } else {
              EXPECT_EQ(key.special_key(), commands::KeyEvent::ENTER);
            }
            return true;
          }
          ++stale_dispatch;
          *reply = old_commit;
          return true;
        });
    if (action == kCursorRedraw) {
      NSEvent *event = [NSEvent enterExitEventWithType:NSEventTypeCursorUpdate
                                            location:NSZeroPoint
                                       modifierFlags:0 timestamp:0
                                        windowNumber:0 context:nil
                                         eventNumber:0 trackingNumber:0 userData:nullptr];
      ASSERT_NE(event, nil);
      EXPECT_FALSE([controller_ handleEvent:event client:mock_client_]);
    } else if (action == kHostSubmit) {
      [controller_ commitComposition:mock_client_];
    } else if (action == kEnter) {
      EXPECT_FALSE(SendKeyEvent(kVK_Return, controller_, mock_client_));
    } else if (action == kTyping) {
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_A, controller_, mock_client_, @"a"));
    } else {
      NSDate *until = [NSDate dateWithTimeIntervalSinceNow:0.3];
      do {
        RunCandidateUpdates();
      } while (!resets && !stale_dispatch && [until timeIntervalSinceNow] > 0);
    }
    EXPECT_EQ(resets, 1);
    EXPECT_EQ(stale_dispatch, 0);
    EXPECT_EQ(fresh_keys, action == kTyping || action == kEnter ? 1 : 0);
    if (action == kTyping) {
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前この箸あ"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(4, 1)));
    } else {
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前この箸後"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(4, 1)));
      EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
    }
    EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
    EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"],
              action == kTyping ? 2 : 1);
    if (protected_input) {
      EXPECT_EQ([mock_client_ getCounter:"selectedRange"], range_reads);
      EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], text_reads);
    }
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  };
  for (bool live : {false, true}) {
    for (bool protected_input : {false, true}) {
      for (Action action : {kTyping, kEnter, kCursorRedraw, kHostSubmit, kDelayedCorrection}) {
        for (NSUInteger location : {NSUInteger{NSNotFound}, NSUInteger{4}}) {
          check(live, protected_input, action, false, location);
          check(live, protected_input, action, true, location);
        }
      }
    }
  }
}

TEST_F(MozcImkInputControllerTest, SameFieldCommitChecksTheMarkAgainAfterTheReply) {
  enum Host { kKeepsMark, kEndsDuringReply, kEndsDuringUndoRange };
  for (bool live : {false, true}) {
    for (Host host : {kKeepsMark, kEndsDuringReply, kEndsDuringUndoRange}) {
      SCOPED_TRACE(testing::Message() << live << "/" << host);
      const bool ended = host != kKeepsMark;
      mock_client_ = [[MockClient alloc] init];
      SetUpController();
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      SetDocument(@"前後", NSMakeRange(1, 0));
      auto shown = PreeditOutput("この箸", 3);
      shown.set_live_conversion(live);
      [controller_ processOutput:&shown client:mock_client_];
      if (!ended) {
        // TextEdit may report the end of a still-active mark as its start.
        mock_client_.reportMarkAtEnd = YES;
        EXPECT_FALSE([controller_ handleEvent:LeftClick() client:mock_client_]);
      }
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT),
                                         _, NotNull()))
          .Times(ended ? 1 : 0);
      EXPECT_CALL(*mock_mozc_client_,
                  SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER),
                                     _, NotNull()))
          .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
            void (^endMark)(void) = ^{
              mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
              mock_client_.expectedRange = NSMakeRange(4, 1);
            };
            if (host == kEndsDuringReply) {
              endMark();
            } else if (host == kEndsDuringUndoRange) {
              __block int range_queries = 0;
              mock_client_.onMarkedRange = ^{
                if (++range_queries == 2) {
                  mock_client_.onMarkedRange = nil;
                  endMark();
                }
              };
            }
            *reply = CommitWithUndoId(@"この箸");
            return true;
          });
      EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_));
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前この箸後"]);
      EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange,
                                NSMakeRange(4, ended ? 1 : 0)));
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"],
                ended ? 0 : 1);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, SameFieldEndedMarkDoesNotRedrawCandidates) {
  for (bool live : {false, true}) {
    for (bool protected_input : {false, true}) {
      SCOPED_TRACE(testing::Message() << live << "/" << protected_input);
      mock_client_ = [[MockClient alloc] init];
      SetUpController();
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      SetDocument(@"前後", NSMakeRange(1, 0));
      SetCandidatePosition(mock_client_, 50);
      auto shown = PreeditOutput("きょう", 3);
      shown.set_live_conversion(live);
      *shown.mutable_candidate_window() = FocusedCandidate("今日").candidate_window();
      [controller_ processOutput:&shown client:mock_client_];
      ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 3)));
      const int ranges = [mock_client_ getCounter:"selectedRange"];
      const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT),
                                         _, NotNull())).Times(1);
      controller_.secureEventInputStateForTest = protected_input;
      // Measuring the candidates crosses into the application. The host
      // ends the mark there, with no click or activation callback to Titiq.
      mock_client_.onPositionRead = ^{
        mock_client_.onPositionRead = nil;
        mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
        mock_client_.expectedRange = NSMakeRange(4, 1);
      };
      RunCandidateUpdates();
      EXPECT_EQ(mock_client_.onPositionRead, nil);
      EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょう後"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(4, 1)));
      EXPECT_EQ([mock_client_ getCounter:"selectedRange"], ranges);
      EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, ReturningWithAMarkResumesOnlyTheSameReading) {
  using Command = commands::SessionCommand;
  enum Host { kSame, kSelected, kReportedAtEnd, kChanged, kProtected,
              kChangedAndProtected, kChangedAfterRedisplay };
  for (bool live : {false, true}) {
    for (auto host : {kSame, kSelected, kReportedAtEnd, kChanged, kProtected,
                      kChangedAndProtected, kChangedAfterRedisplay}) {
      SCOPED_TRACE(testing::Message() << live << "/" << host);
      StartReadingBeforeFocusChange(live, true);
      MockClient *other = [[MockClient alloc] init];
      MozcImkInputController *second = OtherController(other);
      [second activateServer:other];
      const int selections = [mock_client_ getCounter:"selectedRange"];
      const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
      if (host == kSelected) mock_client_.expectedRange = mock_client_.documentMarkedRange;
      if (host == kReportedAtEnd) mock_client_.reportMarkAtEnd = YES;
      const bool secure = host == kProtected || host == kChangedAndProtected;
      const bool changed = host == kChanged || host == kChangedAndProtected;
      if (changed) mock_client_.document = @"前あした後";  // Same range and length.
      if (secure) controller_.secureEventInputStateForTest = 1;
      const NSRange selection = mock_client_.expectedRange;
      const bool redisplay = !changed && !secure;
      const bool resume = redisplay && host != kChangedAfterRedisplay;
      InSequence ordered;
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(Command::RESET_CONTEXT), _, NotNull()))
          .Times(resume ? 0 : 1).WillRepeatedly(Return(true));
      SetCandidatePosition(mock_client_, 70);
      [controller_ activateServer:mock_client_];
      [second deactivateServer:other];
      RunCandidateUpdates();
      if (redisplay) {
        ExpectCandidate(mock_renderer_, "今日", 70);
      } else {
        EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
      }
      NSString *before = changed ? @"前あした後" : @"前きょう後";
      EXPECT_TRUE([mock_client_.document isEqualToString:before]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, selection));
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 3)));
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);

      // Once the session has been reset, only the new character belongs
      // to the converter. Preserve what the application actually marked.
      if (host == kChangedAfterRedisplay) mock_client_.document = @"前あした後";
      if (host == kSame) {
        mock_client_.onTextRead = ^{
          mock_client_.onTextRead = nil;
          [controller_ activateServer:mock_client_];
        };
      }
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce([&](const auto &key, const auto &context, commands::Output *reply) {
            EXPECT_EQ(key.key_code(), 'i');
            if (secure) {
              EXPECT_EQ(context.input_field_type(), commands::Context::PASSWORD);
              EXPECT_FALSE(context.has_preceding_text() || context.has_zenz_preceding_text());
            }
            *reply = resume ? PreeditOutput("きょうい", 4) : PreeditOutput("い", 1);
            reply->set_live_conversion(live);
            return true;
          });
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
      EXPECT_TRUE(mock_client_.onTextRead == nil);
      NSString *expected = changed || host == kChangedAfterRedisplay ? @"前あしたい後" : @"前きょうい後";
      EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange,
                               resume ? NSMakeRange(1, 4) : NSMakeRange(4, 1)));
      if (host == kReportedAtEnd) {
        EXPECT_TRUE(NSEqualRanges(mock_client_.lastMarkedReplacementRange, NSMakeRange(1, 3)));
      }
      if (secure) {
        EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selections);
        EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
      }
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

// Chrome answers the text of a mark from a copy that has no mark in it: with
// text after the mark, the answer is that text. It is not what was typed.
void MozcImkInputControllerTest::StartInChrome(bool live, NSString *head, const char *word,
                                               NSString *tail) {
  mock_client_ = [[MockClient alloc] init];
  SetUpController();
  controller_.mode = commands::HIRAGANA;
  controller_.useLiveConversionForTest = live;
  mock_client_.answersZeroLength = YES;
  mock_client_.copiedText = [head stringByAppendingString:tail];
  SetDocument(mock_client_.copiedText, NSMakeRange(head.length, 0));
  auto reading = PreeditOutput(word, static_cast<int>(@(word).length));
  reading.set_live_conversion(live);
  [controller_ processOutput:&reading client:mock_client_];
  ASSERT_TRUE(
      NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(head.length, @(word).length)));
}

// Chrome ends the mark by itself when the user leaves, and still reports it.
void MozcImkInputControllerTest::LeaveChromeAndReturn(bool copied) {
  MockClient *other = [[MockClient alloc] init];
  MozcImkInputController *second = OtherController(other);
  [controller_ deactivateServer:mock_client_];
  mock_client_.endedMarkedRange = mock_client_.documentMarkedRange;
  mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
  if (copied) mock_client_.copiedText = mock_client_.document;
  [second activateServer:other];
  [second deactivateServer:other];
  [controller_ activateServer:mock_client_];
}

TEST_F(MozcImkInputControllerTest, ReturningToChromeLeavesTheTextAfterTheWordAlone) {
  using Command = commands::SessionCommand;
  enum Action { kNothing, kMode, kSubmit, kCharacter, kReturn };
  struct Word {
    NSString *head;
    const char *word;
    NSString *tail;
  };
  const Word words[] = {
      {@"", "きょう", @"にほn"}, {@"", "きょう", @"にほnご"}, {@"", "きょう", @"に"},
      {@"", "きょう", @""},      {@"前", "きょう", @"にほn"}, {@"前", "きょう", @""},
      {@"テスト", "T", @"y"},    {@"テスト", "T", @""},
  };
  for (bool live : {false, true}) {
    for (bool copied : {false, true}) {
      for (const auto &[head, word, tail] : words) {
        for (Action action : {kNothing, kMode, kSubmit, kCharacter, kReturn}) {
          SCOPED_TRACE(testing::Message() << live << "/" << copied << "/" << head.UTF8String << "|"
                                          << word << "|" << tail.UTF8String << "/" << action);
          StartInChrome(live, head, word, tail);
          bool reset = false;
          commands::Output commit;
          commit.set_consumed(true);
          commit.mutable_result()->set_type(commands::Result::STRING);
          commit.mutable_result()->set_value(word);
          EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
              .WillRepeatedly([&](const Command &request, const auto &, commands::Output *reply) {
                if (request.type() == Command::RESET_CONTEXT) reset = true;
                if (request.type() == Command::SUBMIT) *reply = commit;
                return true;
              });
          EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
              .WillRepeatedly([&](const auto &key, const auto &, commands::Output *reply) {
                const std::string next = (reset ? "" : std::string(word)) + "い";
                *reply =
                    key.has_special_key()
                        ? commit
                        : PreeditOutput(next.c_str(), static_cast<int>(@(next.c_str()).length));
                reply->set_live_conversion(live);
                return true;
              });
          LeaveChromeAndReturn(copied);
          if (action == kMode) [controller_ switchMode:commands::HIRAGANA client:mock_client_];
          if (action == kSubmit) [controller_ commitComposition:mock_client_];
          if (action == kCharacter) {
            EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
          }
          if (action == kReturn) SendKeyEvent(kVK_Return, controller_, mock_client_);
          NSString *typed = action == kCharacter ? @"い" : @"";
          NSString *expected = [NSString stringWithFormat:@"%@%@%@%@", head, @(word), typed, tail];
          EXPECT_TRUE([mock_client_.document isEqualToString:expected])
              << mock_client_.document.UTF8String;
          Mock::VerifyAndClearExpectations(mock_mozc_client_);
        }
      }
    }
  }
}

// The word is still marked here: the user never left.
TEST_F(MozcImkInputControllerTest, FailedReplayInChromeKeepsTheWordAndTheTextAfterIt) {
  using Command = commands::SessionCommand;
  commands::Output failed;
  failed.set_error_code(commands::Output::RESTORE_FAILED);
  for (bool live : {false, true}) {
    for (NSString *head in @[ @"", @"前" ]) {
      for (NSString *tail in @[ @"にほn", @"にほnご", @"に", @"" ]) {
        for (bool submit : {false, true}) {
          for (bool newer : {false, true}) {
            SCOPED_TRACE(testing::Message() << live << "/" << head.UTF8String << "|"
                                            << tail.UTF8String << "/" << submit << "/" << newer);
            StartInChrome(live, head, "きょう", tail);
            if (newer) {
              // Asking for the length can start another edit, which stays.
              mock_client_.onLengthRead = ^{
                mock_client_.onLengthRead = nil;
                const auto edit = PreeditOutput("東京", 2);
                [controller_ processOutput:&edit client:mock_client_];
              };
            }
            if (submit) {
              EXPECT_CALL(*mock_mozc_client_,
                          SendCommandWithContext(Type(Command::SUBMIT), _, NotNull()))
                  .WillOnce(DoAll(SetArgPointee<2>(failed), Return(false)));
              [controller_ commitComposition:mock_client_];
            } else {
              EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
                  .WillOnce(DoAll(SetArgPointee<2>(failed), Return(false)));
              EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_));
            }
            // Without an answer that differs, the length is not asked for.
            const bool replaced = newer && !mock_client_.onLengthRead;
            EXPECT_EQ(replaced, newer && tail.length >= 3);
            NSString *word = replaced ? @"東京" : @"きょう";
            NSString *expected = [NSString stringWithFormat:@"%@%@%@", head, word, tail];
            EXPECT_TRUE([mock_client_.document isEqualToString:expected])
                << mock_client_.document.UTF8String;
            EXPECT_EQ(mock_client_.documentMarkedRange.length, replaced ? 2 : 0);
            mock_client_.onLengthRead = nil;
            Mock::VerifyAndClearExpectations(mock_mozc_client_);
          }
        }
      }
    }
  }
}

// With text before the word, Chrome goes on reporting the mark and the caret
// from the start of the text. The word is really one letter further on.
TEST_F(MozcImkInputControllerTest, ReturningToChromeWithAnOldPlaceWritesNothing) {
  enum Action { kNothing, kMode, kSubmit };
  for (bool live : {false, true}) {
    for (Action action : {kNothing, kMode, kSubmit}) {
      SCOPED_TRACE(testing::Message() << live << "/" << action);
      StartInChrome(live, @"", "きょう", @"前にほn");
      mock_client_.document = @"前きょうにほn";
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
          .WillRepeatedly(Return(true));
      LeaveChromeAndReturn(/*copied=*/false);
      EXPECT_TRUE(NSEqualRanges(mock_client_.endedMarkedRange, NSMakeRange(0, 3)));
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(3, 0)));
      if (action == kMode) [controller_ switchMode:commands::HIRAGANA client:mock_client_];
      if (action == kSubmit) [controller_ commitComposition:mock_client_];
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうにほn"])
          << mock_client_.document.UTF8String;
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

// A known limit: the same letters after the word cannot be told from the word,
// so the edit goes on. Where Chrome reports the right place, no text is lost.
TEST_F(MozcImkInputControllerTest, ReturningToChromeBeforeTheSameLettersGoesOn) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    StartInChrome(live, @"", "きょう", @"きょうは");
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
    LeaveChromeAndReturn(/*copied=*/false);
    EXPECT_TRUE([mock_client_.document isEqualToString:@"きょうきょうは"]);
    auto next = PreeditOutput("きょうい", 4);
    next.set_live_conversion(live);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(next), Return(true)));
    EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
    EXPECT_TRUE([mock_client_.document isEqualToString:@"きょういきょうは"]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(0, 4)));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, ReturningToASeparateSelectionRequiresAnExplicitTarget) {
  enum Host { kSelect, kEnd, kInside, kProtected, kNoSelection, kNoText, kUnsupported,
              kMoved, kRewritten, kNewMark, kChangeDuringCheck, kLostSupport,
              kReactivate, kOldMark, kOldMarkAtEnd, kOldMarkMoves, kMarkEnded,
              kOtherMark, kEndReport };
  const auto check = [&](bool live, Host host, bool still_marked) {
    SCOPED_TRACE(testing::Message() << live << "/" << host << "/" << still_marked);
    StartReadingBeforeFocusChange(live, false);
    // The IMK proxy can still report a mark after the application ended
    // it. Neither a missing range nor that report authorizes a commit.
    const bool reportsOld = host == kOldMark || host == kOldMarkAtEnd || host == kOldMarkMoves;
    mock_client_.hideMarkedRange = !reportsOld && host != kOtherMark && host != kEndReport;
    if (host == kOtherMark) mock_client_.documentMarkedRange = NSMakeRange(4, 1);
    mock_client_.reportMarkAtEnd = host == kEndReport;
    if (!still_marked) mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
    const NSRange mark = mock_client_.documentMarkedRange;
    const bool atEnd = host == kEnd || host == kOldMarkAtEnd;
    const NSRange selection = host == kInside ? NSMakeRange(2, 0) :
                              atEnd ? NSMakeRange(5, 0) : NSMakeRange(4, 1);
    mock_client_.expectedRange = selection;
    mock_client_.hideSelection = host == kNoSelection;
    mock_client_.readsNil = host == kNoText;
    mock_client_.ignoresReplacementRange = host == kUnsupported;
    controller_.secureEventInputStateForTest = host == kProtected;
    const int selections = [mock_client_ getCounter:"selectedRange"];
    const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
    const bool apply = host == kSelect || host == kEnd || host == kOldMark ||
                       host == kOldMarkAtEnd || host == kEndReport;
    const bool stale = host == kMoved || host == kRewritten || host == kNewMark ||
                       host == kChangeDuringCheck || host == kLostSupport || host == kReactivate ||
                       host == kOldMarkMoves || host == kMarkEnded;
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(
        Type(commands::SessionCommand::RESET_CONTEXT), _, NotNull()))
        .Times(stale ? 2 : 1).WillRepeatedly(Return(true));
    [controller_ activateServer:mock_client_];
    if (apply || stale) {
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce([&](const auto &key, const auto &, commands::Output *reply) {
            EXPECT_EQ(key.key_code(), 'i');
            if (host == kMoved) mock_client_.expectedRange = NSMakeRange(5, 0);
            if (host == kRewritten) mock_client_.document = @"前きょう新";
            if (host == kLostSupport) mock_client_.ignoresReplacementRange = YES;
            if (host == kReactivate) [controller_ activateServer:mock_client_];
            if (host == kMarkEnded) {
              mock_client_.hideMarkedRange = NO;
              mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
            }
            if (host == kChangeDuringCheck) {
              mock_client_.onMarkedRange = ^{
                mock_client_.onMarkedRange = nil;
                mock_client_.document = @"前きょう新";
                mock_client_.expectedRange = NSMakeRange(5, 0);
              };
            }
            if (host == kNewMark || host == kOldMarkMoves) {
              mock_client_.hideMarkedRange = NO;
              mock_client_.documentMarkedRange = selection;
            }
            *reply = PreeditOutput("い", 1);
            reply->set_live_conversion(live);
            return true;
          });
    } else {
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
    }
    EXPECT_EQ(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"), apply || stale);
    EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
    EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"],
              apply ? 2 : 1);
    if (apply) {
      NSString *expected = atEnd ? @"前きょう後い" : @"前きょうい";
      EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.lastMarkedReplacementRange, selection));
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(selection.location, 1)));
      EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"い"]);
    } else {
      NSString *expected = host == kRewritten || host == kChangeDuringCheck ? @"前きょう新" : @"前きょう後";
      EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
      const bool newMark = host == kNewMark || host == kOldMarkMoves;
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, newMark ? selection : mark));
      const bool moved = host == kMoved || host == kChangeDuringCheck;
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, moved ? NSMakeRange(5, 0) : selection));
      EXPECT_EQ([[controller_ composedString:nil] length], 0);
    }
    if (host == kProtected) {
      EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selections);
      EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
    }
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  };
  for (bool live : {false, true}) {
    for (auto host : {kSelect, kEnd}) {
      check(live, host, false);
      check(live, host, true);
    }
    check(live, kMarkEnded, false);
    for (auto host : {kInside, kProtected, kNoSelection, kNoText, kUnsupported,
                      kMoved, kRewritten, kNewMark, kChangeDuringCheck, kLostSupport,
                      kReactivate, kOldMark, kOldMarkAtEnd, kOldMarkMoves, kOtherMark, kEndReport}) {
      check(live, host, true);
    }
  }
}

TEST_F(MozcImkInputControllerTest, ProtectedReturnCannotReplaceAnUnverifiableMark) {
  for (bool live : {false, true}) {
    for (bool ignoresRange : {true, false}) {
      SCOPED_TRACE(testing::Message() << live << "/" << ignoresRange);
      StartReadingBeforeFocusChange(live, false);
      mock_client_.document = @"前あした後";
      mock_client_.ignoresReplacementRange = ignoresRange;
      mock_client_.ignoresEmptyInsert = !ignoresRange;
      controller_.secureEventInputStateForTest = 1;
      const int selections = [mock_client_ getCounter:"selectedRange"];
      const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(
          Type(commands::SessionCommand::RESET_CONTEXT), _, NotNull())).WillOnce(Return(true));
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
      [controller_ activateServer:mock_client_];
      EXPECT_FALSE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前あした後"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 3)));
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], ignoresRange ? 0 : 1);
      EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selections);
      EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, RepeatedActivationDuringReturnKeepsTheCommit) {
  for (bool live : {false, true}) {
    StartReadingBeforeFocusChange(live, true);
    [controller_ activateServer:mock_client_];
    RunCandidateUpdates();
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER),
                                                      _, NotNull()))
        .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
          *reply = CommitWithUndoId(@"今日");
          mock_client_.onTextRead = ^{
            mock_client_.onTextRead = nil;
            [controller_ activateServer:mock_client_];
          };
          return true;
        });
    EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_));
    EXPECT_TRUE(mock_client_.onTextRead == nil);
    EXPECT_TRUE([mock_client_.document isEqualToString:@"前今日後"]);
    EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 1);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, CandidateFocusKeepsTheNewCallbackDuringModeChange) {
  using Command = commands::SessionCommand;
  const auto correction = [](const char *key, uint32_t generation) {
    auto output = PreeditOutput(key, 1);
    output.set_live_conversion(true);
    auto *callback = output.mutable_callback();
    callback->set_delay_millisec(1);
    auto *command = callback->mutable_session_command();
    command->set_type(Command::APPLY_ZENZ_LIVE_CORRECTION);
    command->set_live_conversion_key(key);
    command->set_live_conversion_generation(generation);
    return output;
  };
  MockClient *other = [[MockClient alloc] init];
  SetCandidatePosition(other, 100);
  controller_.mode = commands::DIRECT;
  auto first = correction("あ", 1);
  first.set_mode(commands::HIRAGANA);
  mock_client_.onSelectMode = ^{
    mock_client_.onSelectMode = nil;
    controller_.imkClientForTest = other;
    [controller_ activateServer:other];
    const auto next = correction("い", 2);
    [controller_ processOutput:&next client:other];
  };
  // A's older response resumes after B has already scheduled its callback.
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, NotNull()))
      .WillOnce(Return(true));
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(Command::APPLY_ZENZ_LIVE_CORRECTION), _, NotNull()))
      .WillOnce([](const auto &command, const auto &, commands::Output *) {
        EXPECT_EQ(command.live_conversion_generation(), 2);
        EXPECT_EQ(command.live_conversion_key(), "い");
        return true;
      });
  [controller_ processOutput:&first client:mock_client_];
  RunCandidateUpdates();
  EXPECT_EQ(controller_.imkClientForTest, other);
}

TEST_F(MozcImkInputControllerTest, IgnoredCorrectionDoesNotRedrawOrReplaceTheTimer) {
  using Command = commands::SessionCommand;
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    mock_client_ = [[MockClient alloc] init];
    SetUpController();
    controller_.mode = commands::HIRAGANA;
    controller_.useLiveConversionForTest = live;
    SetDocument(@"前後", NSMakeRange(1, 0));
    SetCandidatePosition(mock_client_, 50);
    auto waiting = PreeditOutput("かいぎ", 3);
    waiting.set_live_conversion(live);
    waiting.set_live_conversion_pending(live);
    waiting.set_zenz_live_correction_pending(true);
    auto *callback = waiting.mutable_callback();
    callback->set_delay_millisec(1);
    auto *poll = callback->mutable_session_command();
    poll->set_type(Command::APPLY_ZENZ_LIVE_CORRECTION);
    poll->set_live_conversion_key("かいぎ");
    poll->set_live_conversion_generation(2);
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(Command::APPLY_ZENZ_LIVE_CORRECTION), _, NotNull()))
        .WillOnce([&](const auto &request, const auto &, commands::Output *reply) {
          EXPECT_EQ(request.live_conversion_generation(), 2);
          *reply = PreeditOutput("会議", 2);
          reply->set_live_conversion(live);
          return true;
        });
    [controller_ processOutput:&waiting client:mock_client_];

    // Session can describe what is currently shown for diagnostics without
    // instructing Mac to write it again. The ignored reply owns no timer.
    const int marks = [mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"];
    auto ignored = PreeditOutput("かいぎ", 3);
    ignored.set_consumed(false);
    [controller_ processOutput:&ignored client:mock_client_];
    EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], marks);
    EXPECT_TRUE([mock_client_.document isEqualToString:@"前かいぎ後"]);
    RunCandidateUpdates();
    EXPECT_TRUE([mock_client_.document isEqualToString:@"前会議後"]);
    EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, CandidateFocusLeavesTheOtherFieldVisible) {
  MockClient *other = [[MockClient alloc] init];
  MozcImkInputController *second =
      [[MozcImkInputController alloc] initWithServer:nil delegate:nil client:other];
  [second setMozcClient:std::make_unique<client::ClientMock>()];
  auto renderer = std::make_unique<MockRenderer>();
  const MockRenderer *second_renderer = renderer.get();
  [second setRenderer:std::move(renderer)];
  SetCandidatePosition(mock_client_, 50);
  SetCandidatePosition(other, 100);
  const auto first = FocusedCandidate("最初");
  const auto next = FocusedCandidate("次");
  const auto other_output = FocusedCandidate("別の欄");
  auto reading = PreeditOutput("愛", 1);
  reading.set_live_conversion(true);
  reading.mutable_preedit()->mutable_segment(0)->set_key("あい");

  enum Phase { kFirst, kVisible, kReading, kLateLeave };
  for (const auto phase : {kFirst, kVisible, kReading, kLateLeave}) {
    SCOPED_TRACE(phase);
    controller_.useLiveConversionForTest = phase != kFirst;
    if (phase == kVisible || phase == kLateLeave) {
      [controller_ updateCandidates:&first];
      RunCandidateUpdates();
      EXPECT_TRUE(mock_renderer_->CalledCommand().visible());
    }
    const int before = mock_renderer_->counter_ExecCommand();
    [controller_ updateCandidates:(phase == kReading ? &reading : &next)];
    EXPECT_EQ(mock_renderer_->counter_ExecCommand(), before);
    if (phase != kLateLeave) {
      [controller_ deactivateServer:mock_client_];
      EXPECT_EQ(mock_renderer_->counter_ExecCommand(), before + 1);
      EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
    }

    [second activateServer:other];
    [second updateCandidates:&other_output];
    const int left = mock_renderer_->counter_ExecCommand();
    RunCandidateUpdates();
    if (phase == kLateLeave) [controller_ deactivateServer:mock_client_];
    EXPECT_EQ(mock_renderer_->counter_ExecCommand(), left);
    ExpectCandidate(second_renderer, "別の欄", 100);

    // A late result or clear from the inactive field must not hide B.
    [controller_ updateCandidates:&next];
    RunCandidateUpdates();
    [controller_ clearCandidates];
    EXPECT_EQ(mock_renderer_->counter_ExecCommand(), left);
    [second deactivateServer:other];
    [controller_ activateServer:mock_client_];
    RunCandidateUpdates();
    EXPECT_EQ(mock_renderer_->counter_ExecCommand(), left);
  }
}

TEST_F(MozcImkInputControllerTest, CandidateFocusReturnsAtTheNewPosition) {
  SetCandidatePosition(mock_client_, 50);
  // Leave before the first display, then again while updating an open list.
  int left = 50;
  for (const char *value : {"最初", "次"}) {
    const auto next = FocusedCandidate(value);
    [controller_ updateCandidates:&next];
    [controller_ deactivateServer:mock_client_];
    const int hidden = mock_renderer_->counter_ExecCommand();
    [controller_ activateServer:mock_client_];
    EXPECT_EQ(mock_renderer_->counter_ExecCommand(), hidden);
    left += 20;
    SetCandidatePosition(mock_client_, left);
    RunCandidateUpdates();
    EXPECT_EQ(mock_renderer_->counter_ExecCommand(), hidden + 1);
    ExpectCandidate(mock_renderer_, value, left);
  }
}

TEST_F(MozcImkInputControllerTest, CorrectionResumesOnlyForTheSameUnfinishedMark) {
  using Command = commands::SessionCommand;
  enum Route { kUninterrupted, kSameField, kCaretMark, kOtherField, kAlreadyCommitted, kChanged,
               kMoved, kProtected, kNewEdit, kChangedDuringPoll, kReactivate, kReactivateChanged,
               kSuspendAgain, kSuspendAfterPoll, kSuspendAfterPollWithMark };
  for (bool live : {false, true}) {
    for (auto route : {kUninterrupted, kSameField, kCaretMark, kOtherField, kAlreadyCommitted,
                       kChanged, kMoved, kProtected, kNewEdit, kChangedDuringPoll, kReactivate,
                       kReactivateChanged, kSuspendAgain, kSuspendAfterPoll,
                       kSuspendAfterPollWithMark}) {
      SCOPED_TRACE(testing::Message() << "live=" << live << " route=" << route);
      const bool suspend_after_poll =
          route == kSuspendAfterPoll || route == kSuspendAfterPollWithMark;
      mock_client_ = [[MockClient alloc] init];
      SetUpController();
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      SetDocument(@"前後", NSMakeRange(1, 0));
      mock_client_.markAtCaret = route == kCaretMark;
      SetCandidatePosition(mock_client_, 50);
      // Space with live conversion off and a live edit both poll the same check.
      auto pending = PreeditOutput("かいぎ", 3);
      pending.set_live_conversion(live);
      pending.set_live_conversion_pending(live);
      pending.set_zenz_live_correction_pending(true);
      auto *callback = pending.mutable_callback();
      callback->set_delay_millisec(1);
      auto *command = callback->mutable_session_command();
      command->set_type(Command::APPLY_ZENZ_LIVE_CORRECTION);
      command->set_live_conversion_key("かいぎ");
      command->set_live_conversion_generation(7);
      int polls = 0;
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(Command::APPLY_ZENZ_LIVE_CORRECTION), _, NotNull()))
          .WillRepeatedly([&](const auto &request, const auto &, commands::Output *reply) {
            ++polls;
            EXPECT_EQ(controller_.imkClientForTest, mock_client_);
            EXPECT_EQ(request.live_conversion_generation(), 7);
            EXPECT_EQ(request.live_conversion_key(), "かいぎ");
            if (route == kChangedDuringPoll) mock_client_.document = @"前あした後";
            if (suspend_after_poll) {
              mock_client_.onTextRead = ^{
                mock_client_.onTextRead = nil;
                [controller_ deactivateServer:mock_client_];
              };
            }
            *reply = PreeditOutput("会議", 2);
            reply->set_live_conversion(live);
            return true;
          });
      [controller_ processOutput:&pending client:mock_client_];
      ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 3)));
      const int ranges = [mock_client_ getCounter:"selectedRange"];
      const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
      const bool corrected = route == kUninterrupted || route == kSameField ||
                             route == kCaretMark || route == kReactivate || route == kSuspendAgain;
      const bool replaced = route == kChanged || route == kNewEdit ||
                            route == kChangedDuringPoll || route == kReactivateChanged;
      if (route != kUninterrupted) {
        [controller_ deactivateServer:mock_client_];
        RunCandidateUpdates();  // Let the original timer expire while inactive.
        EXPECT_EQ(polls, 0);
        if (!corrected && route != kNewEdit) {
          EXPECT_CALL(*mock_mozc_client_,
                      SendCommandWithContext(Type(Command::RESET_CONTEXT), _, NotNull()))
              .Times(route == kOtherField ? 2 : 1).WillRepeatedly(Return(true));
        }
        if (route == kOtherField) {
          MockClient *other = [[MockClient alloc] init];
          other.document = @"別の欄";
          other.expectedRange = NSMakeRange(1, 0);
          other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
          controller_.imkClientForTest = other;
          [controller_ activateServer:other];
          RunCandidateUpdates();
          EXPECT_EQ(polls, 0);
          EXPECT_TRUE([other.document isEqualToString:@"別の欄"]);
          controller_.imkClientForTest = mock_client_;
        } else if (route == kAlreadyCommitted) {
          mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
        } else if (route == kChanged) {
          mock_client_.document = @"前あした後";
        } else if (route == kMoved) {
          mock_client_.document = @"前追かいぎ後";
          mock_client_.documentMarkedRange = NSMakeRange(2, 3);
          mock_client_.expectedRange = NSMakeRange(5, 0);
        } else if (route == kProtected) {
          controller_.secureEventInputStateForTest = 1;
        } else if (route == kNewEdit) {
          mock_client_.onTextRead = ^{
            mock_client_.onTextRead = nil;
            const auto newer = PreeditOutput("あした", 3);
            [controller_ processOutput:&newer client:mock_client_];
          };
        } else if (route == kReactivate || route == kReactivateChanged || route == kSuspendAgain) {
          mock_client_.onTextRead = ^{
            mock_client_.onTextRead = nil;
            if (route == kReactivateChanged) mock_client_.document = @"前あした後";
            if (route == kSuspendAgain) {
              [controller_ deactivateServer:mock_client_];
            } else {
              [controller_ activateServer:mock_client_];
            }
          };
        }
        [controller_ activateServer:mock_client_];
        EXPECT_TRUE(mock_client_.onTextRead == nil);
        if (route == kSuspendAgain) {
          EXPECT_EQ(polls, 0);
          [controller_ activateServer:mock_client_];
        } else if (suspend_after_poll) {
          EXPECT_EQ(polls, 1);
          // The server has already advanced. Even an unchanged mark cannot
          // resume the old session if its correction could not be applied.
          if (route == kSuspendAfterPoll) {
            mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
            mock_client_.expectedRange = NSMakeRange(mock_client_.document.length, 0);
          }
          [controller_ activateServer:mock_client_];
          EXPECT_EQ([[controller_ composedString:nil] length], 0);
        }
      }
      RunCandidateUpdates();
      const bool polled = corrected || route == kChangedDuringPoll || suspend_after_poll;
      EXPECT_EQ(polls, polled ? 1 : 0);
      NSString *shown = corrected ? @"会議" : replaced ? @"あした" : @"かいぎ";
      NSString *prefix = route == kMoved ? @"前追" : @"前";
      NSString *before = [prefix stringByAppendingString:shown];
      EXPECT_TRUE([mock_client_.document isEqualToString:[before stringByAppendingString:@"後"]]);
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);

      // Only an ongoing conversion includes its current text in the reply.
      NSString *next = corrected || route == kNewEdit ? [shown stringByAppendingString:@"い"] : @"い";
      auto typing = PreeditOutput(next.UTF8String, next.length);
      typing.set_live_conversion(live);
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(typing), Return(true)));
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
      NSString *expected =
          [before stringByAppendingString:route == kSuspendAfterPoll ? @"後い" : @"い後"];
      EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange,
                               [expected rangeOfString:next options:NSBackwardsSearch]));
      if (route == kProtected) {
        EXPECT_EQ([mock_client_ getCounter:"selectedRange"], ranges);
        EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
      }
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, CandidateFocusDoesNotReusePositionAfterFailedQuery) {
  SetCandidatePosition(mock_client_, 50);
  const auto output = FocusedCandidate("候補");
  [controller_ updateCandidates:&output];
  RunCandidateUpdates();
  ExpectCandidate(mock_renderer_, "候補", 50);
  [controller_ deactivateServer:mock_client_];
  mock_client_.onPositionRead = ^{
    mock_client_.onPositionRead = nil;
    [NSException raise:NSInternalInconsistencyException format:@"no cursor position"];
  };
  [controller_ activateServer:mock_client_];
  RunCandidateUpdates();
  EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
  SetCandidatePosition(mock_client_, 80);
  [controller_ updateCandidates:&output];
  RunCandidateUpdates();
  ExpectCandidate(mock_renderer_, "候補", 80);
}

TEST_F(MozcImkInputControllerTest, CandidateFocusUsesHostLineWhenBaselineIsMissing) {
  const auto output = FocusedCandidate("候補");
  mock_client_.expectedCursor = NSMakeRect(46, 30, 1, 12);
  mock_client_.expectedAttributes = @{};
  [controller_ updateCandidates:&output];
  RunCandidateUpdates();
  ExpectCandidate(mock_renderer_, "候補", 46);
  const int screenHeight = NSMaxY(NSScreen.screens.firstObject.frame);
  EXPECT_EQ(mock_renderer_->CalledCommand().preedit_rectangle().bottom(), screenHeight - 30);
}

TEST_F(MozcImkInputControllerTest, CandidateFocusReusesControllerForAnotherClient) {
  MockClient *other = [[MockClient alloc] init];
  SetCandidatePosition(mock_client_, 50);
  SetCandidatePosition(other, 100);
  const auto first = FocusedCandidate("最初");
  [controller_ updateCandidates:&first];
  RunCandidateUpdates();
  ExpectCandidate(mock_renderer_, "最初", 50);

  __block int activated = -1;
  mock_client_.onPositionRead = ^{
    mock_client_.onPositionRead = nil;
    controller_.imkClientForTest = other;
    [controller_ activateServer:other];
    activated = mock_renderer_->counter_ExecCommand();
    const int revision = controller_.contextRevision;
    [controller_ deactivateServer:mock_client_];
    EXPECT_EQ(controller_.contextRevision, revision);
  };
  auto reading = PreeditOutput("愛", 1);
  reading.set_live_conversion(true);
  reading.mutable_preedit()->mutable_segment(0)->set_key("あい");
  [controller_ updateCandidates:&reading];
  RunCandidateUpdates();
  ASSERT_GE(activated, 0);
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), activated);
  const auto next = FocusedCandidate("別の欄");
  [controller_ updateCandidates:&next];
  RunCandidateUpdates();
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), activated + 1);
  ExpectCandidate(mock_renderer_, "別の欄", 100);
}

TEST_F(MozcImkInputControllerTest, CandidateFocusNewerUpdateDuringSetMarkedTextWins) {
  SetDocument(@"前後", NSMakeRange(1, 0));
  SetCandidatePosition(mock_client_, 50);
  auto outer = PreeditOutput("あい", 2);
  *outer.mutable_candidate_window() = FocusedCandidate("外側").candidate_window();
  mock_client_.afterMark = ^{
    mock_client_.afterMark = nil;
    const auto newer = FocusedCandidate("新規");
    [controller_ updateCandidates:&newer];
  };
  [controller_ processOutput:&outer client:mock_client_];
  RunCandidateUpdates();
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前あい後"]);
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), 1);
  ExpectCandidate(mock_renderer_, "新規", 50);
}

TEST_F(MozcImkInputControllerTest, CandidateFocusCannotRestoreAnUnsentEdit) {
  SetDocument(@"", NSMakeRange(0, 0));
  SetCandidatePosition(mock_client_, 50);
  mock_client_.onSelectionRead = ^{
    mock_client_.onSelectionRead = nil;
    [controller_ deactivateServer:mock_client_];
  };
  auto output = PreeditOutput("未", 1);
  *output.mutable_candidate_window() = FocusedCandidate("未").candidate_window();
  [controller_ processOutput:&output client:mock_client_];
  ASSERT_TRUE(mock_client_.onSelectionRead == nil);
  EXPECT_EQ(mock_client_.document.length, 0);
  [controller_ activateServer:mock_client_];
  RunCandidateUpdates();
  EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
}

TEST_F(MozcImkInputControllerTest, CandidateFocusCannotRestoreReplacedText) {
  SetDocument(@"", NSMakeRange(0, 0));
  SetCandidatePosition(mock_client_, 50);
  const auto first = FocusedCandidate("最初");
  [controller_ updateCandidates:&first];
  RunCandidateUpdates();
  ExpectCandidate(mock_renderer_, "最初", 50);

  mock_client_.afterMark = ^{
    mock_client_.afterMark = nil;
    [controller_ deactivateServer:mock_client_];
  };
  auto next = PreeditOutput("次", 1);
  *next.mutable_candidate_window() = FocusedCandidate("次").candidate_window();
  [controller_ processOutput:&next client:mock_client_];
  EXPECT_TRUE([mock_client_.document isEqualToString:@"次"]);
  const int hidden = mock_renderer_->counter_ExecCommand();
  [controller_ activateServer:mock_client_];
  RunCandidateUpdates();
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), hidden + 1);
  ExpectCandidate(mock_renderer_, "次", 50);
}

TEST_F(MozcImkInputControllerTest, CandidateFocusChangesDuringPositionRead) {
  enum Action { kLeave, kReplace, kHide };
  for (const auto action : {kLeave, kReplace, kHide}) {
    SCOPED_TRACE(action);
    [controller_ activateServer:mock_client_];
    [controller_ clearCandidates];
    SetCandidatePosition(mock_client_, 50);
    const auto first = FocusedCandidate("最初");
    mock_client_.onPositionRead = ^{
      mock_client_.onPositionRead = nil;
      if (action == kLeave) {
        [controller_ deactivateServer:mock_client_];
      } else {
        SetCandidatePosition(mock_client_, 80);
        const auto newer = action == kReplace ? FocusedCandidate("新規") : commands::Output();
        [controller_ updateCandidates:&newer];
      }
    };
    const int before = mock_renderer_->counter_ExecCommand();
    [controller_ updateCandidates:&first];
    RunCandidateUpdates();
    EXPECT_TRUE(mock_client_.onPositionRead == nil);
    EXPECT_EQ(mock_renderer_->counter_ExecCommand(), before + 1);
    if (action == kReplace) {
      ExpectCandidate(mock_renderer_, "新規", 80);
    } else {
      EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
    }
  }
}

TEST_F(MozcImkInputControllerTest, ClearCandidates) {
  [controller_ clearCandidates];
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), 1);
  // After clearing candidates, the candidate window has to be invisible.
  EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
}

TEST_F(MozcImkInputControllerTest, UpdateCandidates) {
  // When output is null, same as ClearCandidate
  [controller_ updateCandidates:nullptr];
  // Run the runloop so "delayedUpdateCandidates" can be called
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), 1);
  EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
  EXPECT_EQ([mock_client_ getCounter:"attributesForCharacterIndex:lineHeightRectangle:"], 0);

  // create an output
  commands::Output output;
  // a candidate has to have at least a candidate
  commands::CandidateWindow *candidate_window = output.mutable_candidate_window();
  candidate_window->set_focused_index(0);
  candidate_window->set_size(1);
  commands::CandidateWindow::Candidate *candidate = candidate_window->add_candidate();
  candidate->set_index(0);
  candidate->set_value("abc");

  // setup the cursor position
  mock_client_.expectedCursor = NSMakeRect(50, 50, 1, 10);
  mock_client_.expectedAttributes =
      @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(50, 718)]};
  [controller_ updateCandidates:&output];
  // Run the runloop so "delayedUpdateCandidates" can be called
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  EXPECT_EQ([mock_client_ getCounter:"attributesForCharacterIndex:lineHeightRectangle:"], 1);
  const commands::RendererCommand &rendererCommand = controller_.rendererCommand;
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), 2);
  EXPECT_TRUE(rendererCommand.visible());
  const commands::RendererCommand::Rectangle preedit_rectangle =
      rendererCommand.preedit_rectangle();
  EXPECT_EQ(preedit_rectangle.left(), 50);
  EXPECT_EQ(preedit_rectangle.top(), 708);
  EXPECT_EQ(preedit_rectangle.right(), 51);
  EXPECT_EQ(preedit_rectangle.bottom(), 718);

  // reshow the candidate window again -- but cursor position has changed.
  mock_client_.expectedCursor = NSMakeRect(60, 50, 1, 10);
  [controller_ updateCandidates:&output];
  // Run the runloop so "delayedUpdateCandidates" can be called
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  // Does not change: not call again
  EXPECT_EQ([mock_client_ getCounter:"attributesForCharacterIndex:lineHeightRectangle:"], 1);
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), 3);
  EXPECT_TRUE(rendererCommand.visible());
  // Does not change the position
  EXPECT_EQ(rendererCommand.preedit_rectangle().DebugString(), preedit_rectangle.DebugString());

  // Then update without candidate entries -- goes invisible.
  output.Clear();
  [controller_ updateCandidates:&output];
  // Run the runloop so "delayedUpdateCandidates" can be called
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  // Does not change: not call again
  EXPECT_EQ([mock_client_ getCounter:"attributesForCharacterIndex:lineHeightRectangle:"], 1);
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), 4);
  EXPECT_FALSE(rendererCommand.visible());
}

TEST_F(MozcImkInputControllerTest,
       SuppressUnfocusedSuggestionOutsideLiveConversionOutput) {
  controller_.useLiveConversionForTest = true;

  commands::Output output;
  commands::CandidateWindow *candidate_window =
      output.mutable_candidate_window();
  candidate_window->set_category(commands::SUGGESTION);
  candidate_window->set_size(1);

  commands::CandidateWindow::Candidate *candidate =
      candidate_window->add_candidate();
  candidate->set_index(0);
  candidate->set_value("abc");

  [controller_ updateCandidates:&output];

  [[NSRunLoop currentRunLoop]
      runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), 1);
  EXPECT_FALSE(controller_.rendererCommand.visible());
}

TEST_F(MozcImkInputControllerTest,
       PreLiveReadingKeepsRendererVisibleWhileSuggestionIsSuppressed) {
  controller_.useLiveConversionForTest = true;

  commands::Output output;
  output.set_pre_live_conversion_reading(true);

  commands::Preedit *preedit = output.mutable_preedit();
  preedit->set_cursor(1);
  commands::Preedit::Segment *segment = preedit->add_segment();
  segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
  segment->set_key("あ");
  segment->set_value("あ");
  segment->set_value_length(1);

  commands::CandidateWindow *candidate_window =
      output.mutable_candidate_window();
  candidate_window->set_category(commands::SUGGESTION);
  candidate_window->set_size(1);
  commands::CandidateWindow::Candidate *candidate =
      candidate_window->add_candidate();
  candidate->set_index(0);
  candidate->set_value("ありがとう");

  mock_client_.expectedCursor = NSMakeRect(50, 50, 1, 10);
  mock_client_.expectedAttributes =
      @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(50, 718)]};

  [controller_ updateCandidates:&output];
  [[NSRunLoop currentRunLoop]
      runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  const commands::RendererCommand &renderer_command =
      controller_.rendererCommand;
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), 1);
  EXPECT_TRUE(renderer_command.visible());
  EXPECT_TRUE(renderer_command.output().pre_live_conversion_reading());
  EXPECT_FALSE(renderer_command.output().live_conversion());
  EXPECT_FALSE(renderer_command.output().has_candidate_window());
  EXPECT_EQ(mock_client_.lastCharacterIndex, 0);
  EXPECT_TRUE(renderer_command.has_ruby_preedit_rectangle());
}

TEST_F(MozcImkInputControllerTest,
       ShowFocusedConversionCandidateWindowWhileLiveConversionEnabled) {
  controller_.useLiveConversionForTest = true;

  commands::Output output;
  commands::CandidateWindow *candidate_window = output.mutable_candidate_window();
  candidate_window->set_category(commands::CONVERSION);
  candidate_window->set_focused_index(0);
  candidate_window->set_size(1);
  commands::CandidateWindow::Candidate *candidate = candidate_window->add_candidate();
  candidate->set_index(0);
  candidate->set_value("abc");

  mock_client_.expectedCursor = NSMakeRect(50, 50, 1, 10);
  mock_client_.expectedAttributes =
      @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(50, 718)]};

  [controller_ updateCandidates:&output];
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), 1);
  EXPECT_TRUE(controller_.rendererCommand.visible());
}

TEST_F(MozcImkInputControllerTest,
       TabShowsPredictionCandidateWindowDuringLiveConversion) {
  controller_.mode = commands::HIRAGANA;
  controller_.useLiveConversionForTest = true;

  commands::Output output;
  output.set_consumed(true);

  commands::CandidateWindow *candidate_window =
      output.mutable_candidate_window();
  candidate_window->set_category(commands::PREDICTION);
  candidate_window->set_focused_index(0);
  candidate_window->set_size(2);

  commands::CandidateWindow::Candidate *candidate =
      candidate_window->add_candidate();
  candidate->set_index(0);
  candidate->set_value("ありがとう");

  candidate = candidate_window->add_candidate();
  candidate->set_index(1);
  candidate->set_value("ありがたい");

  mock_client_.expectedCursor = NSMakeRect(50, 50, 1, 10);
  mock_client_.expectedAttributes =
      @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(50, 718)]};

  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(output), Return(true)));

  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));

  [[NSRunLoop currentRunLoop]
      runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  EXPECT_TRUE(controller_.rendererCommand.visible());
  EXPECT_EQ(controller_.rendererCommand.output().candidate_window().category(),
            commands::PREDICTION);
  EXPECT_EQ(
      controller_.rendererCommand.output().candidate_window().focused_index(),
      0);
}

TEST_F(MozcImkInputControllerTest,
       DownKeepsFocusedPredictionWindowVisibleDuringLiveConversion) {
  controller_.mode = commands::HIRAGANA;
  controller_.useLiveConversionForTest = true;

  commands::Output output;
  output.set_consumed(true);

  commands::CandidateWindow *candidate_window =
      output.mutable_candidate_window();
  candidate_window->set_category(commands::PREDICTION);
  candidate_window->set_focused_index(1);
  candidate_window->set_size(2);

  commands::CandidateWindow::Candidate *candidate =
      candidate_window->add_candidate();
  candidate->set_index(0);
  candidate->set_value("abc");

  candidate = candidate_window->add_candidate();
  candidate->set_index(1);
  candidate->set_value("def");

  mock_client_.expectedCursor = NSMakeRect(50, 50, 1, 10);
  mock_client_.expectedAttributes =
      @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(50, 718)]};

  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::DOWN), _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(output), Return(true)));

  EXPECT_TRUE(SendKeyEvent(kVK_DownArrow, controller_, mock_client_));

  [[NSRunLoop currentRunLoop]
      runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  EXPECT_TRUE(controller_.rendererCommand.visible());
  EXPECT_EQ(
      controller_.rendererCommand.output().candidate_window().focused_index(),
      1);
}
TEST_F(MozcImkInputControllerTest, OnlyActiveCorrectionRequestsWordGeometry) {
  commands::Output output;
  output.set_live_conversion(true);
  auto *preedit = output.mutable_preedit();
  auto *prefix = preedit->add_segment();
  prefix->set_annotation(commands::Preedit::Segment::UNDERLINE);
  prefix->set_key("📅の");
  prefix->set_value("📅の");
  prefix->set_value_length(2);
  auto *word = preedit->add_segment();
  word->set_annotation(commands::Preedit::Segment::UNDERLINE);
  word->set_key("ふいんき");
  word->set_value("雰囲気");
  word->set_value_length(3);
  preedit->set_cursor(5);
  mock_client_.expectedCursor = NSMakeRect(60, 80, 40, 16);
  mock_client_.expectedAttributes =
      @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(60, 718)]};
  mock_client_.expectedRange = NSMakeRange(20, 6);
  const auto refresh = [&] {
    [controller_ updateComposedString:preedit liveConversion:true];
    [controller_ updateCandidates:&output];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  };
  refresh();
  EXPECT_EQ([mock_client_ getCounter:"rect:23:3"], 0);
  EXPECT_FALSE(controller_.rendererCommand.has_correction_rectangle());
  word->set_corrected_reading("ふんいき");
  word->set_reading_correction_type(commands::SPELLING_CORRECTION);
  refresh();
  EXPECT_EQ([mock_client_ getCounter:"rect:23:3"], 1);
  EXPECT_TRUE(controller_.rendererCommand.has_correction_rectangle());
  const int first_line = controller_.rendererCommand.correction_rectangle().top();
  mock_client_.wrapAt = 24;
  // The host is relaying out the line. Only the list's anchor can be
  // retained, never the previous word's bounds or reading.
  mock_client_.onPositionRead = ^{
    mock_client_.onPositionRead = nil;
    [NSException raise:NSInternalInconsistencyException format:@"layout in progress"];
  };
  refresh();
  EXPECT_TRUE(controller_.rendererCommand.visible());
  EXPECT_EQ(controller_.rendererCommand.preedit_rectangle().left(), 60);
  EXPECT_FALSE(controller_.rendererCommand.has_correction_rectangle());
  EXPECT_FALSE(controller_.rendererCommand.has_ruby_preedit_rectangle());
  EXPECT_FALSE(controller_.rendererCommand.has_conversion_status_preedit_bounds());
  refresh();
  EXPECT_EQ([mock_client_ getCounter:"rect:25:1"], 1);
  EXPECT_EQ(controller_.rendererCommand.correction_rectangle().top(), first_line + 20);
  auto *next = preedit->add_segment();
  next->set_annotation(commands::Preedit::Segment::UNDERLINE);
  next->set_value("を");
  next->set_value_length(1);
  preedit->set_cursor(6);
  refresh();
  EXPECT_EQ([mock_client_ getCounter:"rect:23:3"], 2);
  EXPECT_FALSE(controller_.rendererCommand.has_correction_rectangle());
}

TEST_F(MozcImkInputControllerTest, UpdateCandidatesForLiveConversionWithoutCandidateWindow) {
  commands::Output output;
  output.set_live_conversion(true);

  commands::Preedit *preedit = output.mutable_preedit();
  preedit->set_cursor(2);
  commands::Preedit::Segment *segment = preedit->add_segment();
  segment->set_annotation(commands::Preedit::Segment::HIGHLIGHT);
  segment->set_key("あい");
  segment->set_value("愛");
  segment->set_value_length(1);

  mock_client_.expectedCursor = NSMakeRect(50, 50, 1, 10);
  mock_client_.expectedAttributes =
      @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(50, 718)]};

  [controller_ updateCandidates:&output];
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  const commands::RendererCommand &rendererCommand = controller_.rendererCommand;
  EXPECT_EQ([mock_client_ getCounter:"attributesForCharacterIndex:lineHeightRectangle:"], 1);
  EXPECT_EQ(mock_client_.lastCharacterIndex, 0);
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), 1);
  EXPECT_TRUE(rendererCommand.visible());
  EXPECT_EQ(rendererCommand.output().preedit().cursor(), 2);

  const commands::RendererCommand::Rectangle &preedit_rectangle =
      rendererCommand.preedit_rectangle();
  EXPECT_EQ(preedit_rectangle.left(), 50);
  EXPECT_EQ(preedit_rectangle.top(), 708);
  EXPECT_EQ(preedit_rectangle.right(), 51);
  EXPECT_EQ(preedit_rectangle.bottom(), 718);
}

TEST_F(
    MozcImkInputControllerTest,
    LiveConversionSuggestionUsesCandidateWindowPosition) {
  commands::Output output;
  output.set_live_conversion(true);

  commands::Preedit *preedit = output.mutable_preedit();
  preedit->set_cursor(4);

  commands::Preedit::Segment *segment = preedit->add_segment();
  segment->set_annotation(commands::Preedit::Segment::HIGHLIGHT);
  segment->set_key("こうほひょうじ");
  segment->set_value("候補表示");
  segment->set_value_length(4);

  commands::CandidateWindow *candidate_window =
      output.mutable_candidate_window();
  candidate_window->set_category(commands::SUGGESTION);
  candidate_window->set_position(1);
  candidate_window->set_size(1);

  commands::CandidateWindow::Candidate *candidate =
      candidate_window->add_candidate();
  candidate->set_index(0);
  candidate->set_value("候補表示");

  mock_client_.expectedCursor = NSMakeRect(50, 50, 1, 10);
  mock_client_.expectedAttributes =
      @{@"IMKBaseline" :
            [NSValue valueWithPoint:NSMakePoint(50, 718)]};

  [controller_ updateCandidates:&output];

  [[NSRunLoop currentRunLoop]
      runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  EXPECT_EQ(
      [mock_client_
          getCounter:"attributesForCharacterIndex:lineHeightRectangle:"],
      2);
  EXPECT_EQ(
      [mock_client_ getCounter:"attributesForCharacterIndex:1"], 1);
  EXPECT_EQ(
      [mock_client_ getCounter:"attributesForCharacterIndex:0"], 1);

  // Candidate geometry is queried at index 1. Ruby geometry is queried
  // independently at composition index 0.
  EXPECT_EQ(mock_client_.lastCharacterIndex, 0);
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), 1);
  EXPECT_TRUE(controller_.rendererCommand.visible());

  ASSERT_TRUE(controller_.rendererCommand.has_preedit_rectangle());
  ASSERT_TRUE(controller_.rendererCommand.has_ruby_preedit_rectangle());

  EXPECT_EQ(controller_.rendererCommand.preedit_rectangle().left(), 50);
  EXPECT_EQ(controller_.rendererCommand.preedit_rectangle().top(), 708);
  EXPECT_EQ(controller_.rendererCommand.preedit_rectangle().right(), 51);
  EXPECT_EQ(controller_.rendererCommand.preedit_rectangle().bottom(), 718);

  EXPECT_EQ(
      controller_.rendererCommand.ruby_preedit_rectangle().left(), 50);
  EXPECT_EQ(
      controller_.rendererCommand.ruby_preedit_rectangle().top(), 708);
  EXPECT_EQ(
      controller_.rendererCommand.ruby_preedit_rectangle().right(), 51);
  EXPECT_EQ(
      controller_.rendererCommand.ruby_preedit_rectangle().bottom(), 718);
}

TEST_F(MozcImkInputControllerTest, LiveConversionRecalculatesRendererPosition) {
  commands::Output output;
  output.set_live_conversion(true);

  commands::Preedit *preedit = output.mutable_preedit();
  preedit->set_cursor(1);
  commands::Preedit::Segment *segment = preedit->add_segment();
  segment->set_annotation(commands::Preedit::Segment::HIGHLIGHT);
  segment->set_key("か");
  segment->set_value("蚊");
  segment->set_value_length(1);

  mock_client_.expectedCursor = NSMakeRect(50, 50, 1, 10);
  mock_client_.expectedAttributes =
      @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(50, 718)]};
  [controller_ updateCandidates:&output];
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  EXPECT_EQ([mock_client_ getCounter:"attributesForCharacterIndex:lineHeightRectangle:"], 1);
  EXPECT_TRUE(controller_.rendererCommand.visible());
  EXPECT_EQ(controller_.rendererCommand.preedit_rectangle().left(), 50);

  mock_client_.expectedCursor = NSMakeRect(70, 50, 1, 10);
  mock_client_.expectedAttributes =
      @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(70, 718)]};
  [controller_ updateCandidates:&output];
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  EXPECT_EQ([mock_client_ getCounter:"attributesForCharacterIndex:lineHeightRectangle:"], 2);
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), 2);
  EXPECT_TRUE(controller_.rendererCommand.visible());
  EXPECT_EQ(controller_.rendererCommand.preedit_rectangle().left(), 50);
  EXPECT_EQ(controller_.rendererCommand.preedit_rectangle().right(), 51);
}

TEST_F(MozcImkInputControllerTest,
       VerticalWritingDirectionPropagatesToRendererAndKeyContext) {
  controller_.mode = commands::HIRAGANA;

  commands::Output output;
  commands::CandidateWindow *candidate_window =
      output.mutable_candidate_window();
  candidate_window->set_focused_index(0);
  candidate_window->set_size(1);
  commands::CandidateWindow::Candidate *candidate =
      candidate_window->add_candidate();
  candidate->set_index(0);
  candidate->set_value("候補");

  mock_client_.expectedCursor = NSMakeRect(50, 50, 10, 1);
  mock_client_.expectedAttributes = @{
    @"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(60, 718)],
    IMKTextOrientationName : @(NO),
  };

  [controller_ updateCandidates:&output];
  [[NSRunLoop currentRunLoop]
      runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  const commands::RendererCommand &renderer_command =
      controller_.rendererCommand;
  ASSERT_TRUE(renderer_command.has_application_info());
  ASSERT_TRUE(
      renderer_command.application_info().has_composition_target());
  ASSERT_TRUE(renderer_command.application_info()
                  .composition_target()
                  .has_vertical_writing());
  EXPECT_TRUE(renderer_command.application_info()
                  .composition_target()
                  .vertical_writing());

  commands::Output send_output;
  send_output.set_consumed(true);
  commands::Context send_context;
  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::LEFT), _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&send_context),
                      SetArgPointee<2>(send_output), Return(true)));

  EXPECT_TRUE(SendKeyEvent(kVK_LeftArrow, controller_, mock_client_));
  EXPECT_TRUE(send_context.vertical_writing());

  [controller_ updateComposedString:nullptr];
  EXPECT_FALSE(renderer_command.application_info()
                   .composition_target()
                   .has_vertical_writing());
}

TEST_F(MozcImkInputControllerTest,
       HorizontalWritingDirectionOverridesGeometryHeuristic) {
  commands::Output output;
  commands::CandidateWindow *candidate_window =
      output.mutable_candidate_window();
  candidate_window->set_focused_index(0);
  candidate_window->set_size(1);
  commands::CandidateWindow::Candidate *candidate =
      candidate_window->add_candidate();
  candidate->set_index(0);
  candidate->set_value("候補");

  // Deliberately use a geometry shape that the historical heuristic would
  // interpret as vertical.  Explicit IMK orientation must win.
  mock_client_.expectedCursor = NSMakeRect(50, 50, 10, 1);
  mock_client_.expectedAttributes = @{
    @"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(60, 718)],
    IMKTextOrientationName : @(YES),
  };

  [controller_ updateCandidates:&output];
  [[NSRunLoop currentRunLoop]
      runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  const commands::RendererCommand &renderer_command =
      controller_.rendererCommand;
  ASSERT_TRUE(renderer_command.has_application_info());
  ASSERT_TRUE(
      renderer_command.application_info().has_composition_target());
  ASSERT_TRUE(renderer_command.application_info()
                  .composition_target()
                  .has_vertical_writing());
  EXPECT_FALSE(renderer_command.application_info()
                   .composition_target()
                   .vertical_writing());
}

TEST_F(MozcImkInputControllerTest,
       MissingWritingDirectionKeepsRendererOrientationUnknown) {
  commands::Output output;
  commands::CandidateWindow *candidate_window =
      output.mutable_candidate_window();
  candidate_window->set_focused_index(0);
  candidate_window->set_size(1);
  commands::CandidateWindow::Candidate *candidate =
      candidate_window->add_candidate();
  candidate->set_index(0);
  candidate->set_value("候補");

  mock_client_.expectedCursor = NSMakeRect(50, 50, 1, 10);
  mock_client_.expectedAttributes =
      @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(50, 718)]};

  [controller_ updateCandidates:&output];
  [[NSRunLoop currentRunLoop]
      runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  const commands::RendererCommand &renderer_command =
      controller_.rendererCommand;
  ASSERT_TRUE(renderer_command.has_application_info());
  if (renderer_command.application_info().has_composition_target()) {
    EXPECT_FALSE(renderer_command.application_info()
                     .composition_target()
                     .has_vertical_writing());
  }
}

TEST_F(MozcImkInputControllerTest, OpenLink) {
  FakeMacLauncher launcher;
  EXPECT_EQ(launcher.urls, 0);
  [controller_ openLink:[NSURL URLWithString:@"http://www.example.com/"]];
  // openURL is invoked
  EXPECT_EQ(launcher.urls, 1);
  // Change to the unsecure bundle ID
  ResetClientBundleIdentifier(@"com.apple.securityagent");
  // The counter does not change during the initialization
  EXPECT_EQ(launcher.urls, 1);
  [controller_ openLink:[NSURL URLWithString:@"http://www.example.com/"]];
  // openURL is not invoked
  EXPECT_EQ(launcher.urls, 1);
}

// Only touch the three registration keys in this test process. Never print
// their values, even on a failed assertion.
constexpr std::array<const char *, 3> kRegistrationKeys = {
    kWordRegisterEnvironmentName, kWordRegisterEnvironmentReadingName, "TITIQ_REGISTER_WORD"};
using RegistrationValues = std::array<std::optional<std::string>, kRegistrationKeys.size()>;

RegistrationValues RegistrationEnvironment() {
  RegistrationValues values;
  for (size_t i = 0; i < values.size(); ++i) {
    if (const char *value = std::getenv(kRegistrationKeys[i])) values[i] = value;
  }
  return values;
}

bool SetRegistrationEnvironment(const RegistrationValues &values) {
  bool ok = true;
  for (size_t i = 0; i < values.size(); ++i) {
    const char *name = kRegistrationKeys[i];
    if ((values[i] ? ::setenv(name, values[i]->c_str(), 1) : ::unsetenv(name)) != 0) ok = false;
  }
  return ok;
}

// Intercept the actual launch boundary. Do not run a tool or let any
// change to the process environment escape the test, even on failure.
class WordRegistrationTest : public MozcImkInputControllerTest {
 protected:
  enum Route { Menu, Key, Generic, Settings };

  void WithLauncher(void (^test)()) {
    FakeMacLauncher launcher;
    launcher.on_application = [&] {
      ++calls_;
      EXPECT_TRUE(RegistrationEnvironment() == parent_);
      NSDictionary *environment = launcher.configuration.environment;
      EXPECT_TRUE([launcher.url.lastPathComponent isEqualToString:expected_app_]);
      EXPECT_FALSE(launcher.configuration.allowsRunningApplicationSubstitution);
      EXPECT_EQ(environment.count, expected_word_ ? 1u : 0u);
      if (expected_word_) {
        EXPECT_TRUE([environment[@"TITIQ_REGISTER_WORD"] isEqualToString:expected_word_]);
      }
    };
    const RegistrationValues saved = RegistrationEnvironment();
    @try {
      controller_.secureEventInputStateForTest = 0;
      ASSERT_TRUE(SetRegistrationEnvironment(parent_));
      test();
    } @finally {
      EXPECT_TRUE(SetRegistrationEnvironment(saved));
    }
  }


  void Check(Route route, NSString *expected) {
    SCOPED_TRACE(route);
    expected_word_ = expected;
    expected_app_ = route == Settings ? @"ConfigDialog.app" : @"WordRegisterDialog.app";
    const int before = calls_;
    @try {
      if (route == Menu) {
        [controller_ registerWordClicked:nil];
      } else if (route == Generic) {
        // True means the request was made; a later failure never returns (#282).
        EXPECT_TRUE(MacProcess::LaunchMozcTool("word_register_dialog"));
      } else {
        commands::Output output;
        output.set_consumed(true);
        output.set_launch_tool_mode(route == Key ? commands::Output::WORD_REGISTER_DIALOG
                                                : commands::Output::CONFIG_DIALOG);
        [controller_ processOutput:&output client:mock_client_];
      }
    } @catch (NSException *) {
      ADD_FAILURE() << "A rejected client read interrupted registration";
    }
    EXPECT_EQ(calls_, before + 1);
    EXPECT_TRUE(RegistrationEnvironment() == parent_);
  }

  RegistrationValues parent_{"fake-word", "fake-reading", "fake-initial"};

 private:
  int calls_ = 0;
  NSString *expected_app_ = nil;
  NSString *expected_word_ = nil;
};

TEST_F(WordRegistrationTest, WordRegisterScopesTheSelectionToOneLaunch) {
  WithLauncher(^{
    for (bool seeded : {true, false}) {
      SCOPED_TRACE(seeded);
      if (!seeded) {
        parent_ = {};
        ASSERT_TRUE(SetRegistrationEnvironment(parent_));
      }
      // A second round: nothing of the first launch carries over. Whether a
      // launch succeeds is known only after it returns (#282).
      for (int round : {1, 2}) {
        SCOPED_TRACE(round);
        for (Route route : {Menu, Key}) {
          SetDocument(@"前　単\r語\n例 \t後", NSMakeRange(1, 8));
          Check(route, @"単語例");
          mock_client_.expectedRange = NSMakeRange(1, 0);
          Check(route, @"");
        }
        Check(Generic, nil);
        Check(Settings, nil);
      }
    }
  });
}

TEST_F(WordRegistrationTest, OnlyTheDisplayedPrefixIsSent) {
  WithLauncher(^{
    NSString *prefix = [@"語" stringByPaddingToLength:98 withString:@"語" startingAtIndex:0];
    for (NSString *last in @[@"👩‍💻", @" "]) {
      NSString *text = [NSString stringWithFormat:@"　%@\rか\u3099\n%@後", prefix, last];
      SetDocument(text, NSMakeRange(0, text.length));
      Check(Menu, [NSString stringWithFormat:@"%@か\u3099%@", prefix, last]);
    }
  });
}

TEST_F(WordRegistrationTest, UnavailableTextOpensEmpty) {
  WithLauncher(^{
    SetDocument(@"仮の選択", NSMakeRange(0, 2));
    mock_client_.readsNil = YES;
    Check(Menu, @"");
    mock_client_.readsNil = NO;
    mock_client_.throwsOnRead = YES;
    Check(Key, @"");
    mock_client_.throwsOnRead = NO;
  });
}

TEST_F(WordRegistrationTest, ProtectionStopsFurtherQueries) {
  WithLauncher(^{
    SetDocument(@"仮の選択", NSMakeRange(0, 2));
    // Protection can start inside either client query. Stop at that query,
    // including when there is a mark and its position could be requested.
    enum Protection { kAlreadySecure, kDuringTextRead, kDuringSelectionRead };
    for (Protection stage : {kAlreadySecure, kDuringTextRead, kDuringSelectionRead}) {
      SCOPED_TRACE(stage);
      auto protect = ^{
        mock_client_.onSelectionRead = nil;
        mock_client_.onTextRead = nil;
        controller_.secureEventInputStateForTest = 1;
      };
      if (stage == kDuringSelectionRead) {
        const auto mark = PreeditOutput("仮", 1);
        [controller_ updateComposedString:&mark.preedit()];
        mock_client_.expectedRange = NSMakeRange(0, 1);
        mock_client_.onSelectionRead = protect;
      } else if (stage == kDuringTextRead) {
        mock_client_.onTextRead = protect;
      } else {
        protect();
      }
      const int ranges = [mock_client_ getCounter:"selectedRange"];
      const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
      Check(stage == kDuringTextRead ? Key : Menu, @"");
      ASSERT_EQ(controller_.secureEventInputStateForTest, 1);
      EXPECT_EQ([mock_client_ getCounter:"selectedRange"] - ranges, stage == kAlreadySecure ? 0 : 1);
      EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"] - reads,
                stage == kDuringTextRead ? 1 : 0);
      controller_.secureEventInputStateForTest = 0;
      if (stage == kDuringSelectionRead) [controller_ updateComposedString:nullptr];
    }
  });
}

TEST_F(WordRegistrationTest, InactiveOrChangedFieldsCannotSupplyAWord) {
  WithLauncher(^{
    // A delayed command can still name the previous field. Its client
    // reference remains valid even though another controller has focus.
    SetDocument(@"仮の選択", NSMakeRange(0, 2));
    MockClient *next = [[MockClient alloc] init];
    MozcImkInputController *second =
        [[MozcImkInputController alloc] initWithServer:nil delegate:nil client:next];
    [second activateServer:next];
    const int before = [mock_client_ getCounter:"selectedRange"];
    Check(Key, @"");
    Check(Menu, @"");
    EXPECT_EQ([mock_client_ getCounter:"selectedRange"], before);
    [controller_ activateServer:mock_client_];

    mock_client_.onTextRead = ^{
      mock_client_.onTextRead = nil;
      mock_client_.expectedRange = NSMakeRange(2, 2);
    };
    Check(Key, @"");
    ASSERT_TRUE(mock_client_.onTextRead == nil);
    mock_client_.onTextRead = ^{
      mock_client_.onTextRead = nil;
      MockClient *other = [[MockClient alloc] init];
      controller_.imkClientForTest = other;
      [controller_ activateServer:other];
    };
    Check(Menu, @"");
    EXPECT_TRUE(mock_client_.onTextRead == nil);
  });
}

TEST_F(MozcImkInputControllerTest, SwitchModeToDirect) {
  // setup the IME status
  controller_.mode = commands::HIRAGANA;
  commands::Preedit preedit;
  commands::Preedit::Segment *new_segment = preedit.add_segment();
  new_segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
  new_segment->set_value("abcdef");
  new_segment->set_value_length(6);
  [controller_ updateComposedString:&preedit];
  commands::Output output;
  output.mutable_result()->set_type(commands::Result::STRING);
  output.mutable_result()->set_value("foo");
  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(HasSpecialKey(commands::KeyEvent::OFF), _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(output), Return(true)));

  [controller_ switchMode:commands::DIRECT client:mock_client_];
  EXPECT_EQ(controller_.mode, commands::DIRECT);
  EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 1);
  EXPECT_TRUE([@"foo" isEqualToString:mock_client_.insertedText]);
  EXPECT_EQ([[controller_ composedString:nil] length], 0);
  EXPECT_FALSE(controller_.rendererCommand.visible());
}

TEST_F(MozcImkInputControllerTest, SwitchMode) {
  // When a mode changes from DIRECT, it should invoke "ON" command beforehand.
  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ON), _, NotNull()))
      .WillOnce(Return(true));
  commands::SessionCommand actual_command;
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
      .Times(2)
      .WillRepeatedly(DoAll(SaveArg<0>(&actual_command), Return(true)));

  controller_.mode = commands::DIRECT;
  [controller_ switchMode:commands::HIRAGANA client:mock_client_];
  EXPECT_EQ(controller_.mode, commands::HIRAGANA);
  EXPECT_THAT(actual_command, Type(commands::SessionCommand::SWITCH_COMPOSITION_MODE));
  EXPECT_THAT(actual_command, CompositionMode(commands::HIRAGANA));

  // Switch from HIRAGANA to KATAKANA.  Just sending mode switching command.
  controller_.mode = commands::HIRAGANA;
  [controller_ switchMode:commands::HALF_KATAKANA client:mock_client_];
  EXPECT_EQ(controller_.mode, commands::HALF_KATAKANA);
  EXPECT_THAT(actual_command, Type(commands::SessionCommand::SWITCH_COMPOSITION_MODE));
  EXPECT_THAT(actual_command, CompositionMode(commands::HALF_KATAKANA));
  Mock::VerifyAndClearExpectations(&mock_mozc_client_);

  // going to same mode does not cause sendcommand
  [controller_ switchMode:commands::HALF_KATAKANA client:mock_client_];
  EXPECT_EQ(controller_.mode, commands::HALF_KATAKANA);
}

TEST_F(MozcImkInputControllerTest, SwitchDisplayMode) {
  EXPECT_TRUE(mock_client_.selectedMode.empty());
  EXPECT_EQ(controller_.mode, commands::DIRECT);
  [controller_ switchDisplayMode];
  EXPECT_EQ([mock_client_ getCounter:"selectInputMode:"], 1);
  EXPECT_EQ(mock_client_.selectedMode, "com.apple.inputmethod.Roman");

  // Does not change the display mode for MS Word.  See
  // MozcImkInputController.mm for the detailed information.
  ResetClientBundleIdentifier(@"com.microsoft.Word");
  [controller_ switchMode:commands::HIRAGANA client:mock_client_];
  EXPECT_EQ(controller_.mode, commands::HIRAGANA);
  [controller_ switchDisplayMode];
  // still remains 1 and display mode does not change.
  EXPECT_EQ([mock_client_ getCounter:"selectInputMode:"], 1);
  EXPECT_EQ(mock_client_.selectedMode, "com.apple.inputmethod.Roman");
}

TEST_F(MozcImkInputControllerTest, NewPreeditDuringCommitSurvivesTheOldResponse) {
  for (const bool after_insert : {false, true}) {
    SCOPED_TRACE(after_insert);
    SetDocument(@"", NSMakeRange(0, 0));
    const auto reading = PreeditOutput("にほん", 3);
    [controller_ processOutput:&reading client:mock_client_];
    auto new_input = ^{
      mock_client_.afterInsert = nil;
      mock_client_.onMarkedRange = nil;
      const auto next = PreeditOutput("あ", 1);
      [controller_ processOutput:&next client:mock_client_];
    };
    if (after_insert) {
      mock_client_.afterInsert = new_input;
    } else {
      mock_client_.onMarkedRange = new_input;
    }
    commands::Output commit;
    commit.set_consumed(true);
    commit.mutable_result()->set_type(commands::Result::STRING);
    commit.mutable_result()->set_value("日本");
    commit.mutable_result()->set_undo_id(42);
    [controller_ processOutput:&commit client:mock_client_];
    EXPECT_TRUE([mock_client_.document isEqualToString:(after_insert ? @"日本あ" : @"あ")]);
    EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"あ"]);
  }
}

#endif  // TITIQ_TEXTEDIT_STRESS_TEST

class TextEditTraceReplay : public MozcImkInputControllerTest {
 protected:
  static constexpr const char *kMark = "setMarkedText:selectionRange:replacementRange:";
  static constexpr const char *kInsert = "insertText:replacementRange:";

  void Prepare(TitiqTextEditTrace row) {
    controller_.mode = commands::HIRAGANA;
    controller_.useLiveConversionForTest = row.live;
    NSString *text = @(row.converted);
    __weak MockClient *app = mock_client_;
    if (row.restored) {
      CommitForUndo(text);
      app.hideMarkedRange = YES;
      app.afterMark = ^{
        app.afterMark = nil;
        app.hideMarkedRange = NO;
        app.reportMarkAtEnd = YES;
        app.expectedRange = row.selectionBefore;
      };
      const int count = static_cast<int>(text.length);
      auto preview = UndoOutput(-count, count);
      *preview.mutable_preedit() = PreeditOutput(row.converted, count).preedit();
      ExpectSuccessfulUndo(preview);
      [controller_ invokeUndo:mock_client_];
      ASSERT_TRUE(NSEqualRanges(app.lastMarkedReplacementRange, row.replacement));
    } else {
      SetDocument(@"", NSMakeRange(0, 0));
      const auto converted = PreeditOutput(row.converted, static_cast<int>(text.length));
      [controller_ processOutput:&converted client:mock_client_];
      app.expectedRange = row.selectionBefore;
    }
    ASSERT_TRUE([app.document isEqualToString:text]);
    ASSERT_TRUE(NSEqualRanges(app.documentMarkedRange, NSMakeRange(0, text.length)));
    ASSERT_TRUE(NSEqualRanges([app markedRange], row.markBefore));
    ASSERT_TRUE(NSEqualRanges([app selectedRange], row.selectionBefore));
  }

  void Split(TitiqTextEditTrace row, bool applied, NSRange selection) {
    __weak MockClient *app = mock_client_;
    const int inserts = [app getCounter:kInsert];
    app.afterInsert = ^{
      app.afterInsert = nil;
      app.reportMarkAtEnd = NO;
      app.hideMarkedRange = row.markAfter.length == NSNotFound;
      if (!applied) app.expectedRange = selection;
      EXPECT_TRUE(NSEqualRanges(app.lastInsertedReplacementRange, row.replacement));
      EXPECT_TRUE([app.document isEqualToString:@(row.prefix)]);
      EXPECT_TRUE(NSEqualRanges(app.documentMarkedRange,
                               applied ? NSMakeRange(NSNotFound, 0) : row.selectionBefore));
      EXPECT_TRUE(NSEqualRanges([app markedRange], row.markAfter));
      EXPECT_TRUE(NSEqualRanges([app selectedRange], selection));
    };
    app.afterMark = ^{ app.hideMarkedRange = NO; };
    auto combined = PreeditOutput(row.suffix, static_cast<int>(@(row.suffix).length));
    combined.mutable_result()->set_type(commands::Result::STRING);
    combined.mutable_result()->set_value(row.prefix);
    combined.set_replay_key_after_commit(row.newInput);
    if (row.replacement.location != NSNotFound) {
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(combined), Return(true)));
      EXPECT_TRUE(SendKeyEvent(row.restored ? kVK_ANSI_H : kVK_ANSI_I, controller_,
                               mock_client_, row.restored ? @"h" : @"i"));
    } else {
      [controller_ processOutput:&combined client:mock_client_];
    }
    EXPECT_EQ([app getCounter:kInsert], inserts + 1);
    EXPECT_TRUE(app.afterInsert == nil);
  }

  void Replay(TitiqTextEditTrace row) {
    ASSERT_NO_FATAL_FAILURE(Prepare(row));
    ReplayPrepared(row);
  }

  void ReplayPrepared(TitiqTextEditTrace row) {
    const int marks = [mock_client_ getCounter:kMark];
    const int inserts = [mock_client_ getCounter:kInsert];
    Split(row, true, row.selectionAfter);
    EXPECT_EQ([mock_client_ getCounter:kMark], marks + 1);
    NSString *prefix = @(row.prefix);
    NSString *suffix = @(row.suffix);
    EXPECT_TRUE([mock_client_.document isEqualToString:[prefix stringByAppendingString:suffix]]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange,
                             NSMakeRange(prefix.length, suffix.length)));
    NSString *last = @(row.finalSuffix);
    NSString *expected = [prefix stringByAppendingString:last];
    if (row.restored) {
      const auto next = PreeditOutput(row.finalSuffix, static_cast<int>(last.length));
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(next), Return(true)));
      const BOOL consumed = SendKeyEvent(kVK_ANSI_A, controller_, mock_client_, @"a");
      if (!consumed) [mock_client_ insertText:@"a" replacementRange:NSMakeRange(NSNotFound, 0)];
      EXPECT_TRUE(consumed);
      EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange,
                               NSMakeRange(prefix.length, last.length)));
    }
    EXPECT_CALL(*mock_mozc_client_,
                SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
        .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
          *reply = CommitWithUndoId(last);
          return true;
        });
    const BOOL handled = SendKeyEvent(kVK_Return, controller_, mock_client_);
    if (!handled) [mock_client_ insertText:@"\n" replacementRange:NSMakeRange(NSNotFound, 0)];
    EXPECT_TRUE(handled);
    EXPECT_EQ([mock_client_ getCounter:kInsert], inserts + 2);
    EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
    EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(expected.length, 0)));
  }
};

#ifndef TITIQ_TEXTEDIT_STRESS_TEST
TEST_F(TextEditTraceReplay, SegmentTextEdit) { Replay(TitiqSegmentTrace()); }
TEST_F(TextEditTraceReplay, SegmentControl) { Replay(TitiqControlTrace(TitiqSegmentTrace())); }
TEST_F(TextEditTraceReplay, ContinueTextEdit) { Replay(TitiqContinueTrace()); }
TEST_F(TextEditTraceReplay, ContinueControl) { Replay(TitiqControlTrace(TitiqContinueTrace())); }

TEST_F(TextEditTraceReplay, RestoredWord) { Replay(TitiqUndoTrace()); }

TEST_F(TextEditTraceReplay, ReturnToField) {
  const auto row = TitiqReturnFieldTrace();
  ASSERT_NO_FATAL_FAILURE(Prepare(row));
  [controller_ deactivateServer:mock_client_];
  MockClient *other = [[MockClient alloc] init];
  other.document = @"";
  other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
  other.expectedRange = NSMakeRange(0, 0);
  MozcImkInputController *second = OtherController(other);
  [second activateServer:other];
  [second deactivateServer:other];
  [controller_ activateServer:mock_client_];
  ReplayPrepared(row);
  EXPECT_TRUE([other.document isEqualToString:@""]);
  EXPECT_EQ(other.documentMarkedRange.length, 0);
}

#endif  // TITIQ_TEXTEDIT_STRESS_TEST

class TextEditInsertionSafety : public TextEditTraceReplay {
 protected:
  void IgnoreInsert(TitiqTextEditTrace row, bool movesSelection) {
    ASSERT_NO_FATAL_FAILURE(Prepare(row));
    const int marks = [mock_client_ getCounter:kMark];
    mock_client_.refuseInsert = YES;
    // This host claims support, then uses the actual mark for the next write.
    __weak MockClient *app = mock_client_;
    app.beforeMark = ^{ app.ignoresReplacementRange = YES; };
    // The restored case keeps its strict undo expectations from Prepare.
    if (movesSelection && !row.restored) {
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _,
                                         NotNull()))
          .Times(::testing::AtMost(1))
          .WillOnce([this](const auto &, const auto &, auto *) {
            ++reset_count_;
            return false;
          });
    }
    Split(row, false, movesSelection ? row.selectionAfter : row.selectionBefore);
    EXPECT_TRUE([app.document isEqualToString:@(row.converted)]);
    EXPECT_TRUE(NSEqualRanges(app.documentMarkedRange, row.selectionBefore));
    EXPECT_EQ([app getCounter:kMark], marks);

    // Keep the safety failures above. Even when they are unchanged, flag a
    // different outcome from the known replacement of the entire old mark.
    if (movesSelection) {
      NSString *suffix = @(row.suffix);
      const bool preserved = [app.document isEqualToString:@(row.converted)] &&
                             NSEqualRanges(app.documentMarkedRange, row.selectionBefore) &&
                             NSEqualRanges(app.expectedRange, row.selectionAfter) &&
                             [app getCounter:kMark] == marks;
      const bool replaced = [app.document isEqualToString:suffix] &&
                            NSEqualRanges(app.documentMarkedRange, NSMakeRange(0, suffix.length)) &&
                            NSEqualRanges(app.expectedRange, NSMakeRange(suffix.length, 0)) &&
                            [app getCounter:kMark] == marks + 1;
      if (!row.restored) {
        EXPECT_EQ(reset_count_, replaced ? 1 : 0);
      }
      EXPECT_TRUE(preserved || replaced)
          << "document=" << app.document.UTF8String
          << " mark=" << NSStringFromRange(app.documentMarkedRange).UTF8String
          << " selection=" << NSStringFromRange(app.expectedRange).UTF8String
          << " marks=" << [app getCounter:kMark] - marks;
    }
  }

 private:
  int reset_count_ = 0;
};

#ifdef TITIQ_TEXTEDIT_STRESS_TEST
TEST_F(TextEditInsertionSafety, IgnoredInsertWithIdenticalReports) {
  IgnoreInsert(TitiqContinueTrace(), true);
}

TEST_F(TextEditInsertionSafety, IgnoredRestoredInsertWithIdenticalReports) {
  IgnoreInsert(TitiqUndoTrace(), true);
}
#else
TEST_F(TextEditInsertionSafety, IgnoredInsertKeepsSelection) {
  IgnoreInsert(TitiqContinueTrace(), false);
}

TEST_F(TextEditInsertionSafety, IgnoredRestoredInsertKeepsSelection) {
  IgnoreInsert(TitiqUndoTrace(), false);
}

TEST_F(MozcImkInputControllerTest, WritingDirectionFollowsTheRemainingMark) {
  enum Route { kDirectText, kToolResult, kPartial };
  controller_.mode = commands::HIRAGANA;
  for (Route route : {kDirectText, kToolResult, kPartial}) {
    SCOPED_TRACE(route);
    SetDocument(@"", NSMakeRange(0, 0));
    SetCandidatePosition(mock_client_, 50);
    mock_client_.expectedAttributes = @{
      @"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(50, 718)],
      IMKTextOrientationName : @(NO),
    };
    auto reading = route == kPartial ? PreeditOutput("にほんご", 4) : PreeditOutput("にほん", 3);
    *reading.mutable_candidate_window() = FocusedCandidate("日本").candidate_window();
    [controller_ processOutput:&reading client:mock_client_];
    RunCandidateUpdates();
    ASSERT_TRUE(controller_.rendererCommand.application_info()
                    .composition_target()
                    .vertical_writing());

    auto commit = route == kPartial ? PreeditOutput("ご", 1) : commands::Output();
    commit.mutable_result()->set_type(commands::Result::STRING);
    commit.mutable_result()->set_value("日本");
    if (route == kPartial) {
      *commit.mutable_candidate_window() = FocusedCandidate("語").candidate_window();
      [controller_ processOutput:&commit client:mock_client_];
      ASSERT_TRUE([mock_client_.document isEqualToString:@"日本ご"]);
      ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(2, 1)));
      // Send the next key before the renderer measures the new position.
      commands::Context context;
      EXPECT_CALL(*mock_mozc_client_,
                  SendKeyWithContext(HasSpecialKey(commands::KeyEvent::LEFT), _, NotNull()))
          .WillOnce(DoAll(SaveArg<1>(&context), Return(true)));
      SendKeyEvent(kVK_LeftArrow, controller_, mock_client_);
      EXPECT_TRUE(context.vertical_writing());
      continue;
    }

    if (route == kToolResult) {
      [controller_ outputResult:commit];
    } else {
      [controller_ commitText:"日本" client:mock_client_];
    }
    RunCandidateUpdates();
    EXPECT_TRUE([mock_client_.document isEqualToString:@"日本"]);
    EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
    EXPECT_FALSE(controller_.rendererCommand.has_output());
    EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
    EXPECT_FALSE(controller_.rendererCommand.application_info()
                     .composition_target()
                     .has_vertical_writing());
  }
}

TEST_F(MozcImkInputControllerTest, ToolResultKeepsItsOriginalEditAcrossClientQueries) {
  using Command = commands::SessionCommand;
  enum Action { kNormal, kProtected, kAlreadyReserved, kReserve, kActivate, kClick, kNewMark };
  struct Row {
    Action action;
    NSUInteger query;
    bool detached;
    bool visibleMark;
    bool anchor = false;
  };
  const Row rows[] = {{kNormal, 0, false, false},
                      {kProtected, 0, false, true},
                      {kAlreadyReserved, 0, false, false},
                      {kReserve, 1, false, false},
                      {kReserve, 2, false, false},
                      {kReserve, 3, false, false},
                      {kActivate, 1, false, false},
                      {kActivate, 2, false, false},
                      {kActivate, 3, false, false},
                      {kClick, 3, false, false},
                      {kActivate, 4, false, true},
                      {kReserve, 4, true, false},
                      {kNewMark, 4, false, true},
                      {kNewMark, 5, false, true, true}};
  for (bool live : {false, true}) {
    for (const auto &row : rows) {
      SCOPED_TRACE(testing::Message() << live << "/" << row.action << "/" << row.query
                                     << "/" << row.detached << "/" << row.visibleMark);
      ToolResultDocument *first = [[ToolResultDocument alloc] init];
      ToolResultDocument *other = [[ToolResultDocument alloc] init];
      other.otherField = YES;
      other.document = @"別欄";
      other.expectedRange = NSMakeRange(1, 0);
      other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
      mock_client_ = first;
      ToolResultProbe *probe = [[ToolResultProbe alloc] initWithServer:nil delegate:nil client:first];
      controller_ = probe;
      auto client = std::make_unique<mozc::client::ClientMock>();
      mock_mozc_client_ = client.get();
      [controller_ setMozcClient:std::move(client)];
      auto renderer = std::make_unique<MockRenderer>();
      mock_renderer_ = renderer.get();
      [controller_ setRenderer:std::move(renderer)];
      [controller_ activateServer:first];
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      controller_.secureEventInputStateForTest = 0;
      controller_.useZenzContextAcquisitionForTest = false;
      NSMutableString *events = [NSMutableString string];
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
          .WillRepeatedly([&](const auto &, const auto &, auto *) {
            [events appendString:@"R"];
            return true;
          });
      SetDocument(@"前後", NSMakeRange(1, 0));
      auto mark = PreeditOutput("仮", 1);
      mark.set_live_conversion(live);
      if (row.detached) {
        controller_.imkClientForTest = other;
        [controller_ activateServer:other];
        [controller_ processOutput:&mark client:other];
        ASSERT_TRUE([other.document isEqualToString:@"別仮欄"]);
        ASSERT_EQ(other.documentMarkedRange.length, 1);
        controller_.imkClientForTest = first;
        [controller_ activateServer:first];
        [events setString:@""];
      }
      if (row.visibleMark) [controller_ processOutput:&mark client:first];
      if (row.anchor) EXPECT_FALSE([controller_ handleEvent:LeftClick() client:first]);
      if (row.action == kNewMark && !row.anchor) {
        // The field ended its mark without notifying the controller.
        first.documentMarkedRange = NSMakeRange(NSNotFound, 0);
      }
      if (row.action == kProtected) controller_.secureEventInputStateForTest = 1;
      void (^reserve)(void) = ^{
        controller_.mode = commands::HIRAGANA;
        controller_.useLiveConversionForTest = live;
        SetDocument(@"前後", NSMakeRange(1, 0));
        auto old = PreeditOutput("この箸", 3);
        old.set_live_conversion(live);
        [controller_ processOutput:&old client:mock_client_];
        auto split = PreeditOutput("箸", 1);
        split.set_live_conversion(live);
        split.mutable_result()->set_type(commands::Result::STRING);
        split.mutable_result()->set_value("この");
        *split.mutable_candidate_window() = FocusedCandidate("箸").candidate_window();
        mock_client_.afterInsert = ^{ first.expectedRange = NSMakeRange(3, 1); };
        [controller_ processOutput:&split client:mock_client_];
        mock_client_.afterInsert = nil;
        EXPECT_TRUE([first.document isEqualToString:@"前この後"]);
        EXPECT_EQ(first.documentMarkedRange.length, 0);
        first.expectedRange = NSMakeRange(3, 0);
      };
      if (row.action == kAlreadyReserved) reserve();
      probe.events = first.events = other.events = events;
      probe.callbackQuery = row.query;
      if (row.action == kReserve) probe.onClientQuery = reserve;
      if (row.action == kActivate || row.action == kNewMark) {
        probe.onClientQuery = ^{
          controller_.imkClientForTest = other;
          [controller_ activateServer:other];
          if (row.action == kNewMark) {
            SetCandidatePosition(other, 50);
            auto next = PreeditOutput("新", 1);
            next.set_live_conversion(live);
            *next.mutable_candidate_window() = FocusedCandidate("新").candidate_window();
            [controller_ processOutput:&next client:other];
            EXPECT_TRUE([other.document isEqualToString:@"別新欄"]);
            EXPECT_TRUE(controller_.rendererCommand.output().has_candidate_window());
          }
        };
      }
      if (row.action == kClick) {
        probe.onClientQuery = ^{ EXPECT_FALSE([controller_ handleEvent:LeftClick() client:first]); };
      }

      const char *insert = "insertText:replacementRange:";
      const char *mark_text = "setMarkedText:selectionRange:replacementRange:";
      const char *read_selection = "selectedRange";
      const char *read_body = "attributedSubstringFromRange:";
      const int first_insertions = [first getCounter:insert];
      const int other_insertions = [other getCounter:insert];
      const int selection_reads = [first getCounter:read_selection];
      const int body_reads = [first getCounter:read_body];
      const int mark_reads = [first getCounter:"markedRange"];
      // A non-zero requested caret would make a public reversible commit
      // query the selection. It may not do that while input is protected.
      [controller_ outputResult:CommitWithUndoId(@"補", row.action == kProtected ? -1 : 0)];
      const bool should_commit = row.action == kNormal || row.action == kProtected;
      const bool should_resume = row.action == kReserve || row.action == kAlreadyReserved;
      NSString *expected = should_commit ? @"前補後" :
                           should_resume ? @"前この後" : row.visibleMark ? @"前仮後" : @"前後";
      EXPECT_TRUE([first.document isEqualToString:expected]);
      NSString *other_expected = row.action == kNewMark ? @"別新欄" : row.detached ? @"別仮欄" : @"別欄";
      EXPECT_TRUE([other.document isEqualToString:other_expected]);
      EXPECT_EQ([first getCounter:insert] - first_insertions, should_commit || row.action == kReserve);
      EXPECT_EQ([other getCounter:insert] - other_insertions, 0);
      EXPECT_EQ(first.documentMarkedRange.length,
                (row.action == kActivate && row.visibleMark) || row.anchor ? 1 : 0);
      if (row.query) {
        EXPECT_TRUE(probe.onClientQuery == nil);
        NSString *tail = [events componentsSeparatedByString:@"]"].lastObject;
        EXPECT_FALSE([tail containsString:@"I"] || [tail containsString:@"i"] ||
                     [tail containsString:@"M"] || [tail containsString:@"m"]);
      } else if (row.action == kAlreadyReserved) {
        EXPECT_EQ(events.length, 0);
      }
      if (row.action == kProtected || row.action == kAlreadyReserved) {
        EXPECT_EQ([first getCounter:read_selection], selection_reads);
        EXPECT_EQ([first getCounter:read_body], body_reads);
        EXPECT_EQ([first getCounter:"markedRange"] - mark_reads, row.action == kProtected ? 1 : 0);
      }
      if (row.action == kNewMark) {
        NSString *tail = [events componentsSeparatedByString:@"]"].lastObject;
        EXPECT_FALSE([tail containsString:@"R"]);
        EXPECT_EQ([first getCounter:read_body], body_reads);
        EXPECT_EQ([first getCounter:read_selection], selection_reads);
        EXPECT_EQ([first getCounter:"markedRange"] - mark_reads, row.anchor ? 0 : 1);
        EXPECT_TRUE(NSEqualRanges(other.documentMarkedRange, NSMakeRange(1, 1)));
        EXPECT_TRUE([[(NSAttributedString *)[controller_ composedString:other] string]
            isEqualToString:@"新"]);
        const auto &window = controller_.rendererCommand.output().candidate_window();
        EXPECT_EQ(window.candidate_size(), 1);
        if (window.candidate_size()) EXPECT_EQ(window.candidate(0).value(), "新");
      }
      std::fprintf(stderr, "TR200 live=%d action=%d query=%lu detached=%d visible=%d "
                   "trace=%s first=%s other=%s reads=%d,%d,%d\n",
                   live, row.action, (unsigned long)row.query, row.detached, row.visibleMark,
                   events.UTF8String, first.document.UTF8String, other.document.UTF8String,
                   [first getCounter:read_selection] - selection_reads,
                   [first getCounter:read_body] - body_reads,
                   [first getCounter:"markedRange"] - mark_reads);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
      if (row.action == kNewMark) {
        [events setString:@""];
        const int commits = [other getCounter:insert];
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
            .WillOnce([&](const auto &key, const auto &, auto *reply) {
              [events appendString:@"K"];
              EXPECT_EQ(key.key_code(), 'i');
              EXPECT_TRUE([[(NSAttributedString *)[controller_ composedString:other] string]
                  isEqualToString:@"新"]);
              EXPECT_TRUE(NSEqualRanges(other.documentMarkedRange, NSMakeRange(1, 1)));
              *reply = PreeditOutput("新い", 2);
              reply->set_live_conversion(live);
              return true;
            });
        EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, other, @"i"));
        EXPECT_TRUE([other.document isEqualToString:@"別新い欄"]);
        EXPECT_TRUE(NSEqualRanges(other.documentMarkedRange, NSMakeRange(1, 2)));
        EXPECT_EQ([other getCounter:insert], commits);
        std::fprintf(stderr, "TR200-mark live=%d query=%lu trace=%s other=%s commits=%d\n",
                     live, (unsigned long)row.query, events.UTF8String, other.document.UTF8String,
                     [other getCounter:insert] - commits);
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
      }
      if (!should_resume) continue;

      [events setString:@""];
      const int prior_marks = [first getCounter:mark_text];
      const int prior_commits = [first getCounter:insert];
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce([&](const auto &key, const auto &, auto *reply) {
            [events appendString:@"K"];
            EXPECT_EQ(key.key_code(), 'i');
            EXPECT_TRUE([first.document isEqualToString:@"前この箸後"]);
            EXPECT_TRUE(NSEqualRanges(first.documentMarkedRange, NSMakeRange(3, 1)));
            EXPECT_EQ([first getCounter:mark_text], prior_marks + 1);
            *reply = PreeditOutput("箸い", 2);
            reply->set_live_conversion(live);
            return true;
          });
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, first, @"i"));
      EXPECT_TRUE([first.document isEqualToString:@"前この箸い後"]);
      EXPECT_TRUE(NSEqualRanges(first.documentMarkedRange, NSMakeRange(3, 2)));
      EXPECT_EQ([first getCounter:mark_text], prior_marks + 2);
      EXPECT_EQ([first getCounter:insert], prior_commits);
      std::fprintf(stderr, "TR200-resume live=%d action=%d query=%lu detached=%d trace=%s "
                   "first=%s marks=%d commits=%d\n", live, row.action, (unsigned long)row.query,
                   row.detached, events.UTF8String, first.document.UTF8String,
                   [first getCounter:mark_text] - prior_marks, [first getCounter:insert] - prior_commits);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, ToolResultKeepsPrivacyAndNewUndoAcrossClientQueries) {
  using Command = commands::SessionCommand;
  enum Route { kProtectUnanchored, kProtectAnchored, kNewUndo };
  const char *insert = "insertText:replacementRange:";
  const char *mark = "setMarkedText:selectionRange:replacementRange:";
  const char *selection = "selectedRange";
  const char *text = "attributedSubstringFromRange:";
  for (bool live : {false, true}) {
    for (auto route : {kProtectUnanchored, kProtectAnchored, kNewUndo}) {
      SCOPED_TRACE(testing::Message() << live << "/" << route);
      MockClient *first = [[MockClient alloc] init];
      MockClient *other = [[MockClient alloc] init];
      MockClient *detached = [[MockClient alloc] init];
      mock_client_ = first;
      ToolResultProbe *probe =
          [[ToolResultProbe alloc] initWithServer:nil delegate:nil client:first];
      controller_ = probe;
      auto client = std::make_unique<mozc::client::ClientMock>();
      mock_mozc_client_ = client.get();
      [controller_ setMozcClient:std::move(client)];
      auto renderer = std::make_unique<MockRenderer>();
      mock_renderer_ = renderer.get();
      [controller_ setRenderer:std::move(renderer)];
      [controller_ activateServer:first];
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      controller_.secureEventInputStateForTest = 0;
      controller_.useZenzContextAcquisitionForTest = false;
      SetDocument(@"前後", NSMakeRange(1, 0));
      other.document = @"前後";
      other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
      other.expectedRange = NSMakeRange(1, 0);

      auto shown = PreeditOutput("仮", 1);
      shown.set_live_conversion(live);
      if (route == kNewUndo) {
        // A third field provides the interrupted mark that makes begin-edit
        // query the client. The new active field starts with no such mark.
        detached.document = @"別欄";
        detached.documentMarkedRange = NSMakeRange(NSNotFound, 0);
        detached.expectedRange = NSMakeRange(1, 0);
        controller_.imkClientForTest = detached;
        [controller_ activateServer:detached];
        [controller_ processOutput:&shown client:detached];
        ASSERT_TRUE([detached.document isEqualToString:@"別仮欄"]);
        controller_.imkClientForTest = first;
        [controller_ activateServer:first];
      } else {
        [controller_ processOutput:&shown client:first];
        if (route == kProtectAnchored)
          EXPECT_FALSE([controller_ handleEvent:LeftClick() client:first]);
      }

      const auto stale = CommitWithUndoId(@"補", route == kNewUndo ? 0 : -1);
      const auto fresh = route == kNewUndo ? CommitWithUndoId(@"補") : commands::Output();
      __block int callbacks = 0;
      __block int selection_at_flip = -1;
      __block int text_at_flip = -1;
      int resets = 0;
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
      if (route != kProtectUnanchored) {
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
            .Times(route == kNewUndo ? ::testing::Exactly(1) : ::testing::AtMost(1))
            .WillRepeatedly([&](const auto &, const auto &, auto *) { ++resets; return true; });
      }

      NSString *before = first.document;
      const NSRange before_mark = first.documentMarkedRange;
      const int first_writes = [first getCounter:insert];
      const int first_marks = [first getCounter:mark];
      const int first_metadata = [first getCounter:"markedRange"];
      // Q4: sameEdit's getter after the first mark query, or, with no
      // composition and an unrelated detached mark, beginClientEdit's getter.
      // Q5: anchored canCheckDocumentInClient's getter, before any host read.
      probe.callbackQuery = route == kProtectAnchored ? 5 : 4;
      probe.onClientQuery = ^{
        ++callbacks;
        if (route == kNewUndo) {
          controller_.imkClientForTest = other;
          [controller_ activateServer:other];
          [controller_ processOutput:&fresh client:other];
          EXPECT_TRUE([other.document isEqualToString:@"前補後"]);
        } else {
          selection_at_flip = [first getCounter:selection];
          text_at_flip = [first getCounter:text];
          controller_.secureEventInputStateForTest = 1;
        }
      };
      [controller_ outputResult:stale];
      EXPECT_EQ(callbacks, 1);
      EXPECT_TRUE(probe.onClientQuery == nil);
      probe.onClientQuery = nil;
      EXPECT_EQ([first getCounter:mark], first_marks);
      if (route != kNewUndo) {
        const int selections = [first getCounter:selection] - selection_at_flip;
        const int texts = [first getCounter:text] - text_at_flip;
        EXPECT_EQ(selections, 0);
        EXPECT_EQ(texts, 0);
        EXPECT_EQ([first getCounter:"markedRange"] - first_metadata, route == kProtectAnchored ? 0 : 1);
        if (route == kProtectAnchored) {
          EXPECT_TRUE([first.document isEqualToString:before]);
          EXPECT_TRUE(NSEqualRanges(first.documentMarkedRange, before_mark));
          EXPECT_EQ([first getCounter:insert], first_writes);
        } else {
          EXPECT_TRUE([first.document isEqualToString:@"前補後"]);
          EXPECT_EQ(first.documentMarkedRange.length, 0);
          EXPECT_EQ([first getCounter:insert], first_writes + 1);
          EXPECT_EQ(first.lastInsertedReplacementRange.location, NSNotFound);
          // Lift protection only to prove a new Undo target was not registered.
          controller_.secureEventInputStateForTest = 0;
          [controller_ invokeUndo:first];
        }
        std::fprintf(stderr, "TR200-ui live=%d route=%d callbacks=%d writes=%d reads=%d,%d,%d resets=%d\n",
                     live, route, callbacks, [first getCounter:insert] - first_writes,
                     selections, texts,
                     [first getCounter:"markedRange"] - first_metadata, resets);
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
        continue;
      }

      EXPECT_TRUE([first.document isEqualToString:before]);
      EXPECT_TRUE(NSEqualRanges(first.documentMarkedRange, before_mark));
      EXPECT_EQ([first getCounter:insert], first_writes);
      EXPECT_TRUE([detached.document isEqualToString:@"別仮欄"]);
      EXPECT_TRUE(NSEqualRanges(detached.documentMarkedRange, NSMakeRange(1, 1)));
      EXPECT_TRUE([other.document isEqualToString:@"前補後"]);
      EXPECT_TRUE(NSEqualRanges(other.expectedRange, NSMakeRange(2, 0)));
      EXPECT_EQ(other.documentMarkedRange.length, 0);
      EXPECT_EQ([other getCounter:insert], 1);
      EXPECT_EQ(resets, 1);
      ASSERT_NE(stale.result().undo_id(), fresh.result().undo_id());
      Mock::VerifyAndClearExpectations(mock_mozc_client_);

      mock_client_ = other;  // ExpectSuccessfulUndo checks the latest (fresh) ID.
      auto undo = UndoOutput(-1, 1);
      undo.set_live_conversion(live);
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
      ExpectSuccessfulUndo(undo);
      [controller_ invokeUndo:other];
      EXPECT_TRUE([other.document isEqualToString:@"前よみ後"]);
      EXPECT_TRUE(NSEqualRanges(other.documentMarkedRange, NSMakeRange(1, 2)));
      EXPECT_TRUE([first.document isEqualToString:before]);
      EXPECT_TRUE([detached.document isEqualToString:@"別仮欄"]);
      std::fprintf(stderr, "TR200-ui live=%d route=%d callbacks=%d old_writes=%d resets=%d undo=%s\n",
                   live, route, callbacks, [first getCounter:insert] - first_writes, resets,
                   other.document.UTF8String);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, SplitCommitNeedsAnObservedTransitionAndVerifiedDestination) {
  enum Host { kMarkAlreadyHidden, kMovedCaret, kOldSuffix, kChangedPrefix, kRetry };
  for (bool live : {false, true}) {
    for (Host host : {kMarkAlreadyHidden, kMovedCaret, kOldSuffix, kChangedPrefix, kRetry}) {
      SCOPED_TRACE(testing::Message() << live << "/" << host);
      mock_client_ = [[MockClient alloc] init];
      SetUpController();
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      SetDocument(@"前後", NSMakeRange(1, 0));
      const auto old = PreeditOutput("この箸", 3);
      [controller_ processOutput:&old client:mock_client_];
      ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 3)));
      mock_client_.hideMarkedRange = host == kMarkAlreadyHidden;
      const NSRange caret = NSMakeRange(host == kMovedCaret ? 4 : 3, 0);
      __weak MockClient *app = mock_client_;
      mock_client_.afterInsert = ^{
        app.hideMarkedRange = YES;
        app.expectedRange = caret;
        if (host == kRetry) app.readsNil = YES;
        if (host == kOldSuffix) app.document = @"前この箸後";
        if (host == kChangedPrefix) app.document = @"前その後";
      };
      const char *mark = "setMarkedText:selectionRange:replacementRange:";
      const int marks = [mock_client_ getCounter:mark];
      auto split = PreeditOutput("箸", 1);
      split.mutable_result()->set_type(commands::Result::STRING);
      split.mutable_result()->set_value("この");
      [controller_ processOutput:&split client:mock_client_];
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 1);
      EXPECT_EQ([mock_client_ getCounter:mark], marks);
      EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, caret));
      NSString *expected = host == kOldSuffix ? @"前この箸後" :
                           host == kChangedPrefix ? @"前その後" : @"前この後";
      EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
      if (host == kRetry) {
        mock_client_.afterInsert = nil;
        mock_client_.readsNil = NO;
        EXPECT_FALSE(SendKeyEvent(kVK_LeftArrow, controller_, mock_client_));
        EXPECT_EQ([mock_client_ getCounter:mark], marks);
        // Only a fresh report of no mark may authorize this retry.
        mock_client_.hideMarkedRange = NO;
        EXPECT_CALL(*mock_mozc_client_,
                    SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
            .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
              *reply = CommitWithUndoId(@"箸");
              return true;
            });
        EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_));
        EXPECT_EQ([mock_client_ getCounter:mark], marks + 1);
        EXPECT_TRUE([mock_client_.document isEqualToString:@"前この箸後"]);
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
      }
    }
  }
}

TEST_F(MozcImkInputControllerTest, SplitCommitNeverUsesTheMovedSelectionForItsPreedit) {
  enum Host { kSameCaret, kMovedCaret, kSelectedSuffix, kProtectionStarts, kKeepsOldText };
  for (bool live : {false, true}) {
    for (Host host : {kSameCaret, kMovedCaret, kSelectedSuffix, kProtectionStarts,
                      kKeepsOldText}) {
      SCOPED_TRACE(testing::Message() << live << "/" << host);
      mock_client_ = [[MockClient alloc] init];
      SetUpController();
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      SetDocument(@"前後", NSMakeRange(1, 0));
      auto old = PreeditOutput("この箸", 3);
      old.set_live_conversion(live);
      [controller_ processOutput:&old client:mock_client_];
      ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 3)));
      const NSRange destination = host == kSameCaret || host == kKeepsOldText ? NSMakeRange(3, 0)
                                  : host == kMovedCaret ? NSMakeRange(4, 0)
                                                       : NSMakeRange(3, 1);
      __block int selections_at_insert = -1;
      __block int texts_at_insert = -1;
      mock_client_.afterInsert = ^{
        mock_client_.afterInsert = nil;
        selections_at_insert = [mock_client_ getCounter:"selectedRange"];
        texts_at_insert = [mock_client_ getCounter:"attributedSubstringFromRange:"];
        mock_client_.expectedRange = destination;
        // The app kept the old spelling but ended its mark at exactly the
        // expected continuation caret. The visible prefix alone is not proof.
        if (host == kKeepsOldText) mock_client_.document = @"前この箸後";
        if (host == kProtectionStarts) controller_.secureEventInputStateForTest = 1;
      };
      auto split = PreeditOutput("箸", 1);
      split.set_live_conversion(live);
      split.mutable_result()->set_type(commands::Result::STRING);
      split.mutable_result()->set_value("この");
      [controller_ processOutput:&split client:mock_client_];
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 1);
      if (host == kSameCaret) {
        EXPECT_TRUE([mock_client_.document isEqualToString:@"前この箸後"]);
        EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(3, 1)));
      } else {
        EXPECT_TRUE([mock_client_.document isEqualToString:
                     host == kKeepsOldText ? @"前この箸後" : @"前この後"]);
        EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, destination));
        EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
      }
      if (host == kProtectionStarts) {
        EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selections_at_insert);
        EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], texts_at_insert);
      }
    }
  }
}

TEST_F(MozcImkInputControllerTest, SplitCommitRecoversOnlyTheUnwrittenPartBeforeTheNextKey) {
  enum Host { kUnnotified, kNotified, kProtects };
  for (bool live : {false, true}) {
    for (bool reconnect : {false, true}) {
      for (Host host : {kUnnotified, kNotified, kProtects}) {
        SCOPED_TRACE(testing::Message() << live << "/" << reconnect << "/" << host);
        mock_client_ = [[MockClient alloc] init];
        SetUpController();
        controller_.mode = commands::HIRAGANA;
        controller_.useLiveConversionForTest = live;
        SetDocument(@"前後", NSMakeRange(1, 0));
        auto old = PreeditOutput("この箸", 3);
        old.set_live_conversion(live);
        [controller_ processOutput:&old client:mock_client_];
        mock_client_.afterInsert = ^{
          mock_client_.afterInsert = nil;
          if (host == kNotified) [controller_ handleEvent:LeftClick() client:mock_client_];
          if (host == kProtects) controller_.secureEventInputStateForTest = 1;
          mock_client_.expectedRange = NSMakeRange(3, 1);
        };
        auto split = PreeditOutput("箸", 1);
        split.set_live_conversion(live);
        split.mutable_result()->set_type(commands::Result::STRING);
        split.mutable_result()->set_value("この");
        [controller_ processOutput:&split client:mock_client_];
        ASSERT_TRUE([mock_client_.document isEqualToString:@"前この後"]);
        ASSERT_EQ(mock_client_.documentMarkedRange.length, 0);

        // Navigation at the wrong destination is left to the application.
        const int selection_reads = [mock_client_ getCounter:"selectedRange"];
        const int text_reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
        EXPECT_FALSE(SendKeyEvent(kVK_LeftArrow, controller_, mock_client_));
        EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(3, 1)));
        if (host == kProtects) {
          EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selection_reads);
          EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], text_reads);
          controller_.secureEventInputStateForTest = 0;
        }
        Mock::VerifyAndClearExpectations(mock_mozc_client_);

        mock_client_.expectedRange = NSMakeRange(3, 0);
        int sends = 0;
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
            .Times(reconnect ? 2 : 1)
            .WillRepeatedly([&](const auto &key, const auto &, auto *reply) {
              EXPECT_EQ(key.key_code(), 'i');
              ++sends;
              EXPECT_TRUE([mock_client_.document isEqualToString:@"前この箸後"]);
              if (reconnect && sends == 1) {
                EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(3, 1)));
                reply->set_error_code(commands::Output::RESTORE_FAILED);
                return false;
              }
              EXPECT_EQ(mock_client_.documentMarkedRange.length, reconnect ? 0 : 1);
              *reply = reconnect ? PreeditOutput("い", 1) : PreeditOutput("箸い", 2);
              reply->set_live_conversion(live);
              return true;
            });
        EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
        EXPECT_TRUE([mock_client_.document isEqualToString:@"前この箸い後"]);
        EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange,
                                  reconnect ? NSMakeRange(4, 1) : NSMakeRange(3, 2)));
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
        auto commit = CommitWithUndoId(reconnect ? @"い" : @"箸い");
        EXPECT_CALL(*mock_mozc_client_,
                    SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
            .WillOnce(DoAll(SetArgPointee<2>(commit), Return(true)));
        EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_, @"\r"));
        EXPECT_TRUE([mock_client_.document isEqualToString:@"前この箸い後"]);
        EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
        EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], reconnect ? 3 : 2);
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
      }
    }
  }
}

TEST_F(MozcImkInputControllerTest, SplitNextKeyChoosesTheCurrentRecoveryRecordOnce) {
  using Command = commands::SessionCommand;
  enum Host { kKeepsMark, kEndsMark, kChangesCandidates, kChangesField };
  for (bool live : {false, true}) {
    for (bool secure : {false, true}) {
      for (Host host : {kKeepsMark, kEndsMark, kChangesCandidates, kChangesField}) {
        SCOPED_TRACE(testing::Message() << live << "/" << secure << "/" << host);
        mock_client_ = [[MockClient alloc] init];
        SetUpController();
        controller_.mode = commands::HIRAGANA;
        controller_.useLiveConversionForTest = live;
        SetDocument(@"前後", NSMakeRange(1, 0));
        auto old = PreeditOutput("この箸", 3);
        old.set_live_conversion(live);
        [controller_ processOutput:&old client:mock_client_];
        auto split = PreeditOutput("箸", 1);
        split.set_live_conversion(live);
        split.mutable_result()->set_type(commands::Result::STRING);
        split.mutable_result()->set_value("この");
        *split.mutable_candidate_window() = FocusedCandidate("箸").candidate_window();
        [controller_ processOutput:&split client:mock_client_];
        ASSERT_TRUE([mock_client_.document isEqualToString:@"前この箸後"]);
        ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(3, 1)));
        MockClient *other = [[MockClient alloc] init];
        other.document = @"別欄";
        other.expectedRange = NSMakeRange(1, 0);
        other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
        controller_.secureEventInputStateForTest = secure;
        controller_.useZenzContextAcquisitionForTest = false;
        if (host == kEndsMark) mock_client_.documentMarkedRange = NSMakeRange(4, 0);
        mock_client_.expectedRange = NSMakeRange(4, 0);
        NSMutableString *trace = [NSMutableString string];
        mock_client_.onSelectionRead = ^{ [trace appendString:@"S"]; };
        mock_client_.onTextRead = ^{ [trace appendString:@"T"]; };
        mock_client_.afterMark = ^{ [trace appendString:@"M"]; };
        mock_client_.afterInsert = ^{ [trace appendString:@"I"]; };
        __block bool firstRead = true;
        mock_client_.onMarkedRange = ^{
          [trace appendString:@"Q"];
          if (!firstRead) return;
          firstRead = false;
          if (host == kChangesCandidates) {
            auto newer = FocusedCandidate("新");
            [controller_ updateCandidates:&newer];
            [trace appendString:@"C"];
          } else if (host == kChangesField) {
            [trace appendString:@"F"];
            controller_.imkClientForTest = other;
            [controller_ activateServer:other];
          }
        };
        const char *selected = "selectedRange";
        const char *text = "attributedSubstringFromRange:";
        const int selections = [mock_client_ getCounter:selected];
        const int texts = [mock_client_ getCounter:text];
        const bool dispatch = host == kKeepsMark || host == kEndsMark;
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
        EXPECT_CALL(*mock_mozc_client_,
                    SendCommandWithContext(Type(Command::RESET_CONTEXT), _, NotNull()))
            .Times(host == kEndsMark || host == kChangesField)
            .WillRepeatedly([&](const auto &, const auto &, auto *) {
              [trace appendString:@"R"];
              return true;
            });
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull())).Times(dispatch)
            .WillRepeatedly([&](const auto &key, const auto &context, auto *reply) {
              [trace appendString:@"K"];
              EXPECT_EQ(key.key_code(), 'i');
              EXPECT_EQ(context.input_field_type() == commands::Context::PASSWORD, secure);
              if (secure) {
                EXPECT_FALSE(context.has_preceding_text() || context.has_zenz_preceding_text());
              }
              EXPECT_TRUE([mock_client_.document isEqualToString:@"前この箸後"]);
              EXPECT_EQ(mock_client_.documentMarkedRange.length, host == kEndsMark ? 0 : 1);
              *reply = host == kEndsMark ? PreeditOutput("い", 1) : PreeditOutput("箸い", 2);
              reply->set_live_conversion(live);
              return true;
            });
        EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
        EXPECT_TRUE([mock_client_.document isEqualToString:dispatch ? @"前この箸い後" : @"前この箸後"]);
        const NSRange mark = host == kEndsMark ? NSMakeRange(4, 1)
                             : host == kKeepsMark ? NSMakeRange(3, 2)
                                                  : NSMakeRange(3, 1);
        EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, mark));
        EXPECT_TRUE([other.document isEqualToString:@"別欄"]);
        EXPECT_EQ(other.documentMarkedRange.length, 0);
        EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 1);
        EXPECT_FALSE([trace containsString:@"I"]);
        if (host == kChangesCandidates) {
          const auto &window = controller_.rendererCommand.output().candidate_window();
          ASSERT_EQ(window.candidate_size(), 1);
          EXPECT_EQ(window.candidate(0).value(), "新");
        }
        if (secure) {
          EXPECT_EQ([mock_client_ getCounter:selected], selections);
          EXPECT_EQ([mock_client_ getCounter:text], texts);
        }
        std::fprintf(stderr, "NEXT23 live=%d secure=%d host=%d trace=%s text=%s mark=%lu,%lu reads=%d,%d\n",
                     live, secure, host, trace.UTF8String, mock_client_.document.UTF8String,
                     (unsigned long)mock_client_.documentMarkedRange.location,
                     (unsigned long)mock_client_.documentMarkedRange.length,
                     [mock_client_ getCounter:selected] - selections,
                     [mock_client_ getCounter:text] - texts);
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
      }
    }
  }
}

TEST_F(MozcImkInputControllerTest, UnwrittenNextKeyRechecksTheOldEditAtEachBoundary) {
  using Command = commands::SessionCommand;
  enum Phase { kBeforeReset, kCancelAfterReset, kFirstAfterReset, kAfterMarkRead };
  for (bool live : {false, true}) {
    for (Phase phase : {kBeforeReset, kCancelAfterReset, kFirstAfterReset, kAfterMarkRead}) {
      SCOPED_TRACE(testing::Message() << live << "/" << phase);
      [MozcImkInputController setGlobalRendererReceiver:[[RendererReceiver alloc] init]];
      mock_client_ = [[MockClient alloc] init];
      EditBoundaryProbe *probe =
          [[EditBoundaryProbe alloc] initWithServer:nil delegate:nil client:mock_client_];
      controller_ = probe;
      auto client = std::make_unique<mozc::client::ClientMock>();
      mock_mozc_client_ = client.get();
      [controller_ setMozcClient:std::move(client)];
      auto renderer = std::make_unique<MockRenderer>();
      mock_renderer_ = renderer.get();
      [controller_ setRenderer:std::move(renderer)];
      [controller_ activateServer:mock_client_];
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      controller_.useZenzContextAcquisitionForTest = false;
      SetDocument(@"前後", NSMakeRange(1, 0));
      auto old = PreeditOutput("この箸", 3);
      old.set_live_conversion(live);
      [controller_ processOutput:&old client:mock_client_];
      mock_client_.afterInsert = ^{ mock_client_.expectedRange = NSMakeRange(3, 1); };
      auto split = PreeditOutput("箸", 1);
      split.set_live_conversion(live);
      split.mutable_result()->set_type(commands::Result::STRING);
      split.mutable_result()->set_value("この");
      [controller_ processOutput:&split client:mock_client_];
      mock_client_.afterInsert = nil;
      ASSERT_TRUE([mock_client_.document isEqualToString:@"前この後"]);
      ASSERT_EQ(mock_client_.documentMarkedRange.length, 0);
      ASSERT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(3, 1)));
      const char *marks = "setMarkedText:selectionRange:replacementRange:";
      const int oldMarks = [mock_client_ getCounter:marks];
      MockClient *other = [[MockClient alloc] init];
      other.document = @"別欄";
      other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
      other.expectedRange = NSMakeRange(1, 0);
      probe.mismatchingClient = other;
      NSMutableString *trace = [NSMutableString string];
      probe.trace = trace;
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
      if (phase == kBeforeReset) {
        // Native delegation skips the write. The two initial client checks
        // precede the two active-edit checks, whose second answer differs.
        probe.mismatchAfterClientCalls = 4;
        EXPECT_TRUE(SendKeyEvent(kVK_F13, controller_, mock_client_, @""));
        EXPECT_TRUE([trace isEqualToString:@"QQQQX"]);
      } else {
        EXPECT_CALL(*mock_mozc_client_,
                    SendCommandWithContext(Type(Command::RESET_CONTEXT), _, NotNull()))
            .WillOnce([&](const auto &, const auto &, auto *) {
              [trace appendString:@"R"];
              if (phase == kFirstAfterReset) {
                probe.mismatchAfterClientCalls = 2;
              } else if (phase == kAfterMarkRead) {
                mock_client_.onMarkedRange = ^{
                  [trace appendString:@"D"];
                  probe.mismatchAfterClientCalls = 2;
                };
              }
              return true;
            });
        if (phase == kCancelAfterReset) {
          EXPECT_TRUE(SendKeyEvent(kVK_Escape, controller_, mock_client_));
        } else {
          EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
        }
        NSString *suffix = phase == kCancelAfterReset ? @"R"
                           : phase == kFirstAfterReset ? @"RQQX" : @"RQQDQQX";
        EXPECT_TRUE([trace hasSuffix:suffix]);
      }
      EXPECT_EQ(probe.returnedMismatch, phase != kCancelAfterReset);
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前この後"]);
      EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(3, 1)));
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 1);
      EXPECT_EQ([mock_client_ getCounter:marks], oldMarks);
      EXPECT_TRUE([other.document isEqualToString:@"別欄"]);
      EXPECT_FALSE(controller_.rendererCommand.output().has_candidate_window());
      std::fprintf(stderr, "OWN47 live=%d phase=%d trace=%s\n", live, phase, trace.UTF8String);
      mock_client_.onMarkedRange = nil;
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, SplitCommitUsesTheResultCaretInUtf16) {
  for (bool use_result_caret : {false, true}) {
    SCOPED_TRACE(use_result_caret);
    mock_client_ = [[MockClient alloc] init];
    SetUpController();
    controller_.mode = commands::HIRAGANA;
    SetDocument(@"前後", NSMakeRange(1, 0));
    auto old = PreeditOutput("😀本箸", 3);
    [controller_ processOutput:&old client:mock_client_];
    ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 4)));
    mock_client_.afterInsert = ^{
      mock_client_.afterInsert = nil;
      if (use_result_caret) mock_client_.expectedRange = NSMakeRange(3, 0);
    };
    auto split = PreeditOutput("箸", 1);
    split.mutable_result()->set_type(commands::Result::STRING);
    split.mutable_result()->set_value("😀本");
    split.mutable_result()->set_cursor_offset(-1);  // After 😀, before 本.
    [controller_ processOutput:&split client:mock_client_];
    if (use_result_caret) {
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前😀箸本後"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(3, 1)));
    } else {
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前😀本後"]);
      EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
    }
  }
}

TEST_F(MozcImkInputControllerTest, SplitCommitDoesNotFollowAReusedControllerToAnotherField) {
  SetDocument(@"前後", NSMakeRange(1, 0));
  controller_.mode = commands::HIRAGANA;
  auto old = PreeditOutput("この箸", 3);
  [controller_ processOutput:&old client:mock_client_];
  mock_client_.afterInsert = ^{
    mock_client_.afterInsert = nil;
    mock_client_.expectedRange = NSMakeRange(3, 1);
  };
  auto split = PreeditOutput("箸", 1);
  split.mutable_result()->set_type(commands::Result::STRING);
  split.mutable_result()->set_value("この");
  [controller_ processOutput:&split client:mock_client_];
  ASSERT_TRUE([mock_client_.document isEqualToString:@"前この後"]);

  MockClient *other = [[MockClient alloc] init];
  [other setDocument:@"前この後"];
  other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
  other.expectedRange = NSMakeRange(3, 0);
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _, NotNull()))
      .Times(2);
  controller_.imkClientForTest = other;
  [controller_ activateServer:other];
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("い", 1)), Return(true)));
  EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, other, @"i"));
  EXPECT_TRUE([other.document isEqualToString:@"前このい後"]);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前この後"]);
  controller_.imkClientForTest = mock_client_;
  mock_client_.expectedRange = NSMakeRange(3, 0);
  [controller_ activateServer:mock_client_];
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("う", 1)), Return(true)));
  EXPECT_TRUE(SendKeyEvent(kVK_ANSI_U, controller_, mock_client_, @"u"));
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前このう後"]);
  EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 1);
}

TEST_F(MozcImkInputControllerTest, SplitCommitCannotResumeAfterAnotherControllerTakesFocus) {
  for (bool switch_during_insertion : {false, true}) {
    SCOPED_TRACE(switch_during_insertion);
    mock_client_ = [[MockClient alloc] init];
    SetUpController();
    SetDocument(@"前後", NSMakeRange(1, 0));
    controller_.mode = commands::HIRAGANA;
    auto old = PreeditOutput("この箸", 3);
    [controller_ processOutput:&old client:mock_client_];
    MockClient *other = [[MockClient alloc] init];
    MozcImkInputController *other_controller =
        [[MozcImkInputController alloc] initWithServer:nil delegate:nil client:other];
    [other_controller setMozcClient:std::make_unique<mozc::client::ClientMock>()];
    [other_controller setRenderer:std::make_unique<MockRenderer>()];
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _, NotNull()))
        .Times(1);
    mock_client_.afterInsert = ^{
      mock_client_.afterInsert = nil;
      mock_client_.expectedRange = NSMakeRange(3, 1);
      if (switch_during_insertion) [other_controller activateServer:other];
    };
    auto split = PreeditOutput("箸", 1);
    split.mutable_result()->set_type(commands::Result::STRING);
    split.mutable_result()->set_value("この");
    [controller_ processOutput:&split client:mock_client_];
    ASSERT_TRUE([mock_client_.document isEqualToString:@"前この後"]);
    if (!switch_during_insertion) [other_controller activateServer:other];
    mock_client_.expectedRange = NSMakeRange(3, 0);
    [controller_ activateServer:mock_client_];
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("い", 1)), Return(true)));
    EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
    EXPECT_TRUE([mock_client_.document isEqualToString:@"前このい後"]);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, SplitCommitBlocksReentrantServerRequestsDuringFirstWrite) {
  for (bool during_lookup : {false, true}) {
    SCOPED_TRACE(during_lookup);
    mock_client_ = [[MockClient alloc] init];
    SetUpController();
    controller_.mode = commands::HIRAGANA;
    SetDocument(@"前後", NSMakeRange(1, 0));
    auto old = PreeditOutput("この箸", 3);
    [controller_ processOutput:&old client:mock_client_];
    auto split = PreeditOutput("箸", 1);
    split.mutable_result()->set_type(commands::Result::STRING);
    split.mutable_result()->set_value("この");

    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _, _))
        .Times(1);
    void (^native_key)() = ^{
      mock_client_.afterInsert = nil;
      mock_client_.onMarkedRange = nil;
      const NSRange chosen = NSMakeRange(during_lookup ? 4 : 3, 1);
      mock_client_.expectedRange = chosen;
      EXPECT_FALSE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
      commands::SessionCommand stale;
      stale.set_type(commands::SessionCommand::SUBMIT_CANDIDATE);
      stale.set_id(0);
      [controller_ sendCommand:stale];
      [controller_ commitComposition:mock_client_];
      [controller_ outputResult:CommitWithUndoId(@"箸")];
      // The application applies the key and reports the old caret and length.
      [mock_client_ insertText:@"i" replacementRange:chosen];
      mock_client_.expectedRange = NSMakeRange(3, 0);
    };
    if (during_lookup) {
      mock_client_.onMarkedRange = native_key;
    } else {
      mock_client_.afterInsert = native_key;
    }
    [controller_ processOutput:&split client:mock_client_];
    EXPECT_TRUE([mock_client_.document isEqualToString:during_lookup ? @"前この箸i" : @"前このi"]);
    EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
    EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], during_lookup ? 1 : 2);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, SplitCommitChecksTheCaretAfterReadingTheLastMark) {
  controller_.mode = commands::HIRAGANA;
  SetDocument(@"前後", NSMakeRange(1, 0));
  auto old = PreeditOutput("この箸", 3);
  [controller_ processOutput:&old client:mock_client_];
  auto split = PreeditOutput("箸", 1);
  split.mutable_result()->set_type(commands::Result::STRING);
  split.mutable_result()->set_value("この");
  mock_client_.ignoresReplacementRange = YES;
  __block bool read_body = false;
  mock_client_.afterInsert = ^{
    mock_client_.afterInsert = nil;
    mock_client_.onTextRead = ^{ read_body = true; };
    mock_client_.onMarkedRange = ^{
      if (read_body) mock_client_.expectedRange = NSMakeRange(3, 1);
    };
  };
  [controller_ processOutput:&split client:mock_client_];
  EXPECT_TRUE(read_body);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前この後"]);
  EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(3, 1)));
  EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
}

TEST_F(MozcImkInputControllerTest, SplitCommitBlocksReentrantRequestsWhileMarkingItsRemainder) {
  for (bool deferred : {false, true}) {
    SCOPED_TRACE(deferred);
    mock_client_ = [[MockClient alloc] init];
    SetUpController();
    controller_.mode = commands::HIRAGANA;
    SetDocument(@"前後", NSMakeRange(1, 0));
    auto old = PreeditOutput("この箸", 3);
    [controller_ processOutput:&old client:mock_client_];
    auto split = PreeditOutput("箸", 1);
    split.mutable_result()->set_type(commands::Result::STRING);
    split.mutable_result()->set_value("この");
    if (deferred) {
      mock_client_.afterInsert = ^{
        mock_client_.afterInsert = nil;
        mock_client_.expectedRange = NSMakeRange(3, 1);
      };
    }
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _, _))
        .Times(1);
    mock_client_.afterMark = ^{
      mock_client_.afterMark = nil;
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(3, 1)));
      mock_client_.expectedRange = NSMakeRange(4, 1);
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_A, controller_, mock_client_, @"a"));
      commands::SessionCommand stale;
      stale.set_type(commands::SessionCommand::SUBMIT_CANDIDATE);
      stale.set_id(0);
      [controller_ sendCommand:stale];
      [controller_ outputResult:CommitWithUndoId(@"箸")];
      mock_client_.afterInsert = ^{
        mock_client_.afterInsert = nil;
        EXPECT_TRUE([mock_client_.document isEqualToString:@"前この箸後"]);
        mock_client_.expectedRange = NSMakeRange(4, 1);
      };
    };
    [controller_ processOutput:&split client:mock_client_];
    if (deferred) {
      ASSERT_TRUE([mock_client_.document isEqualToString:@"前この後"]);
      mock_client_.expectedRange = NSMakeRange(3, 0);
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
    }
    EXPECT_TRUE([mock_client_.document isEqualToString:@"前この箸a"]);
    EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
    EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 3);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, SplitCommitCannotDisableTheNextFreshKey) {
  using Command = commands::SessionCommand;
  for (bool live : {false, true}) {
    for (bool protected_at_start : {false, true}) {
      SCOPED_TRACE(testing::Message() << live << "/" << protected_at_start);
      mock_client_ = [[MockClient alloc] init];
      SetUpController();
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      controller_.secureEventInputStateForTest = protected_at_start;
      SetDocument(@"前後", NSMakeRange(1, 0));
      auto old = PreeditOutput("この箸", 3);
      old.set_live_conversion(live);
      [controller_ processOutput:&old client:mock_client_];
      const int ranges = [mock_client_ getCounter:"selectedRange"];
      const int texts = [mock_client_ getCounter:"attributedSubstringFromRange:"];
      mock_client_.afterInsert = ^{
        mock_client_.afterInsert = nil;
        mock_client_.expectedRange = NSMakeRange(4, 0);
      };
      bool reset_old = false;
      if (protected_at_start) {
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
            .Times(0);
      } else {
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
            .WillOnce([&](const auto &, const auto &, auto *) { return reset_old = true; });
      }
      auto split = PreeditOutput("箸", 1);
      split.set_live_conversion(live);
      split.mutable_result()->set_type(commands::Result::STRING);
      split.mutable_result()->set_value("この");
      [controller_ processOutput:&split client:mock_client_];
      mock_client_.afterInsert = nil;
      ASSERT_STREQ(mock_client_.document.UTF8String, protected_at_start ? "前この箸後" : "前この後");
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], protected_at_start ? 0 : 1);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(4, 0)));
      EXPECT_FALSE(reset_old);

      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce([&](const auto &key, const auto &context, auto *reply) {
            EXPECT_EQ(reset_old, !protected_at_start);
            EXPECT_EQ(key.key_code(), 'i');
            if (protected_at_start) {
              EXPECT_EQ(context.input_field_type(), commands::Context::PASSWORD);
              EXPECT_FALSE(context.has_preceding_text() || context.has_zenz_preceding_text());
            }
            // The session keeps the last clause until it receives a reset.
            *reply = reset_old ? PreeditOutput("い", 1) : PreeditOutput("箸い", 2);
            reply->set_live_conversion(live);
            return true;
          });
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
      const char *expected = protected_at_start ? "前この箸い後" : "前この後い";
      EXPECT_STREQ(mock_client_.document.UTF8String, expected);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange,
                                 protected_at_start ? NSMakeRange(1, 4) : NSMakeRange(4, 1)));
      commands::Output commit;
      commit.set_consumed(true);
      commit.set_live_conversion(live);
      commit.mutable_result()->set_type(commands::Result::STRING);
      commit.mutable_result()->set_value(protected_at_start ? "箸い" : "い");
      EXPECT_CALL(*mock_mozc_client_,
                  SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(commit), Return(true)));
      EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_));
      EXPECT_STREQ(mock_client_.document.UTF8String, expected);
      EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(5, 0)));
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], protected_at_start ? 1 : 2);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
      if (protected_at_start) {
        EXPECT_EQ([mock_client_ getCounter:"selectedRange"], ranges);
        EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], texts);
      }
    }
  }
}

TEST_F(MozcImkInputControllerTest, CommitOnlyFinishesTheEditThatRequestedIt) {
  enum Route { kReturnKey, kSubmit, kUseDisplayedText, kSwitchToDirect };
  SetCandidatePosition(mock_client_, 50);
  const auto check = [&](Route route, bool live, bool type_more, void (^after_insert)() = nil) {
    SCOPED_TRACE(route);
    SCOPED_TRACE(live);
    SCOPED_TRACE(type_more);
    controller_.mode = commands::HIRAGANA;
    controller_.useLiveConversionForTest = live;
    SetDocument(@"", NSMakeRange(0, 0));
    auto reading = route == kUseDisplayedText ? PreeditOutput("日本", 2) : PreeditOutput("にほん", 3);
    reading.set_live_conversion(live);
    *reading.mutable_candidate_window() = FocusedCandidate("日本").candidate_window();
    [controller_ processOutput:&reading client:mock_client_];
    RunCandidateUpdates();
    ExpectCandidate(mock_renderer_, "日本", 50);

    mock_client_.afterInsert = after_insert;
    if (type_more) {
      mock_client_.afterInsert = ^{
        mock_client_.afterInsert = nil;
        auto next = PreeditOutput("あ", 1);
        next.set_live_conversion(live);
        next.set_mode(commands::HIRAGANA);
        *next.mutable_candidate_window() = FocusedCandidate("亜").candidate_window();
        [controller_ processOutput:&next client:mock_client_];
      };
    }
    const int before = [mock_client_ getCounter:"insertText:replacementRange:"];
    commands::Output commit;
    commit.set_consumed(true);
    commit.mutable_result()->set_type(commands::Result::STRING);
    commit.mutable_result()->set_value("日本");
    if (route == kSubmit || route == kUseDisplayedText) {
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::SUBMIT), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(route == kSubmit ? commit : commands::Output()),
                          Return(route == kSubmit)));
      [controller_ commitComposition:mock_client_];
    } else {
      const auto key = route == kReturnKey ? commands::KeyEvent::ENTER : commands::KeyEvent::OFF;
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(HasSpecialKey(key), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(commit), Return(true)));
      if (route == kReturnKey) {
        EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_));
      } else {
        [controller_ switchMode:commands::DIRECT client:mock_client_];
      }
    }
    RunCandidateUpdates();
    EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], before + 1);
    EXPECT_EQ(controller_.mode, route == kSwitchToDirect && !type_more ? commands::DIRECT
                                                                     : commands::HIRAGANA);
    if (type_more) {
      EXPECT_TRUE([mock_client_.document isEqualToString:@"日本あ"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(2, 1)));
      EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"あ"]);
      ExpectCandidate(mock_renderer_, "亜", 50);
      auto more = PreeditOutput("あい", 2);
      more.set_live_conversion(live);
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(more), Return(true)));
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
      EXPECT_TRUE([mock_client_.document isEqualToString:@"日本あい"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(2, 2)));
      commit.mutable_result()->set_value("あい");
      EXPECT_CALL(*mock_mozc_client_,
                  SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(commit), Return(true)));
      EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_));
      RunCandidateUpdates();
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], before + 2);
    }
    EXPECT_TRUE([mock_client_.document isEqualToString:(type_more ? @"日本あい" : @"日本")]);
    EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
    EXPECT_EQ([[controller_ composedString:nil] length], 0);
    EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  };
  for (Route route : {kReturnKey, kSubmit, kUseDisplayedText, kSwitchToDirect}) {
    for (bool live : {false, true}) {
      for (bool type_more : {false, true}) check(route, live, type_more);
    }
  }

  // A nested commit must neither send another SUBMIT nor insert the text twice.
  for (Route route : {kSubmit, kSwitchToDirect}) {
    check(route, false, false, ^{
      mock_client_.afterInsert = nil;
      [controller_ commitComposition:mock_client_];
    });
  }

  // Focus can move before the first new character arrives in the other field.
  MockClient *other = [[MockClient alloc] init];
  other.document = @"別の欄";
  other.expectedRange = NSMakeRange(1, 0);
  other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
  check(kReturnKey, true, false, ^{
    mock_client_.afterInsert = nil;
    controller_.imkClientForTest = other;
    [controller_ activateServer:other];
  });
  EXPECT_EQ(controller_.imkClientForTest, other);
  EXPECT_TRUE([other.document isEqualToString:@"別の欄"]);
  EXPECT_EQ(other.documentMarkedRange.location, NSNotFound);
  EXPECT_EQ([other getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
  EXPECT_FALSE(controller_.rendererCommand.has_output());
}

TEST_F(MozcImkInputControllerTest, NewClientCannotCommitThePreviousClientsComposition) {
  using Command = commands::SessionCommand;
  enum Host { kMarked, kCommitted, kProtected, kSwitchDuringMark };
  for (bool live : {false, true}) {
    for (Host host : {kMarked, kCommitted, kProtected, kSwitchDuringMark}) {
      SCOPED_TRACE(testing::Message() << live << "/" << host);
      mock_client_ = [[MockClient alloc] init];
      SetUpController();
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      SetDocument(@"前後", NSMakeRange(1, 0));
      SetCandidatePosition(mock_client_, 50);
      MockClient *other = [[MockClient alloc] init];
      other.document = @"別の欄";
      other.expectedRange = NSMakeRange(1, 0);
      other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
      auto switchField = ^{
        mock_client_.afterMark = nil;
        controller_.imkClientForTest = other;
        [controller_ activateServer:other];
        [controller_ deactivateServer:mock_client_];  // A's late notification.
      };
      if (host == kSwitchDuringMark) mock_client_.afterMark = switchField;

      auto reading = PreeditOutput("あ", 1);
      reading.set_live_conversion(live);
      *reading.mutable_candidate_window() = FocusedCandidate("亜").candidate_window();
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(reading), Return(true)));
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(Command::RESET_CONTEXT), _, NotNull()))
          .Times(2).WillRepeatedly(Return(true));
      ASSERT_TRUE(SendKeyEvent(kVK_ANSI_A, controller_, mock_client_, @"a"));
      ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 1)));
      if (host != kSwitchDuringMark) {
        // A redraw of the same field keeps its composition, keys and candidates.
        [controller_ activateServer:mock_client_];
        RunCandidateUpdates();
        ExpectCandidate(mock_renderer_, "亜", 50);
        EXPECT_TRUE([[controller_ originalString:mock_client_].string isEqualToString:@"a"]);
        switchField();
      }

      // The host may request a commit before typing anything in B. Neither
      // a successful submit nor the fallback on a missing reply belongs here.
      EXPECT_FALSE(controller_.rendererCommand.has_output());
      EXPECT_EQ([[controller_ composedString:other] length], 0);
      EXPECT_EQ([[controller_ originalString:other] length], 0);
      const bool answered = host == kMarked || host == kProtected;
      int submits = 0;
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(Command::SUBMIT), _, NotNull()))
          .WillRepeatedly([&](const auto &, const auto &, commands::Output *output) {
            ++submits;
            if (!answered) return false;
            output->set_consumed(true);
            output->mutable_result()->set_type(commands::Result::STRING);
            output->mutable_result()->set_value("あ");
            return true;
          });
      [controller_ commitComposition:other];
      EXPECT_EQ(submits, 0);
      EXPECT_TRUE([other.document isEqualToString:@"別の欄"]);
      EXPECT_TRUE(NSEqualRanges(other.expectedRange, NSMakeRange(1, 0)));
      EXPECT_EQ(other.documentMarkedRange.location, NSNotFound);
      EXPECT_EQ([other getCounter:"insertText:replacementRange:"], 0);
      EXPECT_EQ([other getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前あ後"]);

      if (host == kCommitted) {
        // No reply to OFF must not fall back to the old client's text.
        EXPECT_CALL(*mock_mozc_client_,
                    SendKeyWithContext(HasSpecialKey(commands::KeyEvent::OFF), _, NotNull()))
            .WillOnce(Return(false));
        [controller_ switchMode:commands::DIRECT client:other];
        EXPECT_EQ(controller_.mode, commands::DIRECT);
        EXPECT_TRUE([other.document isEqualToString:@"別の欄"]);
        EXPECT_EQ([other getCounter:"insertText:replacementRange:"], 0);
        controller_.mode = commands::HIRAGANA;
      } else {
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
            .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("う", 1)), Return(true)));
        ASSERT_TRUE(SendKeyEvent(kVK_ANSI_U, controller_, other, @"u"));
        EXPECT_TRUE([other.document isEqualToString:@"別うの欄"]);
        EXPECT_TRUE([[controller_ originalString:other].string isEqualToString:@"u"]);
      }

      // The application may have finished A's mark itself while B was active.
      if (host == kCommitted) {
        mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
        mock_client_.expectedRange = NSMakeRange(3, 0);
      }
      const int ranges = [mock_client_ getCounter:"selectedRange"];
      const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
      controller_.secureEventInputStateForTest = host == kProtected;
      controller_.imkClientForTest = mock_client_;
      [controller_ activateServer:mock_client_];
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce([&](const auto &, const auto &context, commands::Output *output) {
            if (host == kProtected) {
              EXPECT_EQ(context.input_field_type(), commands::Context::PASSWORD);
              EXPECT_FALSE(context.has_preceding_text() || context.has_zenz_preceding_text());
            }
            *output = PreeditOutput("い", 1);
            return true;
          });
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
      EXPECT_TRUE([mock_client_.document isEqualToString:(host == kCommitted ? @"前あ後い" : @"前あい後")]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange,
                               NSMakeRange(host == kCommitted ? 3 : 2, 1)));
      EXPECT_TRUE([[controller_ originalString:nil].string isEqualToString:@"i"]);
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], host == kCommitted ? 0 : 1);
      EXPECT_EQ(submits, 0);
      if (host == kProtected) {
        EXPECT_EQ([mock_client_ getCounter:"selectedRange"], ranges);
        EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
      }
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, ActivationCannotOverwriteTheNextFieldsInputPolicy) {
  controller_.mode = commands::HIRAGANA;
  MockClient *second = [[MockClient alloc] init];
  MockClient *last = [[MockClient alloc] init];
  last.bundleIdentifier = @"com.microsoft.Word";  // Must never query the selection.
  last.document = @"前後";
  last.expectedRange = NSMakeRange(1, 0);
  last.documentMarkedRange = NSMakeRange(NSNotFound, 0);
  second.onBundleRead = ^{
    controller_.imkClientForTest = last;
    [controller_ activateServer:last];
  };
  EXPECT_CALL(*mock_mozc_client_, set_client_capability(_))
      .WillOnce([](const commands::Capability &capability) {
        EXPECT_EQ(capability.text_deletion(), commands::Capability::NO_TEXT_DELETION_CAPABILITY);
      });
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT),
                                                       _, NotNull()))
      .Times(2).WillRepeatedly(Return(true));
  controller_.imkClientForTest = second;
  // Before activation and after the next activation, this key is the host's.
  EXPECT_FALSE(SendKeyEvent(kVK_ANSI_A, controller_, second, @"a"));
  [controller_ activateServer:second];
  ASSERT_EQ(controller_.imkClientForTest, last);
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("い", 1)), Return(true)));
  EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, last, @"i"));
  EXPECT_EQ([last getCounter:"selectedRange"], 0);
  EXPECT_FALSE(SendKeyEvent(kVK_ANSI_A, controller_, second, @"a"));
  [controller_ commitComposition:second];
  EXPECT_EQ([[controller_ composedString:second] length], 0);
  EXPECT_EQ([[controller_ originalString:second] length], 0);
  EXPECT_TRUE([[controller_ originalString:last].string isEqualToString:@"i"]);
  EXPECT_TRUE([last.document isEqualToString:@"前い後"]);
  EXPECT_TRUE(NSEqualRanges(last.documentMarkedRange, NSMakeRange(1, 1)));
}

TEST_F(MozcImkInputControllerTest, FirstKeyWaitsForTheNewClientsCapabilities) {
  controller_.mode = commands::HIRAGANA;
  MockClient *other = [[MockClient alloc] init];
  other.bundleIdentifier = @"com.microsoft.Word";
  other.document = @"別の欄";
  other.expectedRange = NSMakeRange(1, 0);
  other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
  __block bool early = false;
  __weak MockClient *weakOther = other;
  other.onBundleRead = ^{
    MockClient *field = weakOther;
    field.onBundleRead = nil;
    early = SendKeyEvent(kVK_ANSI_A, controller_, field, @"a");
    [controller_ activateServer:field];
  };
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(
      Type(commands::SessionCommand::RESET_CONTEXT), _, NotNull())).WillOnce(Return(true));
  EXPECT_CALL(*mock_mozc_client_, set_client_capability(_))
      .WillOnce([](const commands::Capability &capability) {
        EXPECT_EQ(capability.text_deletion(), commands::Capability::NO_TEXT_DELETION_CAPABILITY);
      });
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull())).Times(0);
  controller_.imkClientForTest = other;
  [controller_ activateServer:other];
  EXPECT_FALSE(early);
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("い", 1)), Return(true)));
  EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, other, @"i"));
  EXPECT_EQ([other getCounter:"selectedRange"], 0);
  EXPECT_TRUE([other.document isEqualToString:@"別いの欄"]);
}

TEST_F(MozcImkInputControllerTest, FieldSwitchDoesNotKeepTemporaryAscii) {
  const auto check = [&](commands::CompositionMode mode, bool during_update) {
    mock_client_ = [[MockClient alloc] init];
    SetUpController();
    SetDocument(@"前後", NSMakeRange(1, 0));
    controller_.mode = mode;
    auto output = PreeditOutput("A", 1);
    output.set_mode(commands::HALF_ASCII);
    output.mutable_status()->set_comeback_mode(mode);
    [controller_ processOutput:&output client:mock_client_];
    [controller_ activateServer:mock_client_];
    ASSERT_EQ(controller_.mode, commands::HALF_ASCII);
    MockClient *other = [[MockClient alloc] init];
    other.document = @"";
    other.expectedRange = NSMakeRange(0, 0);
    other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(
        Type(commands::SessionCommand::RESET_CONTEXT), _, NotNull())).WillOnce(Return(false));
    auto change = ^{
      mock_client_.afterMark = nil;
      controller_.imkClientForTest = other;
      [controller_ activateServer:other];
    };
    if (during_update) {
      mock_client_.afterMark = change;
      auto continued = PreeditOutput("Ai", 2);
      continued.set_mode(commands::HALF_ASCII);
      continued.mutable_status()->set_comeback_mode(mode);
      [controller_ processOutput:&continued client:mock_client_];
    } else {
      change();
    }
    EXPECT_EQ(controller_.mode, mode);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce([&](const auto &key, const auto &, commands::Output *reply) {
          EXPECT_EQ(key.mode(), mode);
          *reply = PreeditOutput(mode == commands::HIRAGANA ? "い" : "イ", 1);
          return true;
        });
    EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, other, @"i"));
    EXPECT_TRUE([other.document isEqualToString:(mode == commands::HIRAGANA ? @"い" : @"イ")]);
  };
  for (const auto mode : {commands::HIRAGANA, commands::FULL_KATAKANA}) {
    check(mode, false);
    check(mode, true);
  }
}

TEST_F(MozcImkInputControllerTest, SwitchToDirectDistinguishesCancelFromMissingResponse) {
  for (bool cancelled : {false, true}) {
    SCOPED_TRACE(cancelled);
    controller_.mode = commands::HIRAGANA;
    SetDocument(@"前後", NSMakeRange(1, 0));
    const auto reading = PreeditOutput("日本", 2);
    [controller_ processOutput:&reading client:mock_client_];
    EXPECT_CALL(*mock_mozc_client_,
                SendKeyWithContext(HasSpecialKey(commands::KeyEvent::OFF), _, NotNull()))
        .WillOnce(Return(cancelled));
    [controller_ switchMode:commands::DIRECT client:mock_client_];
    EXPECT_TRUE([mock_client_.document isEqualToString:(cancelled ? @"前後" : @"前日本後")]);
    EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
    EXPECT_EQ(controller_.mode, commands::DIRECT);
  }
}

TEST_F(MozcImkInputControllerTest, OriginalKeysBelongOnlyToTheCurrentComposition) {
  enum Route { kEnter, kNextKey, kFailedReplay };
  controller_.mode = commands::HIRAGANA;
  SetCandidatePosition(mock_client_, 50);
  for (Route route : {kEnter, kNextKey, kFailedReplay}) {
    SCOPED_TRACE(route);
    SetDocument(@"", NSMakeRange(0, 0));
    auto first = PreeditOutput("あ", 1);
    *first.mutable_candidate_window() = FocusedCandidate("亜").candidate_window();
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(first), Return(true)));
    EXPECT_TRUE(SendKeyEvent(kVK_ANSI_A, controller_, mock_client_, @"a"));
    EXPECT_TRUE([[controller_ originalString:nil].string isEqualToString:@"a"]);
    RunCandidateUpdates();
    ExpectCandidate(mock_renderer_, "亜", 50);

    commands::Output commit;
    commit.set_consumed(true);
    commit.mutable_result()->set_type(commands::Result::STRING);
    commit.mutable_result()->set_value("あ");
    auto next = PreeditOutput("い", 1);
    if (route == kNextKey) {
      *next.mutable_result() = commit.result();
      next.set_replay_key_after_commit(true);
    } else {
      if (route == kFailedReplay) {
        commit.Clear();
        commit.set_error_code(commands::Output::RESTORE_FAILED);
        mock_client_.afterInsert = ^{
          mock_client_.afterInsert = nil;
          [controller_ commitComposition:mock_client_];
        };
      }
      EXPECT_CALL(*mock_mozc_client_,
                  SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(commit), Return(route == kEnter)));
      EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_, @"\r"));
      RunCandidateUpdates();
      EXPECT_EQ([[controller_ originalString:nil] length], 0);
      EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
      EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
    }
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(next), Return(true)));
    EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
    EXPECT_TRUE([mock_client_.document isEqualToString:@"あい"]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 1)));
    EXPECT_TRUE([[controller_ originalString:nil].string isEqualToString:@"i"]);
    // Updating an existing mark without a printable key keeps its keystrokes.
    const auto converted = PreeditOutput("井", 1);
    [controller_ processOutput:&converted client:mock_client_];
    EXPECT_TRUE([[controller_ originalString:nil].string isEqualToString:@"i"]);
    [controller_ updateComposedString:nullptr];
  }
}

TEST_F(MozcImkInputControllerTest, OriginalKeysDoNotFollowFocusBeforeMarkingText) {
  enum Route { kSwitchField, kNextPosition, kFirstPosition };
  for (Route route : {kSwitchField, kNextPosition, kFirstPosition}) {
    SCOPED_TRACE(route);
    if (controller_.imkClientForTest != mock_client_) SetUpController();
    controller_.mode = commands::HIRAGANA;
    SetDocument(@"", NSMakeRange(0, 0));
    MockClient *other = [[MockClient alloc] init];
    other.document = @"別の欄";
    auto switch_field = ^{
      mock_client_.onSelectionRead = nil;
      controller_.imkClientForTest = other;
      [controller_ activateServer:other];
    };
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce([&](const auto &, const auto &, commands::Output *output) {
          // Arm after the preceding-context query, just before setting the mark.
          if (route == kFirstPosition) mock_client_.onSelectionRead = switch_field;
          *output = PreeditOutput("あ", 1);
          return true;
        });
    EXPECT_TRUE(SendKeyEvent(kVK_ANSI_A, controller_, mock_client_, @"a"));
    if (route != kFirstPosition) {
      mock_client_.afterInsert = ^{
        mock_client_.afterInsert = nil;
        if (route == kSwitchField) {
          switch_field();
        } else {
          mock_client_.onSelectionRead = switch_field;
        }
      };
      auto next = PreeditOutput("い", 1);
      next.mutable_result()->set_type(commands::Result::STRING);
      next.mutable_result()->set_value("あ");
      next.set_replay_key_after_commit(true);
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(next), Return(true)));
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
    }
    ASSERT_EQ(controller_.imkClientForTest, other);
    EXPECT_TRUE([mock_client_.document isEqualToString:(route == kFirstPosition ? @"" : @"あ")]);
    EXPECT_TRUE([other.document isEqualToString:@"別の欄"]);
    EXPECT_EQ([controller_ originalString:nil].length, 0);
    EXPECT_EQ([[controller_ composedString:nil] length], 0);
  }
}

TEST_F(MozcImkInputControllerTest, ReconvertRejectsPrivacyChangeDuringSelectionRead) {
  SetDocument(@"前あ後", NSMakeRange(1, 1));
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  for (int secure : {0, 1}) {
    controller_.secureEventInputStateForTest = secure;
    mock_client_.onTextRead = ^{
      controller_.secureEventInputStateForTest = !secure;
    };
    ReconvertSelection();
  }
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前あ後"]);
}

TEST_F(MozcImkInputControllerTest, ReconvertResultReplacesTheSelectionOnlyOnce) {
  const NSRange selection = NSMakeRange(1, 1);
  SetDocument(@"前あ後", selection);
  commands::Output output;
  output.set_consumed(true);
  output.mutable_result()->set_type(commands::Result::STRING);
  output.mutable_result()->set_value("foo");
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::CONVERT_REVERSE), _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(output), Return(true)));
  ReconvertSelection();
  EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 1);
  EXPECT_TRUE([@"foo" isEqualToString:mock_client_.insertedText]);
  EXPECT_TRUE(NSEqualRanges(mock_client_.lastInsertedReplacementRange, selection));
  ExpectNextCommitAtEnd(@"前foo後");
}

TEST_F(MozcImkInputControllerTest, ReplacementRangeIsUsedOnceForTheMarkedText) {
  const NSRange selection = NSMakeRange(1, 4);
  SetDocument(@"前肩がこる後", selection);
  commands::Output output = PreeditOutput("肩がこる", 4);
  output.mutable_preedit()->mutable_segment(0)->set_annotation(commands::Preedit::Segment::HIGHLIGHT);
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::CONVERT_REVERSE), _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(output), Return(true)));
  ReconvertSelection();
  EXPECT_TRUE(NSEqualRanges(mock_client_.lastMarkedReplacementRange, selection));
  EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, selection));
  NSEvent *refresh = [NSEvent enterExitEventWithType:NSEventTypeCursorUpdate
                                            location:NSZeroPoint
                                       modifierFlags:0
                                           timestamp:0
                                        windowNumber:0
                                             context:nil
                                         eventNumber:0
                                      trackingNumber:0
                                            userData:nullptr];
  EXPECT_FALSE([controller_ handleEvent:refresh client:mock_client_]);
  EXPECT_EQ(mock_client_.lastMarkedReplacementRange.location, NSNotFound);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前肩がこる後"]);
  // After Escape, the reading is longer than the original selection. The
  // following commit must replace the whole marked text, not that selection.
  output = PreeditOutput("かたがこる", 5);
  [controller_ processOutput:&output client:mock_client_];
  EXPECT_EQ(mock_client_.lastMarkedReplacementRange.location, NSNotFound);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前かたがこる後"]);
  [controller_ commitText:"肩が凝る" client:mock_client_];
  EXPECT_EQ(mock_client_.lastInsertedReplacementRange.location, NSNotFound);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前肩が凝る後"]);
}

TEST_F(MozcImkInputControllerTest, ReconvertWithoutTextNeverReplacesAnEarlierSelection) {
  commands::Output declined;
  declined.set_consumed(true);
  commands::Output unhandled;
  unhandled.set_consumed(false);
  for (const auto &output : {declined, unhandled, PreeditOutput("", 0)}) {
    SCOPED_TRACE(output.ShortDebugString());
    SetDocument(@"前あ\nい後", NSMakeRange(1, 3));
    commands::SessionCommand sent;
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::CONVERT_REVERSE), _,
                                       NotNull()))
        .WillOnce(DoAll(SaveArg<0>(&sent), SetArgPointee<2>(output), Return(true)));
    ReconvertSelection();
    EXPECT_THAT(sent, Text("あ\nい"));
    EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
    ExpectNextCommitAtEnd(@"前あ\nい後");
  }
}

TEST_F(MozcImkInputControllerTest, ReconvertChecksTheSelectionAndItsTextAfterTheResponse) {
  for (bool moved : {true, false}) {
    SCOPED_TRACE(moved ? "selection moved" : "selection text changed");
    SetDocument(@"前日本後", NSMakeRange(1, 2));
    InSequence ordered;
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::CONVERT_REVERSE), _,
                                       NotNull()))
        .WillOnce([this, moved](const auto &command, const auto &, commands::Output *output) {
          EXPECT_THAT(command, Text("日本"));
          if (moved) {
            mock_client_.expectedRange = NSMakeRange(4, 0);
          } else {
            mock_client_.document = @"前東京後";
          }
          *output = PreeditOutput("にほん", 3);
          return true;
        });
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _, NotNull()))
        .WillOnce(Return(true));
    ReconvertSelection();
    EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
    EXPECT_EQ([[controller_ composedString:nil] length], 0);
    ExpectNextCommitAtEnd(moved ? @"前日本後" : @"前東京後");
  }
}

TEST_F(MozcImkInputControllerTest, ReconvertResponseCannotReplaceOrResetANewerEdit) {
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _, _))
      .Times(0);
  for (bool composing : {false, true}) {
    SCOPED_TRACE(composing ? "new composition" : "new commit");
    SetDocument(@"前日本後", NSMakeRange(1, 2));
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::CONVERT_REVERSE), _,
                                       NotNull()))
        .WillOnce([this, composing](const auto &, const auto &, commands::Output *output) {
          commands::Output next;
          if (composing) {
            next = PreeditOutput("あ", 1);
          } else {
            next.set_consumed(true);
            next.mutable_result()->set_type(commands::Result::STRING);
            next.mutable_result()->set_value("東京");
          }
          [controller_ processOutput:&next client:mock_client_];
          *output = PreeditOutput("にほん", 3);
          return true;
        });
    ReconvertSelection();
    NSString *expected = composing ? @"前あ後" : @"前東京後";
    EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
    EXPECT_EQ([[controller_ composedString:nil] length], composing ? 1 : 0);
  }
}

TEST_F(MozcImkInputControllerTest, handleConfig) {
  // Does not support multiple-calculation
  config::Config config;
  config.set_preedit_method(config::Config::KANA);
  config.set_yen_sign_character(config::Config::BACKSLASH);
  config.set_use_japanese_layout(true);
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  EXPECT_CALL(*mock_mozc_client_, GetConfig(NotNull()))
      .WillOnce(DoAll(SetArgPointee<0>(config), Return(true)));

  [controller_ handleConfig];
  EXPECT_EQ(controller_.keyCodeMap.inputMode, KANA);
  EXPECT_EQ(controller_.yenSignCharacter, config::Config::BACKSLASH);
  EXPECT_TRUE(controller_.useLiveConversionForTest);
  EXPECT_TRUE(controller_.useZenzContextAcquisitionForTest);
  EXPECT_EQ([mock_client_ getCounter:"overrideKeyboardWithKeyboardNamed:"], 1);
  EXPECT_TRUE([@"com.apple.keylayout.US" isEqualToString:mock_client_.overriddenLayout])
      << [mock_client_.overriddenLayout UTF8String];
}

TEST_F(MozcImkInputControllerTest, SuppressLiveConversionForDictionaryTools) {
  struct TestCase {
    NSString *bundle_id;
    bool suppress;
  };
  const TestCase cases[] = {
      {@TITIQ_MAC_BUNDLE_ID_PREFIX ".Tool.DictionaryCostInspector", true},
      {@TITIQ_MAC_BUNDLE_ID_PREFIX ".Tool.DictionaryCostInspector.Other", false},
      {@"com.example.DictionaryCostInspector", false},
      {@TITIQ_MAC_BUNDLE_ID_PREFIX ".Tool.DictionaryTool", true},
      {@TITIQ_MAC_BUNDLE_ID_PREFIX ".Tool.WordRegisterDialog", true},
      {@TITIQ_MAC_BUNDLE_ID_PREFIX ".Tool.ConfigDialog", false},
      {@TITIQ_MAC_BUNDLE_ID_PREFIX ".Tool.DictionaryTool.Other", false},
      {@"com.example.DictionaryTool", false},
      // Mozc's and Mozkey's tools are not Titiq's.
      {@"org.mozc.inputmethod.Japanese.Tool.DictionaryTool", false},
      {@"com.apple.TextEdit", false},
      {@"", false},
  };
  for (const auto &test : cases) {
    SCOPED_TRACE([test.bundle_id UTF8String]);
    ResetClientBundleIdentifier(test.bundle_id);
    commands::Capability capability;
    EXPECT_CALL(*mock_mozc_client_, set_client_capability(_))
        .WillOnce(SaveArg<0>(&capability));
    [controller_ setupCapability];
    EXPECT_EQ(capability.suppress_live_conversion(), test.suppress);
    EXPECT_EQ(capability.text_deletion(),
              commands::Capability::DELETE_PRECEDING_TEXT);

    // Repeated config reads must not undo the session-local policy.
    const bool live_settings[] = {true, false, true};
    for (bool live : live_settings) {
      config::Config config;
      config.set_use_live_conversion(live);
      config.set_use_zenz_live_correction(true);
      EXPECT_CALL(*mock_mozc_client_, GetConfig(NotNull()))
          .WillOnce(DoAll(SetArgPointee<0>(config), Return(true)));
      [controller_ handleConfig];
      EXPECT_EQ(controller_.useLiveConversionForTest, live && !test.suppress);
      // Zenz checks on Space too, so live conversion does not decide.
      EXPECT_TRUE(controller_.useZenzContextAcquisitionForTest);
    }
  }
}

TEST_F(MozcImkInputControllerTest, DoubleTapKanaReconvert) {
  controller_.mode = commands::HIRAGANA;
  SetDocument(@"abcde", NSMakeRange(0, 1));
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  PressKana(1);
  // The first press after a click cannot reconvert the new selection.
  EXPECT_FALSE([controller_ handleEvent:LeftClick() client:mock_client_]);
  mock_client_.expectedRange = NSMakeRange(1, 3);
  PressKana(1.125);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"abcde"]);
  EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
  commands::SessionCommand actual_command;
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SaveArg<0>(&actual_command), Return(true)));
  PressKana(1.25);
  EXPECT_THAT(actual_command, Type(commands::SessionCommand::CONVERT_REVERSE));
  EXPECT_TRUE(actual_command.defer_reconversion());
  EXPECT_THAT(actual_command, Text("bcd"));
}

TEST_F(MozcImkInputControllerTest, KanaPairCannotReconvertANewSelectionDuringModeSwitch) {
  controller_.mode = commands::HIRAGANA;
  SetDocument(@"日本語", NSMakeRange(0, 2));
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  PressKana(1);
  mock_client_.onSelectMode = ^{
    mock_client_.onSelectMode = nil;
    EXPECT_FALSE([controller_ handleEvent:LeftClick() client:mock_client_]);
    mock_client_.expectedRange = NSMakeRange(2, 1);
  };
  PressKana(1.125);
  EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, NSMakeRange(2, 1)));
  EXPECT_TRUE([mock_client_.document isEqualToString:@"日本語"]);
}

TEST_F(MozcImkInputControllerTest, DoubleTapKanaStartsANewPairAfterRestoringText) {
  using Command = commands::SessionCommand;
  controller_.mode = commands::HIRAGANA;
  controller_.secureEventInputStateForTest = 0;
  const NSRange span = NSMakeRange(1, 2);
  struct Row {
    bool selected;
    NSTimeInterval gap;
    bool toggle;
    bool reenter = false;
  };
  const Row rows[] = {{true, 0.499, true}, {false, 0.125, true}, {true, 0.5, false},
                      {false, 0.501, false}, {true, 0.125, true, true}};
  NSTimeInterval start = 1;
  for (const Row &row : rows) {
    SCOPED_TRACE(row.selected ? "reconversion" : "undo");
    SCOPED_TRACE(row.gap);
    if (row.selected) {
      SetDocument(@"前読み後", span);
    } else {
      CommitForUndo(@"読み", @"前", @"後");
    }
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
    PressKana(start);
    if (row.selected) {
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(Command::CONVERT_REVERSE), _, NotNull()))
          .WillOnce([](const auto &command, const auto &, commands::Output *output) {
            EXPECT_THAT(command, Text("読み"));
            *output = PreeditOutput("よみ", 2);
            return true;
          });
    } else {
      ExpectSuccessfulUndo(UndoOutput(-2, 2));
    }
    // The application can deliver the third key during setMarkedText.
    const NSTimeInterval third = start + 0.25;
    if (row.reenter) {
      mock_client_.afterMark = ^{
        mock_client_.afterMark = nil;
        PressKana(third);
      };
    }
    PressKana(start + 0.125);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, span));
    if (!row.reenter) PressKana(third);
    EXPECT_TRUE([mock_client_.document isEqualToString:@"前よみ後"]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, span));
    if (row.toggle) {
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(Command::TOGGLE_HIRAGANA_KATAKANA), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("ヨミ", 2)), Return(true)));
    }
    PressKana(third + row.gap);
    NSString *expected = row.toggle ? @"前ヨミ後" : @"前よみ後";
    EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, span));

    commands::Output commit;
    commit.set_consumed(true);
    commit.mutable_result()->set_type(commands::Result::STRING);
    commit.mutable_result()->set_value(row.toggle ? "ヨミ" : "よみ");
    EXPECT_CALL(*mock_mozc_client_,
                SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(commit), Return(true)));
    EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_, @"\r", start + 1));
    EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
    EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
    EXPECT_EQ([[controller_ composedString:nil] length], 0);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
    start += 2;
  }
}

// State × the Kana key pressed twice:
//   nothing composed, text selected     reconversion (above)
//   nothing composed, nothing selected  undo of the last commit (below)
//   composing                           hiragana and katakana in turn
// While composing, a third quick press starts a new pair: four quick presses
// turn twice, with no reconversion or undo.
TEST_F(MozcImkInputControllerTest, DoubleTapKanaWhileComposingToggles) {
  controller_.mode = commands::HIRAGANA;
  controller_.secureEventInputStateForTest = 0;
  SetDocument(@"", NSMakeRange(0, 0));
  commands::Output composing;
  commands::Preedit::Segment *segment = composing.mutable_preedit()->add_segment();
  segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
  segment->set_value("あいう");
  segment->set_value_length(3);
  composing.mutable_preedit()->set_cursor(3);
  composing.set_consumed(true);
  [controller_ updateComposedString:&composing.preedit()];
  ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(0, 3)));
  commands::Output turned = composing;
  turned.mutable_preedit()->mutable_segment(0)->set_value("アイウ");
  mock_client_.expectedRange = NSMakeRange(1, 0);

  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull())).Times(0);
  commands::Context sent_context;
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::TOGGLE_HIRAGANA_KATAKANA), _,
                                     NotNull()))
      .Times(2)
      .WillRepeatedly(DoAll(SaveArg<1>(&sent_context), SetArgPointee<2>(turned), Return(true)));
  for (int i = 0; i < 4; ++i) PressKana(1 + 0.125 * i);
  // What the server turned it to is shown.
  EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"アイウ"]);
  // A key's context: the text around is not read while composing.
  EXPECT_FALSE(sent_context.has_preceding_text());
  EXPECT_TRUE(sent_context.has_revision());
}

TEST_F(MozcImkInputControllerTest, CandidateClickUsesCurrentInputProtection) {
  controller_.mode = commands::HIRAGANA;
  controller_.secureEventInputStateForTest = 1;
  commands::SessionCommand click;
  click.set_type(commands::SessionCommand::SUBMIT_CANDIDATE);
  click.set_id(1);
  commands::Context sent;
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(click.type()), _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&sent), Return(true)));
  [controller_ sendCommand:click];
  EXPECT_EQ(sent.input_field_type(), commands::Context::PASSWORD);
  EXPECT_FALSE(sent.has_preceding_text());
  EXPECT_FALSE(sent.has_zenz_preceding_text());
}

TEST_F(MozcImkInputControllerTest, DoubleTapKanaWhileComposingUnderSecureInput) {
  controller_.mode = commands::HIRAGANA;
  controller_.secureEventInputStateForTest = 1;
  commands::Output composing;
  commands::Preedit::Segment *segment = composing.mutable_preedit()->add_segment();
  segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
  segment->set_value("あ");
  segment->set_value_length(1);
  [controller_ updateComposedString:&composing.preedit()];

  commands::Context sent_context;
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::TOGGLE_HIRAGANA_KATAKANA), _,
                                     NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&sent_context), SetArgPointee<2>(composing), Return(true)));
  PressKana(1);
  PressKana(1.125);
  EXPECT_EQ(sent_context.input_field_type(), commands::Context::PASSWORD);
}

TEST_F(MozcImkInputControllerTest, ReconvertSendsTheTextBeforeTheSelection) {
  controller_.secureEventInputStateForTest = 0;
  [mock_client_ setAttributedString:[[NSAttributedString alloc]
                                        initWithString:@"前の文あいうえお"]];
  mock_client_.expectedRange = NSMakeRange(3, 5);

  commands::SessionCommand reconvert;
  reconvert.set_type(commands::SessionCommand::CONVERT_REVERSE);
  commands::SessionCommand sent_command;
  commands::Context sent_context;
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SaveArg<0>(&sent_command), SaveArg<1>(&sent_context),
                      Return(true)));
  [controller_ invokeReconvert:&reconvert client:mock_client_];
  EXPECT_THAT(sent_command, Text("あいうえお"));
  EXPECT_EQ(sent_context.preceding_text(), "前の文");
}

TEST_F(MozcImkInputControllerTest, ReconvertDistinguishesNoPrecedingTextFromNoAnswer) {
  struct Row {
    NSString *prefix;
    NSUInteger read_limit;
    const char *before;
    int reads;
  };
  const Row rows[] = {
      {@"", 0, "", 1}, {@"前の文です。", 5, nullptr, 2}, {@"前の文です。", 0, "前の文です。", 2}};
  controller_.secureEventInputStateForTest = 0;
  for (bool live : {false, true}) {
    config::Config config;
    config.set_use_live_conversion(live);
    config.set_use_zenz_live_correction(true);
    EXPECT_CALL(*mock_mozc_client_, GetConfig(NotNull()))
        .WillOnce(DoAll(SetArgPointee<0>(config), Return(true)));
    [controller_ handleConfig];
    for (const Row &row : rows) {
      SCOPED_TRACE(testing::Message() << live << "/" << row.prefix.length << "/" << row.read_limit);
      SetDocument([row.prefix stringByAppendingString:@"あいうえお後"],
                  NSMakeRange(row.prefix.length, 5));
      mock_client_.readLimit = row.read_limit;
      const char *selector = "attributedSubstringFromRange:";
      const int reads = [mock_client_ getCounter:selector];
      commands::Context sent;
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::CONVERT_REVERSE), _, _))
          .WillOnce(DoAll(SaveArg<1>(&sent), Return(true)));
      ReconvertSelection();
      EXPECT_EQ([mock_client_ getCounter:selector] - reads, row.reads);
      EXPECT_TRUE(sent.has_revision());
      EXPECT_EQ(sent.has_preceding_text(), row.before != nullptr);
      EXPECT_EQ(sent.has_zenz_preceding_text(), row.before != nullptr);
      if (row.before) {
        EXPECT_EQ(sent.preceding_text(), row.before);
        EXPECT_EQ(sent.zenz_preceding_text(), row.before);
      }
    }
  }
}

TEST_F(MozcImkInputControllerTest, ReconvertDoesNotReadTextUnderSecureInput) {
  controller_.secureEventInputStateForTest = 1;
  [mock_client_ setAttributedString:[[NSAttributedString alloc]
                                        initWithString:@"前の文あいうえお"]];
  mock_client_.expectedRange = NSMakeRange(3, 5);

  commands::SessionCommand reconvert;
  reconvert.set_type(commands::SessionCommand::CONVERT_REVERSE);
  commands::Context sent_context;
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&sent_context), Return(true)));
  [controller_ invokeReconvert:&reconvert client:mock_client_];
  EXPECT_FALSE(sent_context.has_preceding_text());
  EXPECT_FALSE(sent_context.has_zenz_preceding_text());
  EXPECT_EQ(sent_context.input_field_type(), commands::Context::PASSWORD);
  // Only the selection itself is read.
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 1);
}

TEST_F(MozcImkInputControllerTest, UndoReplacesOnlyTheCommittedUtf16Range) {
  struct Row {
    NSString *prefix;
    NSString *text;
    int code_points;
    int cursor_offset;
    NSUInteger move_back_utf16;
  };
  const Row rows[] = {
      {@"", @"日本", 2, 0, 0},
      {@"", @"😀", 1, 0, 0},
      {@"", @"𠮷野", 2, 0, 0},
      {@"前😀", @"日本", 2, 0, 0},
      {@"前😀", @"𠮷", 1, 0, 0},
      {@"前😀", @"👩‍💻", 3, 0, 0},
      // The caret is between 😀 and 𠮷. Both sides use surrogate pairs.
      {@"前😀", @"あ😀𠮷野", 4, -2, 3},
      // The requested caret may be at the beginning, or the application may
      // leave it at the end even when the result requests a different position.
      {@"", @"😀", 1, -1, 2},
      {@"", @"（）", 2, -1, 0},
  };
  NSString *suffix = @"🍎後";
  for (const Row &row : rows) {
    SCOPED_TRACE(row.text.UTF8String);
    const commands::Output undo =
        UndoOutput(-(row.code_points + row.cursor_offset), row.code_points);
    CommitForUndo(row.text, row.prefix, suffix, row.cursor_offset, row.move_back_utf16,
                  &undo.preedit());
    ExpectSuccessfulUndo(undo);
    const char *set_marked = "setMarkedText:selectionRange:replacementRange:";
    const int before = [mock_client_ getCounter:set_marked];
    [controller_ invokeUndo:mock_client_];
    EXPECT_EQ([mock_client_ getCounter:set_marked], before + 1);
    const NSRange range = mock_client_.lastMarkedReplacementRange;
    EXPECT_EQ(range.location, row.prefix.length);
    EXPECT_EQ(NSMaxRange(range), row.prefix.length + row.text.length);
    NSString *restored = [NSString stringWithFormat:@"%@よみ%@", row.prefix, suffix];
    EXPECT_TRUE([mock_client_.document isEqualToString:restored]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(row.prefix.length, 2)));

    commands::Output recommit;
    recommit.set_consumed(true);
    recommit.mutable_result()->set_type(commands::Result::STRING);
    recommit.mutable_result()->set_value("読み");
    [controller_ processOutput:&recommit client:mock_client_];
    NSString *edited = [NSString stringWithFormat:@"%@読み%@", row.prefix, suffix];
    EXPECT_TRUE([mock_client_.document isEqualToString:edited]);
    EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
  }
}

TEST_F(MozcImkInputControllerTest, UndoRejectsInvalidSelectionBeforeRevertingLearning) {
  // Reject an invalid selection even before requesting a preview.
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  for (NSRange selection : {NSMakeRange(1, 0), NSMakeRange(NSNotFound, 0),
                            NSMakeRange(2, NSNotFound), NSMakeRange(2, 1),
                            NSMakeRange(4, 0)}) {
    SCOPED_TRACE(NSStringFromRange(selection).UTF8String);
    CommitForUndo(@"日本", @"", @"日本");
    mock_client_.expectedRange = selection;
    [controller_ invokeUndo:mock_client_];
    EXPECT_TRUE([mock_client_.document isEqualToString:@"日本日本"]);
    EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
  }
}

TEST_F(MozcImkInputControllerTest, UndoCannotReuseAnIdForAnIdenticalUntaggedCommit) {
  CommitForUndo(@"日本");
  mock_client_.expectedRange = NSMakeRange(0, 2);
  commands::Output commit;
  commit.set_consumed(true);
  commit.mutable_result()->set_type(commands::Result::STRING);
  commit.mutable_result()->set_value("日本");
  [controller_ processOutput:&commit client:mock_client_];
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  [controller_ invokeUndo:mock_client_];
  EXPECT_TRUE([mock_client_.document isEqualToString:@"日本"]);
  EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
}

TEST_F(MozcImkInputControllerTest, UndoRequiresTheSameTextAtTheSamePosition) {
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  CommitForUndo(@"日本");
  mock_client_.document = @"東京";
  [controller_ invokeUndo:mock_client_];
  EXPECT_TRUE([mock_client_.document isEqualToString:@"東京"]);

  CommitForUndo(@"日本");
  mock_client_.readsNil = YES;
  [controller_ invokeUndo:mock_client_];
  mock_client_.readsNil = NO;
  CommitForUndo(@"日本");
  mock_client_.throwsOnRead = YES;
  [controller_ invokeUndo:mock_client_];
  EXPECT_TRUE([mock_client_.document isEqualToString:@"日本"]);
  EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
}

TEST_F(MozcImkInputControllerTest, UndoNeverReadsOrReusesSecureText) {
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  CommitForUndo(@"日本");
  controller_.secureEventInputStateForTest = 1;
  const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
  [controller_ invokeUndo:mock_client_];
  CommitForUndo(@"東京");
  controller_.secureEventInputStateForTest = 0;
  [controller_ invokeUndo:mock_client_];
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
  EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"東京"]);
}

TEST_F(MozcImkInputControllerTest, UndoDoesNotMatchAnotherClientWithTheSameTextAndCaret) {
  CommitForUndo(@"日本");
  MockClient *other = [[MockClient alloc] init];
  other.document = mock_client_.document;
  other.expectedRange = mock_client_.expectedRange;
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  [controller_ invokeUndo:other];
  EXPECT_EQ([other getCounter:"attributedSubstringFromRange:"], 0);
  EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
}

TEST_F(MozcImkInputControllerTest, UndoChecksTheCaretAndPrivacyAfterReadingText) {
  for (int read : {1, 2}) {
    for (bool secure : {true, false}) {
      SCOPED_TRACE(testing::Message() << "read " << read << ", secure " << secure);
      controller_.secureEventInputStateForTest = 0;
      CommitForUndo(@"日本", @"", @"日本");
      __block int reads = 0;
      mock_client_.onTextRead = ^{
        if (++reads == read) {
          if (secure) {
            controller_.secureEventInputStateForTest = 1;
          } else {
            mock_client_.expectedRange = NSMakeRange(4, 0);
          }
        }
      };
      if (read == 1) {
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
      } else {
        // A preview is read-only. Even after the reply, no UNDO or RESET
        // may change the learning for the commit left in the document.
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
            .WillOnce([this](const auto &request, const auto &, commands::Output *output) {
              EXPECT_EQ(request.type(), commands::SessionCommand::PREPARE_UNDO);
              ExpectUndoRequest(request);
              *output = UndoOutput(-2, 2);
              return true;
            });
      }
      [controller_ invokeUndo:mock_client_];
      mock_client_.onTextRead = nil;
      EXPECT_EQ(reads, read);
      EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
      EXPECT_TRUE([mock_client_.document isEqualToString:@"日本日本"]);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, UndoStopsIfTheClientDeactivatesDuringTheRead) {
  CommitForUndo(@"日本");
  mock_client_.deactivateOnRead = controller_;
  const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  [controller_ invokeUndo:mock_client_];
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads + 1);
  EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"日本"]);
}

TEST_F(MozcImkInputControllerTest, UndoResponseCannotReplaceOrResetANewerCommit) {
  CommitForUndo(@"日本");
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _, _))
      .Times(0);
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
      .WillOnce([this](const auto &request, const auto &, commands::Output *output) {
        ExpectUndoRequest(request);
        // Both commits have the same range, caret and deletion description.
        CommitForUndo(@"東京");
        *output = UndoOutput(-2, 2);
        return true;
      });
  [controller_ invokeUndo:mock_client_];
  EXPECT_TRUE([mock_client_.document isEqualToString:@"東京"]);
  EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
  EXPECT_EQ([[controller_ composedString:nil] length], 0);

  // Only a new request for the latest commit may restore its reading.
  ExpectSuccessfulUndo(UndoOutput(-2, 2));
  [controller_ invokeUndo:mock_client_];
  EXPECT_TRUE(NSEqualRanges(mock_client_.lastMarkedReplacementRange, NSMakeRange(0, 2)));
  EXPECT_TRUE([mock_client_.document isEqualToString:@"よみ"]);
}

TEST_F(MozcImkInputControllerTest, UndoResponseCannotReplaceOrResetANewerComposition) {
  CommitForUndo(@"日本");
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _, _))
      .Times(0);
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
      .WillOnce([this](const auto &request, const auto &, commands::Output *output) {
        ExpectUndoRequest(request);
        const commands::Output next = PreeditOutput("あ", 1);
        [controller_ processOutput:&next client:mock_client_];
        *output = UndoOutput(-2, 2);
        return true;
      });
  [controller_ invokeUndo:mock_client_];
  EXPECT_TRUE([mock_client_.document isEqualToString:@"日本あ"]);
  EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(2, 1)));
  EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"あ"]);
}

TEST_F(MozcImkInputControllerTest, UndoDiscardsTheResponseIfOnlyTheInputFieldChanged) {
  for (bool deactivate : {false, true}) {
    SCOPED_TRACE(deactivate ? "deactivate" : "click");
    CommitForUndo(@"日本");
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
        .WillOnce([this, deactivate](const auto &request, const auto &, commands::Output *output) {
          ExpectUndoRequest(request);
          if (deactivate) {
            [controller_ deactivateServer:mock_client_];
          } else {
            EXPECT_FALSE([controller_ handleEvent:LeftClick() client:mock_client_]);
          }
          *output = UndoOutput(-2, 2);
          return true;
        });
    [controller_ invokeUndo:mock_client_];
    EXPECT_TRUE([mock_client_.document isEqualToString:@"日本"]);
    EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
    EXPECT_EQ([[controller_ composedString:nil] length], 0);
    ExpectNextCommitAtEnd(@"日本");
  }
}

TEST_F(MozcImkInputControllerTest, UndoChecksSelectionAgainWhenTheResponseArrives) {
  for (NSRange selection : {NSMakeRange(NSNotFound, 0), NSMakeRange(2, NSNotFound),
                            NSMakeRange(1, 0), NSMakeRange(4, 0)}) {
    SCOPED_TRACE(NSStringFromRange(selection).UTF8String);
    CommitForUndo(@"日本", @"", @"日本");
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
        .WillOnce([this, selection](const auto &, const auto &, commands::Output *output) {
          mock_client_.expectedRange = selection;
          *output = UndoOutput(-2, 2);
          return true;
        });
    [controller_ invokeUndo:mock_client_];
    EXPECT_TRUE([mock_client_.document isEqualToString:@"日本日本"]);
    EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
    EXPECT_EQ([[controller_ composedString:nil] length], 0);
    ExpectNextCommitAtEnd(@"日本日本");
  }
}

TEST_F(MozcImkInputControllerTest, UndoRejectsDeletionOutsideTheLastCommit) {
  commands::Output empty = UndoOutput(-2, 2);
  *empty.mutable_preedit() = PreeditOutput("", 0).preedit();
  for (const auto &undo : {UndoOutput(-3, 2), UndoOutput(-2, -1), UndoOutput(-2, 0),
                           UndoOutput(-2, 3), UndoOutput(-1, 1), UndoOutput(1, 2), empty}) {
    SCOPED_TRACE(undo.ShortDebugString());
    CommitForUndo(@"日本", @"", @"後");
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(undo), Return(true)));
    [controller_ invokeUndo:mock_client_];
    EXPECT_TRUE([mock_client_.document isEqualToString:@"日本後"]);
    EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 0);
    EXPECT_EQ([[controller_ composedString:nil] length], 0);
    ExpectNextCommitAtEnd(@"日本後");
  }
}

TEST_F(MozcImkInputControllerTest, DoubleKanaUsesTheSameSpanBeforeAndAfterRecommit) {
  enum Route { kNormal, kCaret, kUtf16, kExplicit };
  for (bool live : {false, true}) {
    for (auto route : {kNormal, kCaret, kUtf16, kExplicit}) {
      SCOPED_TRACE(testing::Message() << "live=" << live << " route=" << route);
      mock_client_ = [[MockClient alloc] init];
      SetUpController();
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      controller_.secureEventInputStateForTest = 0;
      mock_client_.markAtCaret = route != kNormal;
      NSString *word = route == kUtf16 ? @"𠮷野" : @"日本";
      NSString *reading = route == kUtf16 ? @"よしの" : @"にほん";
      NSString *prefix = route == kUtf16 ? @"前😀" : @"";
      NSString *suffix = route == kUtf16 ? @"𠮷野後" : @"";
      if (route == kExplicit) {
        SetDocument(reading, NSMakeRange(0, reading.length));
        const auto commit = CommitWithUndoId(word);
        EXPECT_CALL(*mock_mozc_client_,
                    SendCommandWithContext(Type(commands::SessionCommand::CONVERT_REVERSE), _, _))
            .WillOnce(DoAll(SetArgPointee<2>(commit), Return(true)));
        ReconvertSelection();
        EXPECT_TRUE(NSEqualRanges(mock_client_.lastInsertedReplacementRange,
                                 NSMakeRange(0, reading.length)));
      } else {
        const auto visible = PreeditOutput(word.UTF8String, 2);
        CommitForUndo(word, prefix, suffix, 0, 0, &visible.preedit());
        if (route == kNormal) {
          EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
        }
      }
      auto undo = UndoOutput(-2, 2);
      *undo.mutable_preedit() = PreeditOutput(reading.UTF8String, 3).preedit();
      for (int attempt : {1, 2}) {
        SCOPED_TRACE(attempt);
        ExpectSuccessfulUndo(undo);
        PressKana(attempt);
        PressKana(attempt + 0.125);
        EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange,
                                 NSMakeRange(prefix.length, reading.length)));
        NSString *expected = [NSString stringWithFormat:@"%@%@%@", prefix, reading, suffix];
        EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
        if (attempt == 1) {
          const auto commit = CommitWithUndoId(word);
          [controller_ processOutput:&commit client:mock_client_];
        }
      }
      NSString *next = [reading stringByAppendingString:@"い"];
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput(next.UTF8String, 4)), Return(true)));
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
      NSString *expected = [NSString stringWithFormat:@"%@%@%@", prefix, next, suffix];
      EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, RecommitUsesTheVerifiedSpanAtAnInteriorCaret) {
  for (const bool settled : {false, true}) {
    SCOPED_TRACE(settled);
    mock_client_ = [[MockClient alloc] init];
    SetUpController();
    CommitForUndo(@"日本");
    mock_client_.markAtCaret = YES;
    mock_client_.afterMark = ^{ mock_client_.expectedRange = NSMakeRange(2, 0); };
    auto undo = UndoOutput(-2, 2);
    *undo.mutable_preedit() = PreeditOutput("にほん", 3).preedit();
    ExpectSuccessfulUndo(undo);
    [controller_ invokeUndo:mock_client_];
    ASSERT_TRUE(NSEqualRanges([mock_client_ markedRange], NSMakeRange(2, 3)));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
    if (settled) {
      // The app now reports the actual mark and the end of the longer reading.
      mock_client_.afterMark = nil;
      mock_client_.markAtCaret = NO;
      mock_client_.expectedRange = NSMakeRange(3, 0);
    }
    const auto commit = CommitWithUndoId(@"日本");
    [controller_ processOutput:&commit client:mock_client_];
    EXPECT_TRUE(NSEqualRanges(mock_client_.lastInsertedReplacementRange, NSMakeRange(0, 3)));
    ExpectSuccessfulUndo(undo);
    [controller_ invokeUndo:mock_client_];
    EXPECT_TRUE([mock_client_.document isEqualToString:@"にほん"]);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, UndoNeverGuessesBetweenIdenticalSpans) {
  enum Route { kMoved, kNoStart, kChanged, kNoSurrounding, kProtectedAtMark,
               kProtectedAtInsert, kProtectedAtRead };
  for (auto route : {kMoved, kNoStart, kChanged, kNoSurrounding, kProtectedAtMark,
                     kProtectedAtInsert, kProtectedAtRead}) {
    SCOPED_TRACE(route);
    mock_client_ = [[MockClient alloc] init];
    if (route == kNoSurrounding) mock_client_.bundleIdentifier = @"com.evernote.Evernote";
    SetUpController();
    controller_.secureEventInputStateForTest = 0;
    mock_client_.markAtCaret = route != kMoved;
    SetDocument(@"日本", NSMakeRange(0, 0));
    mock_client_.hideSelection = route == kNoStart;
    const auto shown = PreeditOutput("日本", 2);
    [controller_ processOutput:&shown client:mock_client_];
    mock_client_.hideSelection = NO;
    if (route == kMoved) {
      // The host moved the mark to the identical word at the old caret.
      mock_client_.documentMarkedRange = NSMakeRange(2, 2);
    } else if (route == kChanged) {
      mock_client_.afterInsert = ^{ mock_client_.document = @"東京日本"; };
    } else {
      void (^protect)() = ^{ controller_.secureEventInputStateForTest = 1; };
      if (route == kProtectedAtMark) {
        mock_client_.onMarkedRange = protect;
        mock_client_.afterInsert = ^{ controller_.secureEventInputStateForTest = 0; };
      }
      if (route == kProtectedAtInsert) mock_client_.afterInsert = protect;
      if (route == kProtectedAtRead) mock_client_.onTextRead = protect;
    }
    const auto commit = CommitWithUndoId(@"日本");
    [controller_ processOutput:&commit client:mock_client_];
    EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"],
              route == kProtectedAtRead || route == kChanged ? 1 : 0);
    mock_client_.onMarkedRange = nil;
    mock_client_.afterInsert = nil;
    mock_client_.onTextRead = nil;
    if (route == kChanged) mock_client_.document = @"日本日本";
    controller_.secureEventInputStateForTest = 0;
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
    for (NSUInteger caret : {2, 4}) {
      mock_client_.expectedRange = NSMakeRange(caret, 0);
      [controller_ invokeUndo:mock_client_];
    }
    EXPECT_TRUE([mock_client_.document isEqualToString:@"日本日本"]);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, UndoWithMarkAtOldCaretKeepsTextOnNextKey) {
  controller_.mode = commands::HIRAGANA;
  for (const bool live : {true, false}) {
    SCOPED_TRACE(live);
    controller_.useLiveConversionForTest = live;
    NSString *text = live ? @"きょうはい" : @"い";
    CommitForUndo(text, live ? @"" : @"きょうは");
    const int length = static_cast<int>(text.length);
    auto preview = UndoOutput(-length, length);
    *preview.mutable_preedit() = PreeditOutput(text.UTF8String, length).preedit();
    mock_client_.markAtCaret = YES;
    InSequence ordered;
    ExpectSuccessfulUndo(preview);
    [controller_ invokeUndo:mock_client_];
    // TextEdit reports the previous caret as the start of its mark.
    EXPECT_TRUE(NSEqualRanges([mock_client_ markedRange], NSMakeRange(5, text.length)));
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(5 - text.length, text.length)));
    NSString *next = [text stringByAppendingString:@"い"];
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput(next.UTF8String, length + 1)),
                        Return(true)));
    EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
    EXPECT_TRUE([mock_client_.document isEqualToString:@"きょうはいい"]);
    EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:next]);
    [controller_ updateComposedString:nullptr];
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, UndoWithCaretReportedOnlyAfterMarkSupportsCtrlKAndEnter) {
  controller_.mode = commands::HIRAGANA;
  for (const bool live : {true, false}) {
    SCOPED_TRACE(live);
    controller_.useLiveConversionForTest = live;
    enum Selection { kCaret, kWholeWord };
    for (const auto selection : {kCaret, kWholeWord}) {
      SCOPED_TRACE(selection);
      NSString *restored = selection == kCaret ? @"にほん" : @"日本";
      NSString *suffix = restored.length == 2 ? @"" : @"日本";
      CommitForUndo(@"日本", @"", suffix);
      // Both the original check and the following edit must respect the
      // limit when the restored reading is longer than the committed word.
      mock_client_.readLimit = 2;
      ASSERT_TRUE(NSEqualRanges([mock_client_ markedRange], NSMakeRange(NSNotFound, 0)));
      ASSERT_TRUE(NSEqualRanges([mock_client_ selectedRange], NSMakeRange(2, 0)));
      // Some clients report the insertion point only while text is marked.
      mock_client_.afterMark = ^{
        mock_client_.afterMark = nil;
        mock_client_.reportMarkAtEnd = YES;
        if (selection == kWholeWord) mock_client_.expectedRange = mock_client_.documentMarkedRange;
      };
      auto preview = UndoOutput(-2, 2);
      *preview.mutable_preedit() = PreeditOutput(restored.UTF8String, restored.length).preedit();
      InSequence ordered;
      ExpectSuccessfulUndo(preview);
      [controller_ invokeUndo:mock_client_];
      EXPECT_TRUE(NSEqualRanges([mock_client_ markedRange],
                                NSMakeRange(restored.length, restored.length)));
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(0, restored.length)));
      EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:restored]);

      NSEvent *ctrlK = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                        location:NSZeroPoint
                                   modifierFlags:NSEventModifierFlagControl
                                       timestamp:NSProcessInfo.processInfo.systemUptime
                                    windowNumber:0
                                         context:nil
                                      characters:@"\x0b"
                     charactersIgnoringModifiers:@"k"
                                       isARepeat:NO
                                         keyCode:kVK_ANSI_K];
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce([](const auto &key, const auto &, commands::Output *output) {
            EXPECT_EQ(key.key_code(), 'k');
            EXPECT_THAT(key.modifier_keys(), ::testing::Contains(commands::KeyEvent::CTRL));
            *output = PreeditOutput("ニホン", 3);
            return true;
          });
      EXPECT_TRUE([controller_ handleEvent:ctrlK client:mock_client_]);
      NSString *expected = [@"ニホン" stringByAppendingString:suffix];
      EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(0, 3)));
      EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"ニホン"]);
      commands::Output commit;
      commit.set_consumed(true);
      commit.mutable_result()->set_type(commands::Result::STRING);
      commit.mutable_result()->set_value("ニホン");
      EXPECT_CALL(*mock_mozc_client_,
                  SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(commit), Return(true)));
      EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_, @"\r"));
      EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
      EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
      EXPECT_EQ([[controller_ composedString:nil] length], 0);
      mock_client_.reportMarkAtEnd = NO;
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, UndoChangesOnlyTheVerifiedWordWhenTheNextMarkLooksIdentical) {
  enum Route { kNormal, kSuspend, kProtect };
  for (const auto route : {kNormal, kSuspend, kProtect}) {
    SCOPED_TRACE(route);
    mock_client_ = [[MockClient alloc] init];
    SetUpController();
    controller_.secureEventInputStateForTest = 0;
    CommitForUndo(@"日本", @"", @"日本");
    mock_client_.afterMark = ^{
      mock_client_.afterMark = nil;
      // With the caret at the join, the start of the next word and the end
      // of the requested mark have exactly the same reported coordinates.
      mock_client_.documentMarkedRange = NSMakeRange(2, 2);
      mock_client_.expectedRange = NSMakeRange(2, 0);
    };
    auto preview = UndoOutput(-2, 2);
    *preview.mutable_preedit() = PreeditOutput("日本", 2).preedit();
    if (route != kNormal) {
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(preview), Return(true)));
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::UNDO), _, NotNull()))
          .WillOnce([this, preview, route](const auto &, const auto &, commands::Output *output) {
            if (route == kSuspend) [controller_ deactivateServer:mock_client_];
            if (route == kProtect) controller_.secureEventInputStateForTest = 1;
            *output = preview;
            return true;
          });
    } else {
      ExpectSuccessfulUndo(preview);
    }
    [controller_ invokeUndo:mock_client_];
    if (route == kSuspend) [controller_ activateServer:mock_client_];
    if (route == kProtect) controller_.secureEventInputStateForTest = 0;
    const auto katakana = PreeditOutput("ニホン", 3);
    [controller_ processOutput:&katakana client:mock_client_];
    EXPECT_TRUE([mock_client_.document isEqualToString:@"ニホン日本"]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(0, 3)));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, ReturningToSelectedRestoredWordKeepsTheFirstKey) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(live);
    mock_client_ = [[MockClient alloc] init];
    SetUpController();
    controller_.useLiveConversionForTest = live;
    controller_.mode = commands::HIRAGANA;
    CommitForUndo(@"日本", @"", @"日本");
    mock_client_.afterMark = ^{
      mock_client_.afterMark = nil;
      mock_client_.reportMarkAtEnd = YES;
      mock_client_.expectedRange = mock_client_.documentMarkedRange;
    };
    auto preview = UndoOutput(-2, 2);
    *preview.mutable_preedit() = PreeditOutput("日本", 2).preedit();
    ExpectSuccessfulUndo(preview);
    [controller_ invokeUndo:mock_client_];
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
    MockClient *other = [[MockClient alloc] init];
    controller_.imkClientForTest = other;
    [controller_ activateServer:other];
    controller_.imkClientForTest = mock_client_;
    [controller_ activateServer:mock_client_];
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("い", 1)), Return(true)));
    EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
    EXPECT_TRUE([mock_client_.document isEqualToString:@"日本い日本"]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(2, 1)));
  }
}

TEST_F(MozcImkInputControllerTest, UndoNeedsTextAndCaretToVerifyAnInferredMark) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(live);
    enum Failure { kNoText, kNoSelection, kAppChangedText };
    for (auto failure : {kNoText, kNoSelection, kAppChangedText}) {
      SCOPED_TRACE(failure);
      mock_client_ = [[MockClient alloc] init];
      SetUpController();
      controller_.useLiveConversionForTest = live;
      controller_.mode = commands::HIRAGANA;
      CommitForUndo(@"日本", @"前", @"後");
      mock_client_.readLimit = 2;
      mock_client_.afterMark = ^{
        mock_client_.afterMark = nil;
        mock_client_.markAtCaret = YES;
        mock_client_.readsNil = failure != kNoSelection;
        mock_client_.hideSelection = failure == kNoSelection;
      };
      auto preview = UndoOutput(-2, 2);
      *preview.mutable_preedit() = PreeditOutput("にほん", 3).preedit();
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(preview), Return(true)));
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::UNDO), _, _)).Times(0);
      [controller_ invokeUndo:mock_client_];
      EXPECT_EQ([[controller_ composedString:nil] length], 0);
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前にほん後"]);
      mock_client_.readsNil = NO;
      mock_client_.hideSelection = NO;
      // A failed preview may only be rolled back over the unchanged mark.
      if (failure == kAppChangedText) {
        mock_client_.markAtCaret = NO;
        mock_client_.readLimit = 0;
        mock_client_.document = @"前あした後";
      }
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("い", 1)), Return(true)));
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
      NSString *expected = failure == kAppChangedText ? @"前あしたい後" : @"前日本い後";
      EXPECT_TRUE([mock_client_.document isEqualToString:expected]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(expected.length - 2, 1)));
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, UnverifiedRestorationDoesNotCommitOrLearn) {
  controller_.mode = commands::HIRAGANA;
  CommitForUndo(@"日本");
  mock_client_.afterMark = ^{
    mock_client_.afterMark = nil;
    mock_client_.markAtCaret = YES;
  };
  auto preview = UndoOutput(-2, 2);
  *preview.mutable_preedit() = PreeditOutput("日本", 2).preedit();
  ExpectSuccessfulUndo(preview);
  [controller_ invokeUndo:mock_client_];
  Mock::VerifyAndClearExpectations(mock_mozc_client_);

  mock_client_.readsNil = YES;
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
  EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_, @"\r"));
  EXPECT_TRUE([mock_client_.document isEqualToString:@"日本"]);
  EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"日本"]);
  Mock::VerifyAndClearExpectations(mock_mozc_client_);

  mock_client_.readsNil = NO;
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("日本い", 3)), Return(true)));
  EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
  EXPECT_TRUE([mock_client_.document isEqualToString:@"日本い"]);
}

TEST_F(MozcImkInputControllerTest, FirstKeySurvivesWhenTheAppEndsTheRestoredMark) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(live);
    for (const bool secure : {false, true}) {
      SCOPED_TRACE(secure);
      mock_client_ = [[MockClient alloc] init];
      SetUpController();
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      controller_.secureEventInputStateForTest = 0;
      CommitForUndo(@"日本");
      mock_client_.markAtCaret = YES;
      auto preview = UndoOutput(-2, 2);
      *preview.mutable_preedit() = PreeditOutput("日本", 2).preedit();
      ExpectSuccessfulUndo(preview);
      [controller_ invokeUndo:mock_client_];
      Mock::VerifyAndClearExpectations(mock_mozc_client_);

      // The same field explicitly ends the mark before the next key.
      controller_.secureEventInputStateForTest = secure;
      mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
      const auto reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
      const auto selections = [mock_client_ getCounter:"selectedRange"];
      InSequence ordered;
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _, NotNull()))
          .WillOnce(Return(true));
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("い", 1)), Return(true)));
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
      EXPECT_TRUE([mock_client_.document isEqualToString:@"日本い"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(2, 1)));
      if (secure) {
        EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
        EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selections);
      }
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, CancellationDuringMarkQuerySupersedesTheKey) {
  controller_.mode = commands::HIRAGANA;
  CommitForUndo(@"日本", @"前", @"後");
  mock_client_.markAtCaret = YES;
  auto preview = UndoOutput(-2, 2);
  *preview.mutable_preedit() = PreeditOutput("日本", 2).preedit();
  ExpectSuccessfulUndo(preview);
  [controller_ invokeUndo:mock_client_];
  Mock::VerifyAndClearExpectations(mock_mozc_client_);

  mock_client_.onMarkedRange = ^{
    mock_client_.onMarkedRange = nil;
    commands::Output cancel;
    cancel.set_consumed(true);
    [controller_ processOutput:&cancel client:mock_client_];
  };
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _, _)).Times(0);
  EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
  EXPECT_EQ([[controller_ composedString:nil] length], 0);
  EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前後"]);
}

TEST_F(MozcImkInputControllerTest, UndoAtPreviousCaretNeverRedirectsTheNextKeyIntoTheSuffix) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(live);
    for (const bool reconnect : {false, true}) {
      SCOPED_TRACE(reconnect);
      mock_client_ = [[MockClient alloc] init];
      SetUpController();
      controller_.useLiveConversionForTest = live;
      controller_.mode = commands::HIRAGANA;
      mock_client_.readLimit = 2;
      CommitForUndo(@"日本", @"", @"日本");
      mock_client_.markAtCaret = YES;
      mock_client_.afterMark = ^{
        mock_client_.afterMark = nil;
        mock_client_.markAtCaret = NO;
        mock_client_.documentMarkedRange = NSMakeRange(2, 3);
        mock_client_.expectedRange = NSMakeRange(2, 0);
      };
      auto preview = UndoOutput(-2, 2);
      *preview.mutable_preedit() = PreeditOutput("にほん", 3).preedit();
      ExpectSuccessfulUndo(preview);
      [controller_ invokeUndo:mock_client_];
      if (reconnect) {
        commands::Output failure;
        failure.set_error_code(commands::Output::RESTORE_FAILED);
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
            .WillOnce(DoAll(SetArgPointee<2>(failure), Return(false)))
            .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("い", 1)), Return(true)));
        EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
        EXPECT_TRUE([mock_client_.document isEqualToString:@"にほんい日本"]);
        EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(3, 1)));
      } else {
        const auto katakana = PreeditOutput("ニホン", 3);
        [controller_ processOutput:&katakana client:mock_client_];
        EXPECT_TRUE([mock_client_.document isEqualToString:@"ニホン日本"]);
      }
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, UndoDoesNotClaimAnIdenticalAdjacentMark) {
  CommitForUndo(@"日本", @"", @"日本");
  mock_client_.afterMark = ^{
    mock_client_.afterMark = nil;
    // The same {2,2} now denotes a real mark on the next word.
    mock_client_.documentMarkedRange = NSMakeRange(2, 2);
    mock_client_.expectedRange = NSMakeRange(4, 0);
  };
  auto preview = UndoOutput(-2, 2);
  *preview.mutable_preedit() = PreeditOutput("日本", 2).preedit();
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(preview), Return(true)));
  [controller_ invokeUndo:mock_client_];
  EXPECT_EQ([[controller_ composedString:nil] length], 0);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"日本日本"]);
  EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(2, 2)));
  EXPECT_TRUE(NSEqualRanges([mock_client_ selectedRange], NSMakeRange(4, 0)));
  controller_.mode = commands::HIRAGANA;
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("い", 1)), Return(true)));
  EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
  EXPECT_TRUE([mock_client_.document isEqualToString:@"日本日本い"]);
  EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(4, 1)));
}

TEST_F(MozcImkInputControllerTest, UndoRequiresTheApplicationToAcceptTheMark) {
  for (const bool refuses : {true, false}) {
    SCOPED_TRACE(refuses);
    CommitForUndo(@"日本", @"前", @"後");
    mock_client_.refuseMark = refuses;
    mock_client_.hideMarkedRange = YES;
    if (refuses) {
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(UndoOutput(-2, 2)), Return(true)));
    } else {
      ExpectSuccessfulUndo(UndoOutput(-2, 2));
    }
    [controller_ invokeUndo:mock_client_];
    EXPECT_TRUE([mock_client_.document isEqualToString:(refuses ? @"前日本後" : @"前よみ後")]);
    EXPECT_EQ([[controller_ composedString:nil] length], refuses ? 0 : 2);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, UndoRequiresTheSameTextInsideTheMark) {
  for (const bool at_caret : {false, true}) {
    SCOPED_TRACE(at_caret);
    CommitForUndo(@"日本", @"前", @"後");
    mock_client_.onMarkedRange = ^{
      if (!mock_client_.documentMarkedRange.length) return;
      mock_client_.markAtCaret = at_caret;
      mock_client_.document = @"前東京後";
    };
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(UndoOutput(-2, 2)), Return(true)));
    [controller_ invokeUndo:mock_client_];
    EXPECT_TRUE([mock_client_.document isEqualToString:@"前東京後"]);
    EXPECT_EQ([[controller_ composedString:nil] length], 0);
    mock_client_.onMarkedRange = nil;
    mock_client_.markAtCaret = NO;
    EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
    ExpectNextCommitAtEnd(@"前東京後");
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, UndoWithAReportedMarkButNoMarkedSubstring) {
  CommitForUndo(@"日本", @"前", @"後");
  mock_client_.onMarkedRange = ^{
    mock_client_.readsNil = mock_client_.documentMarkedRange.length != 0;
  };
  ExpectSuccessfulUndo(UndoOutput(-2, 2));
  [controller_ invokeUndo:mock_client_];
  EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"よみ"]);
  mock_client_.onMarkedRange = nil;
  mock_client_.readsNil = NO;
  [controller_ commitText:"ヨミ" client:mock_client_];
  ExpectNextCommitAtEnd(@"前ヨミ後");
}

TEST_F(MozcImkInputControllerTest, UndoChecksALongerReadingInASizeLimitedClient) {
  CommitForUndo(@"日本", @"前", @"後");
  mock_client_.readLimit = 2;
  auto preview = UndoOutput(-2, 2);
  *preview.mutable_preedit() = PreeditOutput("にほん", 3).preedit();
  ExpectSuccessfulUndo(preview);
  [controller_ invokeUndo:mock_client_];
  EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"にほん"]);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前にほん後"]);
  [controller_ commitText:"ニホン" client:mock_client_];
  ExpectNextCommitAtEnd(@"前ニホン後");
}

TEST_F(MozcImkInputControllerTest, UndoWithCaretMarkAndLongerReadingLeavesSuffixAlone) {
  controller_.mode = commands::HIRAGANA;
  CommitForUndo(@"日本", @"前", @"後段");
  mock_client_.readLimit = 2;
  mock_client_.markAtCaret = YES;
  auto preview = UndoOutput(-2, 2);
  *preview.mutable_preedit() = PreeditOutput("にほん", 3).preedit();
  ExpectSuccessfulUndo(preview);
  [controller_ invokeUndo:mock_client_];
  EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"にほん"]);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前にほん後段"]);
  Mock::VerifyAndClearExpectations(mock_mozc_client_);
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("にほんい", 4)), Return(true)));
  EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前にほんい後段"]);
  EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 4)));
  EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"にほんい"]);
}

TEST_F(MozcImkInputControllerTest, UndoWithoutMarkedRangeDoesNotLeaveAnAmbiguousMark) {
  mock_client_.hideMarkedRange = YES;
  for (const bool refuses : {false, true}) {
    SCOPED_TRACE(refuses);
    CommitForUndo(@"日本", @"前", @"後");
    mock_client_.refuseMark = refuses;
    auto preview = UndoOutput(-2, 2);
    *preview.mutable_preedit() = PreeditOutput("日本", 2).preedit();
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(preview), Return(true)));
    [controller_ invokeUndo:mock_client_];
    EXPECT_EQ([[controller_ composedString:nil] length], 0);
    EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
    ExpectNextCommitAtEnd(@"前日本後");
  }
}

TEST_F(MozcImkInputControllerTest, UndoWithoutMarkedRangeChecksTheCaretForOverlappingText) {
  mock_client_.hideMarkedRange = YES;
  for (const bool refuses : {true, false}) {
    SCOPED_TRACE(refuses);
    CommitForUndo(@"日本", @"前", @"語後");
    mock_client_.refuseMark = refuses;
    // The restored spelling already occurs here even if marking was refused.
    auto preview = UndoOutput(-2, 2);
    *preview.mutable_preedit() = PreeditOutput("日本語", 3).preedit();
    if (refuses) {
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(preview), Return(true)));
    } else {
      ExpectSuccessfulUndo(preview);
    }
    [controller_ invokeUndo:mock_client_];
    EXPECT_EQ([[controller_ composedString:nil] length], refuses ? 0 : 3);
    EXPECT_TRUE([mock_client_.document isEqualToString:(refuses ? @"前日本語後" : @"前日本語語後")]);
  }
}

TEST_F(MozcImkInputControllerTest, UndoRestoresOnlyItsOwnMarkOnFailure) {
  for (const bool disconnected : {false, true}) {
    SCOPED_TRACE(disconnected);
    CommitForUndo(@"𠮷山", @"前", @"後");
    InSequence ordered;
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(UndoOutput(-2, 2)), Return(true)));
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::UNDO), _, NotNull()))
        .WillOnce([this, disconnected](const auto &request, const auto &, commands::Output *output) {
          ExpectUndoRequest(request);
          EXPECT_TRUE([mock_client_.document isEqualToString:@"前よみ後"]);
          // An expired ID returns the mode but no deletion.
          output->set_consumed(true);
          return !disconnected;
        });
    if (disconnected) {
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _, NotNull()))
          .WillOnce(Return(true));
    }
    [controller_ invokeUndo:mock_client_];
    EXPECT_EQ([[controller_ composedString:nil] length], 0);
    EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
    ExpectNextCommitAtEnd(@"前𠮷山後");
  }
}

TEST_F(MozcImkInputControllerTest, UndoCannotConfirmOrReplaceANewerEdit) {
  for (const bool confirming : {false, true}) {
    SCOPED_TRACE(confirming);
    CommitForUndo(@"日本");
    auto new_input = ^{
      mock_client_.onMarkedRange = nil;
      const auto next = PreeditOutput("東京", 2);
      [controller_ processOutput:&next client:mock_client_];
    };
    InSequence ordered;
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(commands::SessionCommand::PREPARE_UNDO), _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(UndoOutput(-2, 2)), Return(true)));
    if (confirming) {
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::UNDO), _, NotNull()))
          .WillOnce([new_input](const auto &, const auto &, commands::Output *) {
            new_input();
            return false;
          });
    } else {
      mock_client_.onMarkedRange = ^{
        if (mock_client_.documentMarkedRange.length) new_input();
      };
    }
    [controller_ invokeUndo:mock_client_];
    EXPECT_TRUE([mock_client_.document isEqualToString:@"東京"]);
    EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"東京"]);
    [controller_ updateComposedString:nullptr];
  }
}

TEST_F(MozcImkInputControllerTest, DoubleTapKanaUndo) {
  CheckDeclinedUndo({1, 1.499}, 1);
}

TEST_F(MozcImkInputControllerTest, DoubleTapKanaUndoTimeOver) {
  CheckDeclinedUndo({1, 1.5, 2.001}, 0);
}

TEST_F(MozcImkInputControllerTest, SingleAndDoubleTapKanaUndo) {
  CheckDeclinedUndo({1, 2, 2.25}, 1);
}

TEST_F(MozcImkInputControllerTest, TripleTapKanaUndo) {
  CheckDeclinedUndo({1, 1.125, 1.25}, 2);
}

TEST_F(MozcImkInputControllerTest, QuadrupleTapKanaUndo) {
  CheckDeclinedUndo({1, 1.125, 1.25, 1.375}, 3);
}

TEST_F(MozcImkInputControllerTest, DoubleTapEisuCommitRawText) {
  EXPECT_TRUE(SendKeyEvent(kVK_JIS_Eisu, controller_, mock_client_, @" ", 1));
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::COMMIT_RAW_TEXT), _, NotNull()))
      .WillOnce(Return(true));
  EXPECT_TRUE(SendKeyEvent(kVK_JIS_Eisu, controller_, mock_client_, @" ", 1.25));
}

// What the application answers x what Zenz asks -> what the converter is
// sent. Only the cursor position and the text read are trusted: the document
// length is never asked.
TEST_F(MozcImkInputControllerTest, PrecedingContextFollowsTheApplicationAnswer) {
  NSString *const kAlnum = @"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
  NSMutableString *longText = [NSMutableString string];
  for (int i = 0; i < 300; ++i) {
    [longText appendFormat:@"%c", 'a' + i % 26];
  }
  struct Row {
    const char *name;
    NSString *text;
    NSRange selection;
    BOOL zeroLength;     // web views
    NSUInteger readLimit;  // Chromium
    BOOL readsNil;
    BOOL throwsOnRead;
    uint32_t zenzLength;
    BOOL answered;
    const char *preceding;  // nullptr: not set
    const char *zenz;       // nullptr: not set
    int reads;
  };
  const Row rows[] = {
      {"text app", kAlnum, NSMakeRange(30, 0), NO, 0, NO, NO, 24, YES,
       "ABCDEFGHIJKLMNOPQRST", "6789ABCDEFGHIJKLMNOPQRST", 1},
      {"web view: length 0", kAlnum, NSMakeRange(30, 0), YES, 0, NO, NO, 24, YES,
       "ABCDEFGHIJKLMNOPQRST", "6789ABCDEFGHIJKLMNOPQRST", 1},
      {"Mozc only", kAlnum, NSMakeRange(30, 0), YES, 0, NO, NO, 0, YES,
       "ABCDEFGHIJKLMNOPQRST", nullptr, 1},
      {"short text before", kAlnum, NSMakeRange(5, 0), YES, 0, NO, NO, 24, YES,
       "01234", "01234", 1},
      {"text selected", kAlnum, NSMakeRange(3, 5), YES, 0, NO, NO, 24, YES,
       "012", "012", 1},
      {"position 0: nothing before", kAlnum, NSMakeRange(0, 0), YES, 0, NO, NO, 24,
       YES, "", "", 0},
      {"position 0, Mozc only", kAlnum, NSMakeRange(0, 0), NO, 0, NO, NO, 0, YES,
       "", nullptr, 0},
      {"no position", kAlnum, NSMakeRange(NSNotFound, NSNotFound), NO, 0, NO, NO,
       24, NO, nullptr, nullptr, 0},
      {"reads nil", kAlnum, NSMakeRange(30, 0), YES, 0, YES, NO, 24, NO, nullptr,
       nullptr, 1},
      {"throws", kAlnum, NSMakeRange(30, 0), NO, 0, NO, YES, 24, NO, nullptr,
       nullptr, 1},
      {"position past the text", @"abc", NSMakeRange(10, 0), YES, 0, NO, NO, 24,
       NO, nullptr, nullptr, 1},
      {"Chromium, within 100 units", longText, NSMakeRange(300, 0), YES, 100, NO,
       NO, 24, YES, "uvwxyzabcdefghijklmn", "qrstuvwxyzabcdefghijklmn", 1},
      {"Chromium, more than 100 units: read again", longText, NSMakeRange(300, 0),
       YES, 100, NO, NO, 128, YES, "uvwxyzabcdefghijklmn",
       "stuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmn",
       2},
  };
  for (const Row &row : rows) {
    SCOPED_TRACE(row.name);
    MockClient *client = [[MockClient alloc] init];
    [client setAttributedString:[[NSAttributedString alloc] initWithString:row.text]];
    client.expectedRange = row.selection;
    client.answersZeroLength = row.zeroLength;
    client.readLimit = row.readLimit;
    client.readsNil = row.readsNil;
    client.throwsOnRead = row.throwsOnRead;
    controller_.imkClientForTest = client;
    [controller_ activateServer:client];

    commands::Context context;
    context.set_preceding_text("stale");
    context.set_zenz_preceding_text("stale");
    EXPECT_EQ([controller_ fillPrecedingContext:&context
                                         client:(id)client
                                     zenzLength:row.zenzLength],
              row.answered);
    if (row.preceding == nullptr) {
      EXPECT_FALSE(context.has_preceding_text());
    } else {
      ASSERT_TRUE(context.has_preceding_text());
      EXPECT_EQ(context.preceding_text(), row.preceding);
    }
    if (row.zenz == nullptr) {
      EXPECT_FALSE(context.has_zenz_preceding_text());
    } else {
      ASSERT_TRUE(context.has_zenz_preceding_text());
      EXPECT_EQ(context.zenz_preceding_text(), row.zenz);
    }
    EXPECT_EQ([client getCounter:"attributedSubstringFromRange:"], row.reads);
    EXPECT_EQ([client getCounter:"length"], 0);
  }
}

TEST_F(MozcImkInputControllerTest, PrecedingContextRejectsAnInactiveFieldBeforeReading) {
  MockClient *other = [[MockClient alloc] init];
  controller_.imkClientForTest = other;
  [controller_ activateServer:other];
  commands::Context context;
  context.set_preceding_text("stale");
  context.set_zenz_preceding_text("stale");
  EXPECT_FALSE([controller_ fillPrecedingContext:&context client:(id)mock_client_ zenzLength:24]);
  EXPECT_FALSE(context.has_preceding_text() || context.has_zenz_preceding_text());
  EXPECT_EQ([mock_client_ getCounter:"selectedRange"], 0);
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
}

TEST_F(MozcImkInputControllerTest, PrecedingContextDropsAHalfCharacterAtTheStart) {
  // "A", U+1F600 (two UTF-16 units), then 19 "B": the 20 units Mozc reads
  // start in the middle of U+1F600.
  NSMutableString *text = [NSMutableString stringWithString:@"A\U0001F600"];
  for (int i = 0; i < 19; ++i) {
    [text appendString:@"B"];
  }
  [mock_client_ setAttributedString:[[NSAttributedString alloc] initWithString:text]];
  mock_client_.expectedRange = NSMakeRange([text length], 0);

  commands::Context context;
  EXPECT_TRUE([controller_ fillPrecedingContext:&context
                                         client:(id)mock_client_
                                     zenzLength:0]);
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:2:20"], 1);
  EXPECT_EQ(context.preceding_text(), std::string(19, 'B'));
}

TEST_F(MozcImkInputControllerTest, FailedReplayPreservesTheMarkBeforeTheNextKey) {
  controller_.mode = commands::HIRAGANA;
  for (bool changed : {false, true}) {
    SCOPED_TRACE(changed);
    SetDocument(@"前後", NSMakeRange(1, 0));
    const auto visible = PreeditOutput("きょうは", 4);
    [controller_ updateComposedString:&visible.preedit()];
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce([&](const auto &, const auto &, commands::Output *output) {
          if (changed) {
            const auto newer = PreeditOutput("東京", 2);
            [controller_ processOutput:&newer client:mock_client_];
          }
          output->set_error_code(commands::Output::RESTORE_FAILED);
          return false;
        });
    EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_));
    if (changed) {
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前東京後"]);
      EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"東京"]);
      [controller_ updateComposedString:nullptr];
    } else {
      EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
      EXPECT_EQ([[controller_ composedString:nil] length], 0);
      ExpectNextCommitAtEnd(@"前きょうは後");
    }
  }
}

TEST_F(MozcImkInputControllerTest, FailedReplayKeepsTextChangedInsideTheApplicationsMark) {
  controller_.mode = commands::HIRAGANA;
  controller_.secureEventInputStateForTest = 0;
  struct Row {
    bool at_caret;
    uint32_t requested;
    NSUInteger actual;
    bool hidden = false;
    bool extended = false;
    bool missing_start = false;
  };
  // A client may ignore a request to put the caret inside the word.
  const Row rows[] = {{false, 2, 2}, {true, 2, 2}, {true, 1, 2}, {true, 1, 1},
                      {false, 0, 0}, {false, 2, 2, true}, {false, 2, 2, false, true},
                      {false, 2, 2, false, false, true}};
  for (const auto [at_caret, requested, actual, hidden, extended, missing_start] : rows) {
    SCOPED_TRACE(requested);
    SCOPED_TRACE(actual);
    SetDocument(@"前後段", NSMakeRange(1, 0));
    auto visible = PreeditOutput("日本", 2);
    visible.mutable_preedit()->set_cursor(requested);
    mock_client_.hideSelection = missing_start;
    [controller_ updateComposedString:&visible.preedit()];
    mock_client_.hideSelection = NO;
    mock_client_.expectedRange = NSMakeRange(1 + actual, 0);
    // TextEdit can report a range covering the following two characters.
    mock_client_.markAtCaret = at_caret;
    mock_client_.hideMarkedRange = hidden;
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce([&](const auto &, const auto &, commands::Output *output) {
          // Only the application changes. The caret and start stay in place.
          mock_client_.document = extended ? @"前東京駅後段" : @"前東京後段";
          mock_client_.documentMarkedRange = NSMakeRange(1, extended ? 3 : 2);
          output->set_error_code(commands::Output::RESTORE_FAILED);
          return false;
        });
    EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_));
    mock_client_.hideMarkedRange = NO;
    EXPECT_TRUE([mock_client_.document isEqualToString:(extended ? @"前東京駅後段" : @"前東京後段")]);
    EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
    EXPECT_EQ([[controller_ composedString:nil] length], 0);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("う", 1)), Return(true)));
    EXPECT_TRUE(SendKeyEvent(kVK_ANSI_U, controller_, mock_client_, @"u"));
    EXPECT_TRUE([mock_client_.document isEqualToString:(extended ? @"前東京駅う後段" : @"前東京う後段")]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(extended ? 4 : 3, 1)));
    [controller_ updateComposedString:nullptr];
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, FailedReplayFollowsAMarkMovedByTheApplication) {
  controller_.mode = commands::HIRAGANA;
  controller_.secureEventInputStateForTest = 0;
  SetDocument(@"前後段", NSMakeRange(1, 0));
  const auto visible = PreeditOutput("日本", 2);
  [controller_ updateComposedString:&visible.preedit()];
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
      .WillOnce([&](const auto &, const auto &, commands::Output *output) {
        mock_client_.document = @"前追東京後段";
        mock_client_.documentMarkedRange = NSMakeRange(2, 2);
        output->set_error_code(commands::Output::RESTORE_FAILED);
        return false;
      });
  EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_));
  EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
  ExpectNextCommitAtEnd(@"前追東京後段");
}

TEST_F(MozcImkInputControllerTest, FailedReplayDoesNotReadPastAnUnknownCaret) {
  controller_.mode = commands::HIRAGANA;
  controller_.secureEventInputStateForTest = 0;
  SetDocument(@"前後段", NSMakeRange(1, 0));
  mock_client_.hideSelection = YES;
  mock_client_.markAtCaret = YES;
  const auto visible = PreeditOutput("日本", 2);
  [controller_ updateComposedString:&visible.preedit()];
  commands::Output failed;
  failed.set_error_code(commands::Output::RESTORE_FAILED);
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(failed), Return(false)));
  EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_));
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:3:2"], 0);
  EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
  mock_client_.hideSelection = NO;
  mock_client_.markAtCaret = NO;
  ExpectNextCommitAtEnd(@"前日本後段");
}

TEST_F(MozcImkInputControllerTest, FailedReplayRetriesOnlyTheNewCharacter) {
  controller_.mode = commands::HIRAGANA;
  SetDocument(@"前後", NSMakeRange(1, 0));
  const auto visible = PreeditOutput("きょうは", 4);
  [controller_ updateComposedString:&visible.preedit()];
  commands::Output failed;
  failed.set_error_code(commands::Output::RESTORE_FAILED);
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(failed), Return(false)))
      .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("い", 1)), Return(true)));
  EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうはい後"]);
  EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(5, 1)));
}

TEST_F(MozcImkInputControllerTest, FailedReplayDuringModeSwitchPreservesTheDisplayedText) {
  commands::Output failed;
  failed.set_error_code(commands::Output::RESTORE_FAILED);
  for (const auto mode : {commands::DIRECT, commands::FULL_KATAKANA}) {
    SCOPED_TRACE(mode);
    controller_.mode = commands::HIRAGANA;
    SetDocument(@"前後", NSMakeRange(1, 0));
    const auto visible = PreeditOutput("きょうは", 4);
    [controller_ updateComposedString:&visible.preedit()];
    if (mode == commands::DIRECT) {
      EXPECT_CALL(*mock_mozc_client_,
                  SendKeyWithContext(HasSpecialKey(commands::KeyEvent::OFF), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(failed), Return(false)));
    } else {
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(commands::SessionCommand::SWITCH_COMPOSITION_MODE),
                                         _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(failed), Return(false)));
    }
    [controller_ switchMode:mode client:mock_client_];
    EXPECT_EQ(controller_.mode, mode);
    EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうは後"]);
    EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
    EXPECT_EQ([[controller_ composedString:nil] length], 0);
    EXPECT_FALSE(controller_.rendererCommand.visible());
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, FailedReplayLeavesAChangedSelectionOrCaretAlone) {
  controller_.mode = commands::HIRAGANA;
  controller_.secureEventInputStateForTest = 0;
  const auto visible = PreeditOutput("きょうは", 4);
  struct Row {
    NSRange selection;
    bool hidden;
  };
  const Row rows[] = {{{5, 2}, false}, {{5, 2}, true}, {{7, 0}, false}, {{7, 0}, true}};
  for (const bool submit : {false, true}) {
    SCOPED_TRACE(submit);
    for (const auto [selection, hidden] : rows) {
      SCOPED_TRACE(hidden);
      SCOPED_TRACE(selection.location);
      SetDocument(@"前後段", NSMakeRange(1, 0));
      [controller_ updateComposedString:&visible.preedit()];
      const auto unmark = [&](const auto &, const auto &, commands::Output *output) {
        // The application committed the mark, then selected or moved past 後段.
        mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
        mock_client_.expectedRange = selection;
        mock_client_.hideMarkedRange = hidden;
        mock_client_.readsNil = hidden;
        output->set_error_code(commands::Output::RESTORE_FAILED);
        return false;
      };
      if (submit) {
        EXPECT_CALL(*mock_mozc_client_,
                    SendCommandWithContext(Type(commands::SessionCommand::SUBMIT), _, NotNull()))
            .WillOnce(unmark);
        [controller_ commitComposition:mock_client_];
      } else {
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull())).WillOnce(unmark);
        EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
      }
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうは後段"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, selection));
      EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
      EXPECT_EQ([[controller_ composedString:nil] length], 0);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, FailedReplayDoesNotReinsertAnAlreadyProtectedMark) {
  const auto visible = PreeditOutput("きょうは", 4);
  const NSRange positions[] = {NSMakeRange(7, 0), NSMakeRange(5, 2)};
  for (bool live : {false, true}) {
    for (NSRange position : positions) {
      SCOPED_TRACE(testing::Message() << "live=" << live << " selected=" << position.length);
      mock_client_ = [[MockClient alloc] init];
      SetUpController();
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      controller_.secureEventInputStateForTest = 0;
      SetDocument(@"前後段", NSMakeRange(1, 0));
      [controller_ updateComposedString:&visible.preedit() liveConversion:live];
      ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 4)));
      const int ranges = [mock_client_ getCounter:"selectedRange"];

      // Protection is already on before Return and remains on throughout.
      controller_.secureEventInputStateForTest = 1;
      int sends = 0;
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _))
          .WillRepeatedly([&](const auto &key, const auto &context, commands::Output *output) {
            ++sends;
            EXPECT_EQ(key.special_key(), commands::KeyEvent::ENTER);
            EXPECT_EQ(context.input_field_type(), commands::Context::PASSWORD);
            EXPECT_FALSE(context.has_preceding_text() || context.has_zenz_preceding_text());
            // The host alone finishes the mark, then moves or selects other text.
            mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
            mock_client_.expectedRange = position;
            output->set_error_code(commands::Output::RESTORE_FAILED);
            return false;
          });
      EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_, @"\r"));
      EXPECT_EQ(sends, 1);
      EXPECT_EQ([mock_client_ getCounter:"selectedRange"], ranges);
      EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
      EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 1);
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうは後段"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, position));
      EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, FailedReplayStopsWhenProtectionStartsDuringCaretRead) {
  controller_.mode = commands::HIRAGANA;
  const auto visible = PreeditOutput("きょうは", 4);
  const NSRange selection = NSMakeRange(5, 2);
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    controller_.useLiveConversionForTest = live;
    controller_.secureEventInputStateForTest = 0;
    SetDocument(@"前後段", NSMakeRange(1, 0));
    [controller_ updateComposedString:&visible.preedit() liveConversion:live];
    const int ranges = [mock_client_ getCounter:"selectedRange"];
    const int marks = [mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"];
    mock_client_.onSelectionRead = ^{
      mock_client_.onSelectionRead = nil;
      controller_.secureEventInputStateForTest = 1;
    };
    int sends = 0;
    int marks_at_dispatch = -1;
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _))
        .WillRepeatedly([&](const auto &, const auto &context, commands::Output *output) {
          ++sends;
          EXPECT_EQ(context.input_field_type(), commands::Context::PASSWORD);
          EXPECT_FALSE(context.has_preceding_text() || context.has_zenz_preceding_text());
          marks_at_dispatch = [mock_client_ getCounter:"markedRange"];
          // The app ended the mark while this protected request was pending.
          // Failed restoration must not overwrite the new selection.
          mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
          mock_client_.expectedRange = selection;
          output->set_error_code(commands::Output::RESTORE_FAILED);
          return false;
        });
    EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
    EXPECT_EQ(sends, 1);
    EXPECT_EQ([mock_client_ getCounter:"selectedRange"], ranges + 1);
    EXPECT_EQ([mock_client_ getCounter:"markedRange"], marks_at_dispatch);
    EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
    EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
    EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], marks);
    EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうは後段"]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, selection));
    EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

void MozcImkInputControllerTest::FailReturnAsProtectionStarts(MockClient *client, NSRange moved) {
  const int ranges = [client getCounter:"selectedRange"];
  int marks_at_dispatch = -1;
  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
      .WillOnce([&](const auto &, const auto &, commands::Output *output) {
        // The mark still lived at dispatch. Fail restoration and, in some
        // cases, let the host finish that mark while the request is pending.
        marks_at_dispatch = [client getCounter:"markedRange"];
        if (moved.location != NSNotFound) {
          client.documentMarkedRange = NSMakeRange(NSNotFound, 0);
          client.expectedRange = moved;
        }
        controller_.secureEventInputStateForTest = 1;
        output->set_error_code(commands::Output::RESTORE_FAILED);
        return false;
      });
  EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, client, @"\r"));
  Mock::VerifyAndClearExpectations(mock_mozc_client_);
  EXPECT_EQ([client getCounter:"selectedRange"], ranges + 1);
  EXPECT_EQ([client getCounter:"markedRange"], marks_at_dispatch);
  EXPECT_EQ([client getCounter:"attributedSubstringFromRange:"], 0);
  EXPECT_EQ([client getCounter:"insertText:replacementRange:"], 0);
  EXPECT_EQ([client getCounter:"setMarkedText:selectionRange:replacementRange:"], 1);
  EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
}

void MozcImkInputControllerTest::InterruptRecovery(bool live, NSRange moved, bool show_candidate) {
  mock_client_ = [[MockClient alloc] init];
  SetUpController();
  controller_.mode = commands::HIRAGANA;
  controller_.useLiveConversionForTest = live;
  SetDocument(@"前後", NSMakeRange(1, 0));
  auto visible = PreeditOutput("きょうは", 4);
  visible.set_live_conversion(live);
  if (show_candidate) {
    SetCandidatePosition(mock_client_, 50);
    *visible.mutable_candidate_window() = FocusedCandidate("今日は").candidate_window();
  }
  [controller_ processOutput:&visible client:mock_client_];
  if (show_candidate) {
    RunCandidateUpdates();
    ExpectCandidate(mock_renderer_, "今日は", 50);
  }
  const bool unmarked = moved.location != NSNotFound;
  FailReturnAsProtectionStarts(mock_client_, moved);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうは後"]);
  EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange,
                           unmarked ? NSMakeRange(NSNotFound, 0) : NSMakeRange(1, 4)));
  if (unmarked) EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, moved));
}

TEST_F(MozcImkInputControllerTest, FailedReplayKeepsInterruptedMarksInTwoFields) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    InterruptRecovery(live);
    MockClient *a = mock_client_;
    MockClient *b = [[MockClient alloc] init];
    const auto activate = [&](MockClient *field) {
      controller_.imkClientForTest = field;
      [controller_ activateServer:field];
    };
    // Reuse A's controller. Interrupt an independent edit in B before
    // returning to either field, with a distinct start and mark length.
    controller_.secureEventInputStateForTest = 0;
    activate(b);
    b.document = @"別の欄";
    b.expectedRange = NSMakeRange(2, 0);
    b.documentMarkedRange = NSMakeRange(NSNotFound, 0);
    const auto visible = PreeditOutput("あす", 2);
    [controller_ updateComposedString:&visible.preedit() liveConversion:live];
    FailReturnAsProtectionStarts(b);
    const int ranges_a = [a getCounter:"selectedRange"];
    const int ranges_b = [b getCounter:"selectedRange"];
    EXPECT_TRUE(NSEqualRanges(a.documentMarkedRange, NSMakeRange(1, 4)));
    EXPECT_TRUE(NSEqualRanges(b.documentMarkedRange, NSMakeRange(2, 2)));

    const auto append = [&](MockClient *field, unsigned short code, NSString *key, const char *text) {
      activate(field);
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce([&](const auto &, const auto &context, commands::Output *output) {
            EXPECT_EQ(context.input_field_type(), commands::Context::PASSWORD);
            EXPECT_FALSE(context.has_preceding_text() || context.has_zenz_preceding_text());
            *output = PreeditOutput(text, 1);
            return true;
          });
      EXPECT_TRUE(SendKeyEvent(code, controller_, field, key));
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    };
    append(a, kVK_ANSI_A, @"a", "あ");
    EXPECT_TRUE([a.document isEqualToString:@"前きょうはあ後"]);
    EXPECT_TRUE(NSEqualRanges(a.documentMarkedRange, NSMakeRange(5, 1)));
    EXPECT_TRUE([b.document isEqualToString:@"別のあす欄"]);
    EXPECT_TRUE(NSEqualRanges(b.documentMarkedRange, NSMakeRange(2, 2)));
    append(b, kVK_ANSI_I, @"i", "い");
    EXPECT_TRUE([a.document isEqualToString:@"前きょうはあ後"]);
    EXPECT_TRUE(NSEqualRanges(a.documentMarkedRange, NSMakeRange(5, 1)));
    EXPECT_TRUE([b.document isEqualToString:@"別のあすい欄"]);
    EXPECT_TRUE(NSEqualRanges(b.documentMarkedRange, NSMakeRange(4, 1)));
    EXPECT_EQ([a getCounter:"selectedRange"], ranges_a);
    EXPECT_EQ([b getCounter:"selectedRange"], ranges_b);
    EXPECT_EQ([a getCounter:"attributedSubstringFromRange:"], 0);
    EXPECT_EQ([b getCounter:"attributedSubstringFromRange:"], 0);
  }
}

TEST_F(MozcImkInputControllerTest, FailedReplayKeepsOrphanedMarkThroughTheNextKey) {
  enum Host { kMarked, kMoved, kSelected, kOtherField, kRewritten, kShifted, kRefused };
  struct Row {
    Host host;
    NSString *after;
    NSUInteger start;
  };
  const Row rows[] = {
      {kMarked, @"前きょうはあ後", 5},
      {kMoved, @"前きょうは後あ", 6},
      {kSelected, @"前きょうはあ", 5},  // Only the new character replaces 後.
      {kOtherField, @"別あの欄", 1},
      {kRewritten, @"前あしたはあ後", 5},
      {kShifted, @"前追きょうはあ後", 6},
      {kRefused, @"前きょうはあ後", 5},
  };
  const auto check = [&](const Row &row, bool live, bool protected_next, bool commit) {
    SCOPED_TRACE(testing::Message() << "host=" << row.host << " live=" << live
                                    << " protected=" << protected_next << " commit=" << commit);
    const bool unmarked = row.host == kMoved || row.host == kSelected;
    const NSRange moved = row.host == kMoved ? NSMakeRange(6, 0) : NSMakeRange(5, 1);
    InterruptRecovery(live, unmarked ? moved : NSMakeRange(NSNotFound, 0));
    const int ranges = [mock_client_ getCounter:"selectedRange"];
    int sends = 0;
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _))
        .WillRepeatedly([&](const auto &, const auto &context, commands::Output *output) {
          ++sends;
          // The new session knows only the next character.
          if (protected_next) {
            EXPECT_EQ(context.input_field_type(), commands::Context::PASSWORD);
            EXPECT_FALSE(context.has_preceding_text() || context.has_zenz_preceding_text());
          }
          if (commit) {
            output->set_consumed(true);
            output->mutable_result()->set_type(commands::Result::STRING);
            output->mutable_result()->set_value("あ");
          } else {
            *output = PreeditOutput("あ", 1);
          }
          return true;
        });
    controller_.secureEventInputStateForTest = protected_next;
    MockClient *target = mock_client_;
    if (row.host == kOtherField) {
      target = [[MockClient alloc] init];
      target.document = @"別の欄";
      target.documentMarkedRange = NSMakeRange(NSNotFound, 0);
      target.expectedRange = NSMakeRange(1, 0);
      controller_.imkClientForTest = target;
      [controller_ activateServer:target];
    } else if (row.host == kRewritten) {
      mock_client_.document = @"前あしたは後";
    } else if (row.host == kShifted) {
      mock_client_.document = @"前追きょうは後";
      mock_client_.documentMarkedRange = NSMakeRange(2, 4);
      mock_client_.expectedRange = NSMakeRange(2, 0);
    } else if (row.host == kRefused) {
      mock_client_.hideMarkedRange = YES;
      EXPECT_FALSE(SendKeyEvent(kVK_ANSI_I, controller_, target, @"i"));
      EXPECT_EQ(sends, 0);
      EXPECT_GT([target getCounter:"markedRange"], 0);
      EXPECT_EQ([target getCounter:"insertText:replacementRange:"], 0);
      EXPECT_TRUE([target.document isEqualToString:@"前きょうは後"]);
      EXPECT_TRUE(NSEqualRanges(target.documentMarkedRange, NSMakeRange(1, 4)));
      mock_client_.hideMarkedRange = NO;
    }
    EXPECT_TRUE(SendKeyEvent(kVK_ANSI_A, controller_, target, @"a"));
    EXPECT_EQ(sends, 1);
    if (protected_next) {
      EXPECT_EQ([mock_client_ getCounter:"selectedRange"], ranges);
      EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
      if (target != mock_client_) {
        EXPECT_EQ([target getCounter:"selectedRange"], 0);
        EXPECT_EQ([target getCounter:"attributedSubstringFromRange:"], 0);
      }
    }
    if (target != mock_client_) {
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうは後"]);
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
    }
    if (unmarked || target != mock_client_) {
      EXPECT_EQ([target getCounter:"insertText:replacementRange:"], commit ? 1 : 0);
    }
    EXPECT_TRUE([target.document isEqualToString:row.after]);
    EXPECT_TRUE(NSEqualRanges(target.documentMarkedRange,
                            commit ? NSMakeRange(NSNotFound, 0) : NSMakeRange(row.start, 1)));
    if (row.host == kOtherField && commit) {
      // B committed normally. A can still own its original mark when the
      // same controller is reactivated there.
      controller_.imkClientForTest = mock_client_;
      [controller_ activateServer:mock_client_];
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_A, controller_, mock_client_, @"a"));
      EXPECT_EQ(sends, 2);
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうはあ後"]);
      EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
      EXPECT_TRUE([target.document isEqualToString:row.after]);
      if (protected_next) {
        EXPECT_EQ([mock_client_ getCounter:"selectedRange"], ranges);
        EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
      }
    }
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  };
  for (const Row &row : rows) {
    for (bool live : {false, true}) {
      for (bool protected_next : {false, true}) {
        if ((row.host == kRewritten || row.host == kShifted) && protected_next) continue;
        if (row.host == kRefused && !protected_next) continue;
        for (bool commit : {false, true}) check(row, live, protected_next, commit);
      }
    }
  }
}

TEST_F(MozcImkInputControllerTest, FailedReplayDoesNotMoveAnUnreportedCaretBackToTheMark) {
  for (bool live : {false, true}) {
    for (bool hidden : {false, true}) {
      SCOPED_TRACE(testing::Message() << live << "/" << hidden);
      // A visible caret may be inside the old word. An unavailable one
      // may have moved beyond it. Neither should jump to its former end.
      const NSRange caret = NSMakeRange(hidden ? 6 : 2, 0);
      InterruptRecovery(live, caret);
      controller_.secureEventInputStateForTest = 0;
      // The old spelling still matches, but the app no longer reports a mark.
      mock_client_.hideMarkedRange = YES;
      mock_client_.hideSelection = hidden;
      int sends = 0;
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _))
          .WillRepeatedly([&](const auto &, const auto &, auto *) {
            ++sends;
            return false;
          });
      EXPECT_FALSE(SendKeyEvent(kVK_ANSI_A, controller_, mock_client_, @"a"));
      EXPECT_EQ(sends, 0);
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
      EXPECT_EQ([mock_client_ getCounter:"setMarkedText:selectionRange:replacementRange:"], 1);
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうは後"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, caret));
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, ScriptSwitchCannotReplaceANewerEdit) {
  for (bool live : {false, true}) {
    for (bool secure : {false, true}) {
      for (bool during_query : {false, true}) {
        SCOPED_TRACE(testing::Message() << live << "/" << secure << "/" << during_query);
        mock_client_ = [[MockClient alloc] init];
        SetUpController();
        controller_.mode = commands::HIRAGANA;
        controller_.useLiveConversionForTest = live;
        controller_.secureEventInputStateForTest = secure;
        SetDocument(@"前後", NSMakeRange(1, 0));
        const auto original = PreeditOutput("あ", 1);
        [controller_ updateComposedString:&original.preedit() liveConversion:live];
        const auto replace = ^{
          mock_client_.onMarkedRange = nil;
          mock_client_.onSelectionRead = nil;
          const auto newer = PreeditOutput("い", 1);
          [controller_ processOutput:&newer client:mock_client_];
        };
        if (during_query) {
          if (secure) mock_client_.onMarkedRange = replace;
          else mock_client_.onSelectionRead = replace;
        }
        int sends = 0;
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _))
            .WillRepeatedly([&](const auto &, const auto &, commands::Output *output) {
              ++sends;
              if (!during_query) replace();
              *output = PreeditOutput("ア", 1);
              return true;
            });
        [controller_ toggleHiraganaKatakana:mock_client_];
        EXPECT_EQ(sends, during_query ? 0 : 1);
        EXPECT_TRUE([mock_client_.document isEqualToString:@"前い後"]);
        EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 1)));
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
      }
    }
  }
}

TEST_F(MozcImkInputControllerTest, FailedReplayLeavesANewerEditDuringMarkLookupAlone) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    InterruptRecovery(live);
    const int ranges = [mock_client_ getCounter:"selectedRange"];
    mock_client_.onMarkedRange = ^{
      mock_client_.onMarkedRange = nil;
      mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
      const auto newer = PreeditOutput("新", 1);
      [controller_ processOutput:&newer client:mock_client_];
    };
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
    EXPECT_TRUE(SendKeyEvent(kVK_ANSI_A, controller_, mock_client_, @"a"));
    EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうは新後"]);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(5, 1)));
    EXPECT_TRUE([[[controller_ composedString:nil] string] isEqualToString:@"新"]);
    EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
    EXPECT_EQ([mock_client_ getCounter:"selectedRange"], ranges);
    EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(MozcImkInputControllerTest, FailedReplayFinishesTheMarkOnceBeforeOtherActions) {
  enum Action { kSubmit, kDirect, kEisu, kOldCandidate, kShift };
  for (bool live : {false, true}) {
    for (Action action : {kSubmit, kDirect, kEisu, kOldCandidate, kShift}) {
      SCOPED_TRACE(testing::Message() << live << "/" << action);
      InterruptRecovery(live, NSMakeRange(NSNotFound, 0), action == kOldCandidate);
      const int ranges = [mock_client_ getCounter:"selectedRange"];
      const int marks = [mock_client_ getCounter:"markedRange"];
      const bool direct = action == kDirect || action == kEisu;
      // The replacement session never receives a Submit or a stale selection.
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
      int sends = 0;
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _))
          .WillRepeatedly([&](const auto &key, const auto &context, commands::Output *output) {
            ++sends;
            EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
            if (action == kShift) {
              EXPECT_TRUE(key.modifier_keys_size() == 1 &&
                          key.modifier_keys(0) == commands::KeyEvent::SHIFT);
              EXPECT_EQ(context.input_field_type(), commands::Context::PASSWORD);
            } else {
              EXPECT_EQ(key.special_key(), commands::KeyEvent::OFF);
            }
            output->set_consumed(true);
            return true;
          });
      if (action == kSubmit) {
        [controller_ commitComposition:mock_client_];
        [controller_ commitComposition:mock_client_];
      } else if (action == kDirect) {
        EXPECT_TRUE([controller_ switchMode:commands::DIRECT client:mock_client_]);
      } else if (action == kEisu) {
        EXPECT_TRUE(SendKeyEvent(kVK_JIS_Eisu, controller_, mock_client_));
      } else if (action == kOldCandidate) {
        commands::Output stale;
        stale.mutable_result()->set_type(commands::Result::STRING);
        stale.mutable_result()->set_value("今日は");
        [controller_ outputResult:stale];
        EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
        commands::SessionCommand click;
        click.set_type(commands::SessionCommand::SELECT_CANDIDATE);
        click.set_id(1);
        [controller_ sendCommand:click];
      } else {
        const auto shift = [&](NSEventModifierFlags flags) {
          NSEvent *event = [NSEvent keyEventWithType:NSEventTypeFlagsChanged
                                            location:NSZeroPoint
                                       modifierFlags:flags
                                           timestamp:0
                                        windowNumber:0
                                             context:nil
                                          characters:@""
                         charactersIgnoringModifiers:@""
                                           isARepeat:NO
                                             keyCode:kVK_Shift];
          return [controller_ handleEvent:event client:mock_client_];
        };
        EXPECT_FALSE(shift(NSEventModifierFlagShift));
        EXPECT_EQ(sends, 0);
        EXPECT_EQ([mock_client_ getCounter:"markedRange"], marks);
        EXPECT_TRUE(shift(0));
      }
      EXPECT_EQ(sends, direct || action == kShift ? 1 : 0);
      EXPECT_EQ(controller_.mode, direct ? commands::DIRECT : commands::HIRAGANA);
      EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 1);
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうは後"]);
      EXPECT_EQ(mock_client_.documentMarkedRange.location, NSNotFound);
      EXPECT_EQ([[controller_ composedString:nil] length], 0);
      EXPECT_FALSE(mock_renderer_->CalledCommand().visible());
      EXPECT_EQ([mock_client_ getCounter:"selectedRange"], ranges);
      EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, FailedReplayDoesNotReadOrEditAfterSecureInputStarts) {
  controller_.mode = commands::HIRAGANA;
  controller_.secureEventInputStateForTest = 0;
  SetDocument(@"前後", NSMakeRange(1, 0));
  const auto visible = PreeditOutput("きょうは", 4);
  [controller_ updateComposedString:&visible.preedit()];
  const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
      .WillOnce([&](const auto &, const auto &, commands::Output *output) {
        controller_.secureEventInputStateForTest = 1;
        output->set_error_code(commands::Output::RESTORE_FAILED);
        return false;
      });
  EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
  EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 0);
  EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうは後"]);
  EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(1, 4)));
}

TEST_F(MozcImkInputControllerTest, FailedReplayKeepsTextWhenTheApplicationCannotReportItsMark) {
  controller_.mode = commands::HIRAGANA;
  controller_.secureEventInputStateForTest = 0;
  commands::Output failed;
  failed.set_error_code(commands::Output::RESTORE_FAILED);
  using Command = commands::SessionCommand;
  enum Report { kNormal, kMissingRange, kMissingText, kMissingBoth, kRangeAtCaret };
  struct Row {
    Report report;
    uint32_t cursor;
  };
  const Row rows[] = {{kNormal, 4},      {kMissingRange, 4}, {kMissingText, 4},
                      {kRangeAtCaret, 4}, {kMissingBoth, 4},  {kMissingRange, 2},
                      {kMissingBoth, 2}};
  for (const auto [report, cursor] : rows) {
    SCOPED_TRACE(report);
    SCOPED_TRACE(cursor);
    for (const auto action : {Command::NONE, Command::SELECT_CANDIDATE,
                              Command::TOGGLE_HIRAGANA_KATAKANA, Command::SUBMIT}) {
      SCOPED_TRACE(action);
      SetDocument(@"前後", NSMakeRange(1, 0));
      auto visible = PreeditOutput("きょうは", 4);
      visible.mutable_preedit()->set_cursor(cursor);
      [controller_ updateComposedString:&visible.preedit()];
      mock_client_.expectedRange = NSMakeRange(1 + cursor, 0);
      mock_client_.hideMarkedRange = report == kMissingRange || report == kMissingBoth;
      mock_client_.readsNil = report == kMissingText || report == kMissingBoth;
      // TextEdit reports the caret as the start of the marked text.
      mock_client_.markAtCaret = report == kRangeAtCaret;
      if (action == Command::NONE) {
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
            .WillOnce(DoAll(SetArgPointee<2>(failed), Return(false)));
        EXPECT_TRUE(SendKeyEvent(kVK_Return, controller_, mock_client_));
      } else {
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(action), _, NotNull()))
            .WillOnce(DoAll(SetArgPointee<2>(failed), Return(false)));
        if (action == Command::TOGGLE_HIRAGANA_KATAKANA) {
          [controller_ toggleHiraganaKatakana:mock_client_];
        } else if (action == Command::SUBMIT) {
          [controller_ commitComposition:mock_client_];
        } else {
          Command click;
          click.set_type(action);
          click.set_id(1);
          [controller_ sendCommand:click];
        }
      }
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうは後"]);
      mock_client_.hideMarkedRange = NO;
      mock_client_.readsNil = NO;
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("う", 1)), Return(true)));
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_U, controller_, mock_client_, @"u"));
      EXPECT_TRUE([mock_client_.document isEqualToString:@"前きょうはう後"]);
      EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, NSMakeRange(5, 1)));
      mock_client_.markAtCaret = NO;
      [controller_ updateComposedString:nullptr];
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

// A key at the start of a composition: Zenz says how much it reads, then the
// text is read once for Mozc and Zenz.
TEST_F(MozcImkInputControllerTest, KeyReadsTheTextOnceForMozcAndZenz) {
  controller_.mode = commands::HIRAGANA;
  controller_.useZenzContextAcquisitionForTest = true;
  controller_.secureEventInputStateForTest = 0;
  [mock_client_ setAttributedString:[[NSAttributedString alloc]
      initWithString:@"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"]];
  mock_client_.expectedRange = NSMakeRange(30, 0);
  mock_client_.answersZeroLength = YES;

  commands::Output testOutput;
  testOutput.set_zenz_preceding_text_request_length(24);
  commands::Output sendOutput;
  sendOutput.set_consumed(true);
  commands::Context testContext;
  commands::Context sendContext;
  {
    InSequence sequence;
    EXPECT_CALL(*mock_mozc_client_,
                TestSendKeyWithContext(HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
        .WillOnce(DoAll(SaveArg<1>(&testContext), SetArgPointee<2>(testOutput),
                        Return(true)));
    EXPECT_CALL(*mock_mozc_client_,
                SendKeyWithContext(HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
        .WillOnce(DoAll(SaveArg<1>(&sendContext), SetArgPointee<2>(sendOutput),
                        Return(true)));
  }

  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));
  EXPECT_FALSE(testContext.has_preceding_text());
  EXPECT_EQ(sendContext.preceding_text(), "ABCDEFGHIJKLMNOPQRST");
  EXPECT_EQ(sendContext.zenz_preceding_text(), "6789ABCDEFGHIJKLMNOPQRST");
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 1);
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:0:30"], 1);
  EXPECT_EQ([mock_client_ getCounter:"length"], 0);
}

TEST_F(MozcImkInputControllerTest, KeyWithoutZenzReadsForMozcOnly) {
  controller_.mode = commands::HIRAGANA;
  controller_.useZenzContextAcquisitionForTest = false;
  [mock_client_ setAttributedString:[[NSAttributedString alloc]
      initWithString:@"abcdefghij"]];
  mock_client_.expectedRange = NSMakeRange(5, 0);

  commands::Output sendOutput;
  sendOutput.set_consumed(true);
  commands::Context sendContext;
  EXPECT_CALL(*mock_mozc_client_, TestSendKeyWithContext(_, _, _)).Times(0);
  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&sendContext), SetArgPointee<2>(sendOutput),
                      Return(true)));

  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));
  EXPECT_EQ(sendContext.preceding_text(), "abcde");
  EXPECT_FALSE(sendContext.has_zenz_preceding_text());
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 1);
}

TEST_F(MozcImkInputControllerTest, KeyWhoseZenzRequestFailsReadsForMozcOnly) {
  controller_.mode = commands::HIRAGANA;
  controller_.useZenzContextAcquisitionForTest = true;
  [mock_client_ setAttributedString:[[NSAttributedString alloc]
      initWithString:@"abcdefghij"]];
  mock_client_.expectedRange = NSMakeRange(5, 0);

  commands::Output sendOutput;
  sendOutput.set_consumed(true);
  commands::Context sendContext;
  EXPECT_CALL(*mock_mozc_client_,
              TestSendKeyWithContext(HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(Return(false));
  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&sendContext), SetArgPointee<2>(sendOutput),
                      Return(true)));

  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));
  EXPECT_EQ(sendContext.preceding_text(), "abcde");
  EXPECT_FALSE(sendContext.has_zenz_preceding_text());
}

TEST_F(MozcImkInputControllerTest, SecureEventInputSuppressesAllSurroundingContext) {
  controller_.mode = commands::HIRAGANA;
  controller_.useZenzContextAcquisitionForTest = true;
  controller_.secureEventInputStateForTest = 1;
  [mock_client_ setAttributedString:[[NSAttributedString alloc]
      initWithString:@"secret-neighboring-application-text"]];
  mock_client_.expectedRange = NSMakeRange(10, 0);

  commands::Output sendOutput;
  sendOutput.set_consumed(true);
  commands::Context sendContext;
  EXPECT_CALL(*mock_mozc_client_, TestSendKeyWithContext(_, _, _)).Times(0);
  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&sendContext), SetArgPointee<2>(sendOutput),
                      Return(true)));

  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));
  EXPECT_EQ(sendContext.input_field_type(), commands::Context::PASSWORD);
  EXPECT_FALSE(sendContext.has_preceding_text());
  EXPECT_FALSE(sendContext.has_following_text());
  EXPECT_FALSE(sendContext.has_zenz_preceding_text());
  EXPECT_EQ([mock_client_ getCounter:"selectedRange"], 0);
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
}

TEST_F(MozcImkInputControllerTest, KeyContextStopsReadingWhenProtectionOrFocusChanges) {
  enum Point { kStart, kProbe, kCaret, kRead, kRetry, kComposingCaret, kAfterRestoreFailure };
  enum Change { kNone, kProtect, kRelease, kOtherField, kNewEdit };
  struct Row {
    Point point;
    Change change;
    int reads;
    bool short_only = false;
  };
  const Row rows[] = {
      {kStart, kNone, 1},          {kStart, kNone, 2, true},
      {kStart, kProtect, 0},      {kProbe, kProtect, 0},
      {kCaret, kProtect, 0},      {kRead, kProtect, 1},
      {kRead, kProtect, 1, true}, {kRetry, kProtect, 2, true},
      {kComposingCaret, kProtect, 0},
      {kAfterRestoreFailure, kProtect, 1},
      {kAfterRestoreFailure, kRelease, 0},
      {kProbe, kOtherField, 0},   {kCaret, kOtherField, 0},
      {kRead, kOtherField, 1},    {kRead, kOtherField, 1, true},
      {kComposingCaret, kOtherField, 0},
      {kAfterRestoreFailure, kOtherField, 1},
      {kRead, kNewEdit, 1},
  };
  // The last 20 UTF-16 units begin inside the surrogate pair. The longer
  // context includes it, even when the application only returns 100 units.
  NSString *text = [NSString stringWithFormat:@"%@😀%@",
      [@"A" stringByPaddingToLength:279 withString:@"A" startingAtIndex:0],
      [@"B" stringByPaddingToLength:19 withString:@"B" startingAtIndex:0]];
  for (bool live : {false, true}) {
    for (const Row &row : rows) {
      SCOPED_TRACE(testing::Message() << live << "/" << row.point << "/" << row.change
                                      << "/" << row.short_only);
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      controller_.useZenzContextAcquisitionForTest = true;
      controller_.secureEventInputStateForTest = row.change == kRelease;
      SetDocument(text, NSMakeRange(text.length, 0));
      mock_client_.readLimit = row.short_only ? 100 : 0;
      const bool reconnect = row.point == kAfterRestoreFailure;
      if (row.point == kComposingCaret || reconnect) {
        const auto mark = PreeditOutput("仮", 1);
        [controller_ updateComposedString:&mark.preedit()];
      }
      const int ranges = [mock_client_ getCounter:"selectedRange"];
      const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
      __block bool changed = false;
      auto interrupt = ^{
        mock_client_.onSelectionRead = nil;
        mock_client_.onTextRead = nil;
        mock_client_.afterInsert = nil;
        changed = true;
        if (row.change == kProtect || row.change == kRelease) {
          controller_.secureEventInputStateForTest = row.change == kProtect;
        } else if (row.change == kOtherField) {
          controller_.imkClientForTest = [[MockClient alloc] init];
          [controller_ activateServer:controller_.imkClientForTest];
        } else {
          const auto newer = PreeditOutput("新", 1);
          [controller_ processOutput:&newer client:mock_client_];
        }
      };
      if (row.point == kStart && row.change == kProtect) interrupt();
      if (reconnect) mock_client_.afterInsert = interrupt;
      if (row.point == kCaret || row.point == kComposingCaret) {
        mock_client_.onSelectionRead = interrupt;
      }
      if (row.point == kRead || row.point == kRetry) {
        mock_client_.onTextRead = ^{
          const int count = [mock_client_ getCounter:"attributedSubstringFromRange:"] - reads;
          if (row.point == kRead || count == 2) interrupt();
        };
      }
      int sends = 0;
      commands::Context sent;
      // Count even unexpected sends without printing the context on failure.
      EXPECT_CALL(*mock_mozc_client_, TestSendKeyWithContext(_, _, _))
          .WillRepeatedly([&](const auto &, const auto &, commands::Output *output) {
            if (row.point == kProbe) interrupt();
            output->set_zenz_preceding_text_request_length(128);
            return true;
          });
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _))
          .WillRepeatedly([&](const auto &, const auto &context, commands::Output *output) {
            ++sends;
            if (reconnect && sends == 1) {
              if (row.change == kRelease) {
                EXPECT_EQ(context.input_field_type(), commands::Context::PASSWORD);
              }
              output->set_error_code(commands::Output::RESTORE_FAILED);
              return false;
            }
            sent = context;
            output->set_consumed(true);
            return true;
          });
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_A, controller_, mock_client_, @"a"));
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
      EXPECT_EQ(changed, row.change != kNone);
      EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"] - reads, row.reads);
      if (row.point == kProbe || (row.point == kStart && row.change == kProtect)) {
        EXPECT_EQ([mock_client_ getCounter:"selectedRange"], ranges);
      }
      if (row.change == kOtherField || row.change == kNewEdit) {
        EXPECT_EQ(sends, reconnect ? 1 : 0);
        if (row.change == kNewEdit) EXPECT_EQ([[controller_ composedString:nil] length], 1);
        SetUpController();
      } else {
        EXPECT_EQ(sends, reconnect ? 2 : 1);
        if (row.change == kProtect || row.change == kRelease) {
          EXPECT_EQ(sent.input_field_type(), commands::Context::PASSWORD);
          EXPECT_FALSE(sent.has_preceding_text() || sent.has_following_text() ||
                       sent.has_zenz_preceding_text());
        } else {
          EXPECT_EQ(sent.input_field_type(), commands::Context::NORMAL);
          EXPECT_TRUE(sent.preceding_text() == std::string(19, 'B'));
          EXPECT_TRUE(sent.zenz_preceding_text() ==
                      std::string(row.short_only ? 79 : 108, 'A') + "😀" + std::string(19, 'B'));
        }
      }
    }
  }
}

TEST_F(MozcImkInputControllerTest, KeyContextKeepsTheReplyWhenProtectionChangesDuringSend) {
  controller_.mode = commands::HIRAGANA;
  for (bool live : {false, true}) {
    for (bool secure : {false, true}) {
      for (bool consumed : {false, true}) {
        SCOPED_TRACE(testing::Message() << live << "/" << secure << "/" << consumed);
        controller_.useLiveConversionForTest = live;
        controller_.secureEventInputStateForTest = secure;
        SetDocument(@"前後", NSMakeRange(1, 0));
        int sends = 0;
        int reads = -1;
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _))
            .WillRepeatedly([&](const auto &, const auto &context, commands::Output *output) {
              ++sends;
              EXPECT_EQ(context.input_field_type(), secure ? commands::Context::PASSWORD
                                                            : commands::Context::NORMAL);
              if (secure) {
                EXPECT_FALSE(context.has_preceding_text() || context.has_zenz_preceding_text());
              }
              reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
              controller_.secureEventInputStateForTest = !secure;
              output->set_consumed(consumed);
              if (consumed) {
                output->mutable_result()->set_type(commands::Result::STRING);
                output->mutable_result()->set_value("あ");
              }
              return true;
            });
        const BOOL handled = consumed ? SendKeyEvent(kVK_ANSI_A, controller_, mock_client_, @"a")
                                      : SendKeyEvent(kVK_LeftArrow, controller_, mock_client_);
        EXPECT_EQ(handled, consumed);
        EXPECT_EQ(sends, 1);
        if (!secure) {
          EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
        }
        EXPECT_TRUE([mock_client_.document isEqualToString:(consumed ? @"前あ後" : @"前後")]);
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
      }
    }
  }
}

TEST_F(MozcImkInputControllerTest, ReconvertStopsWhenTheCaretMovesInTheSameField) {
  for (bool live : {false, true}) {
    controller_.useLiveConversionForTest = live;
    for (int move_during : {1, 2}) {
      SCOPED_TRACE(move_during);
      SetDocument(@"前の文あ", NSMakeRange(3, 1));
      __block int reads = 0;
      mock_client_.onTextRead = ^{
        // Move while reading either the selected word or the preceding text.
        if (++reads == move_during) mock_client_.expectedRange = NSMakeRange(1, 0);
      };
      int sends = 0;
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _))
          .WillRepeatedly([&](const auto &, const auto &, auto *) {
            ++sends;
            return false;
          });
      ReconvertSelection();
      EXPECT_GE(reads, move_during);
      EXPECT_EQ(sends, 0);
      mock_client_.onTextRead = nil;
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(MozcImkInputControllerTest, ReconvertStopsWhenItsSurroundingReadIsInterrupted) {
  for (bool live : {false, true}) {
    for (bool at_caret : {false, true}) {
      for (bool switch_field : {false, true}) {
        SCOPED_TRACE(testing::Message() << live << "/" << at_caret << "/" << switch_field);
        controller_.useLiveConversionForTest = live;
        controller_.secureEventInputStateForTest = 0;
        SetDocument(@"前の文あ", NSMakeRange(3, 1));
        const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
        __block int queries = 0;
        auto change = ^{
          // The first query belongs to the selection, the second to its context.
          if (++queries != 2) return;
          if (switch_field) {
            controller_.imkClientForTest = [[MockClient alloc] init];
            [controller_ activateServer:controller_.imkClientForTest];
          } else {
            controller_.secureEventInputStateForTest = 1;
          }
        };
        if (at_caret) {
          mock_client_.onSelectionRead = change;
        } else {
          mock_client_.onTextRead = change;
        }
        int sends = 0;
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _))
            .WillRepeatedly([&](const auto &, const auto &, auto *) {
              ++sends;
              return false;
            });
        if (switch_field) {
          EXPECT_CALL(*mock_mozc_client_,
                      SendCommandWithContext(Type(commands::SessionCommand::RESET_CONTEXT), _, _))
              .WillOnce(Return(true));
        }
        ReconvertSelection();
        EXPECT_EQ(queries, 2);
        EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"] - reads,
                  at_caret ? 1 : 2);
        EXPECT_EQ(sends, 0);
        mock_client_.onSelectionRead = nil;
        mock_client_.onTextRead = nil;
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
        if (switch_field) SetUpController();
      }
    }
  }
}

// Key x what the converter does with it -> Context::revision sent next. A key
// that goes to the application changes it: what Titiq committed before may no
// longer be right before the cursor.
TEST_F(MozcImkInputControllerTest, KeysThatGoToTheApplicationChangeTheRevision) {
  controller_.mode = commands::HIRAGANA;
  controller_.useZenzContextAcquisitionForTest = false;
  [mock_client_ setAttributedString:[[NSAttributedString alloc] initWithString:@"abc"]];
  mock_client_.expectedRange = NSMakeRange(NSNotFound, NSNotFound);

  struct Row {
    const char *name;
    bool sent;      // the converter answered
    bool consumed;  // the converter used the key
    bool changes;
  };
  const Row rows[] = {
      {"used by Titiq", true, true, false},
      {"goes to the application", true, false, true},
      {"the converter did not answer", false, false, true},
  };
  for (const Row &row : rows) {
    SCOPED_TRACE(row.name);
    const int32_t before = controller_.contextRevision;
    commands::Output output;
    output.set_consumed(row.consumed);
    commands::Context sent;
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SaveArg<1>(&sent), SetArgPointee<2>(output), Return(row.sent)));
    SendKeyEvent(kVK_LeftArrow, controller_, mock_client_);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
    EXPECT_EQ(sent.revision(), before);
    EXPECT_EQ(controller_.contextRevision != before, row.changes);
  }
}

// A click goes to the application and may move the cursor.
TEST_F(MozcImkInputControllerTest, ClickChangesTheRevision) {
  CommitForUndo(@"日本");
  EXPECT_NE([controller_ recognizedEvents:nil] & NSEventMaskLeftMouseDown, 0u);
  const int32_t before = controller_.contextRevision;
  EXPECT_FALSE([controller_ handleEvent:LeftClick() client:mock_client_]);
  EXPECT_NE(controller_.contextRevision, before);
  // Even identical text and position may now belong to a different field.
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  [controller_ invokeUndo:mock_client_];
}

// A click while composing goes to the application as it is: the composition
// stays, and the converter is not asked anything.
TEST_F(MozcImkInputControllerTest, ClickWhileComposingLeavesTheComposition) {
  commands::Preedit preedit;
  commands::Preedit::Segment *segment = preedit.add_segment();
  segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
  segment->set_value("\xE3\x81\x82");
  segment->set_value_length(1);
  [controller_ updateComposedString:&preedit];
  NSAttributedString *before = [[controller_ composedString:nil] copy];
  EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  EXPECT_FALSE([controller_ handleEvent:LeftClick() client:mock_client_]);
  EXPECT_TRUE([before isEqualToAttributedString:[controller_ composedString:nil]]);
}

// Right after a commit, the cursor at the start of another field is believed:
// nothing is before it there, not what was committed in the first field.
TEST_F(MozcImkInputControllerTest, PositionZeroAfterACommitIsNothingBefore) {
  [controller_ commitText:"\xE6\x97\xA5\xE6\x9C\xAC" client:mock_client_];
  MockClient *client = [[MockClient alloc] init];
  [client setAttributedString:[[NSAttributedString alloc] initWithString:@""]];
  client.expectedRange = NSMakeRange(0, 0);
  controller_.imkClientForTest = client;
  [controller_ activateServer:client];
  commands::Context context;
  EXPECT_TRUE([controller_ fillPrecedingContext:&context client:(id)client zenzLength:24]);
  ASSERT_TRUE(context.has_preceding_text());
  EXPECT_EQ(context.preceding_text(), "");
  ASSERT_TRUE(context.has_zenz_preceding_text());
  EXPECT_EQ(context.zenz_preceding_text(), "");
}

// The client asks again right before it sends (#478).
TEST_F(MozcImkInputControllerTest, ClientSeesTheProtectionOfTheMoment) {
  ASSERT_TRUE(mock_mozc_client_->protection_probe);
  for (const bool secure : {false, true, false}) {
    controller_.secureEventInputStateForTest = secure;
    EXPECT_EQ(mock_mozc_client_->protection_probe(), secure);
  }
}

// The application calls commitComposition: when the user clicks elsewhere or
// the focus moves, composing or not: the cursor may leave the committed text.
TEST_F(MozcImkInputControllerTest, CommitCompositionChangesTheRevision) {
  struct Row {
    const char *name;
    bool composing;
    bool changes;
  };
  const Row rows[] = {
      {"composing", true, true},
      {"nothing composed", false, true},
  };
  for (const Row &row : rows) {
    SCOPED_TRACE(row.name);
    if (row.composing) {
      commands::Preedit preedit;
      commands::Preedit::Segment *segment = preedit.add_segment();
      segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
      segment->set_value("\xE3\x81\x82");
      segment->set_value_length(1);
      [controller_ updateComposedString:&preedit];
      commands::Output output;
      output.mutable_result()->set_type(commands::Result::STRING);
      output.mutable_result()->set_value("\xE3\x81\x82");
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(output), Return(true)));
    } else {
      [controller_ updateComposedString:nullptr];
    }
    const int32_t before = controller_.contextRevision;
    [controller_ commitComposition:mock_client_];
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
    EXPECT_EQ(controller_.contextRevision != before, row.changes);
  }
}

class InputComparisonTest : public MozcImkInputControllerTest {
 protected:
  using Command = commands::SessionCommand;
  static constexpr const char *kMarks = "setMarkedText:selectionRange:replacementRange:";
  static constexpr const char *kInserts = "insertText:replacementRange:";

  void Start(bool live, NSString *text = @"前後", NSRange selection = NSMakeRange(1, 0)) {
    mock_client_ = [[MockClient alloc] init];
    SetUpController();
    controller_.mode = commands::HIRAGANA;
    controller_.useLiveConversionForTest = live;
    SetDocument(text, selection);
  }

  void ExpectDocument(NSString *text, NSRange mark, NSRange selection) {
    EXPECT_STREQ(mock_client_.document.UTF8String, text.UTF8String);
    EXPECT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, mark));
    EXPECT_TRUE(NSEqualRanges(mock_client_.expectedRange, selection));
  }

  static commands::Output Commit(const char *text) {
    commands::Output output;
    output.set_consumed(true);
    output.mutable_result()->set_type(commands::Result::STRING);
    output.mutable_result()->set_value(text);
    return output;
  }

  void SendCharacter(commands::Output output) {
    output.set_live_conversion(controller_.useLiveConversionForTest);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(output), Return(true)));
    EXPECT_TRUE(SendOrDelegate(kVK_ANSI_A, @"a"));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }

  void UndoI(bool accepted, bool move = false) {
    auto undo = UndoOutput(-1, 1);
    *undo.mutable_preedit() = PreeditOutput("い", 1).preedit();
    undo.set_live_conversion(controller_.useLiveConversionForTest);
    if (accepted) {
      ExpectSuccessfulUndo(undo);
    } else {
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(Command::PREPARE_UNDO), _, NotNull()))
          .Times(mock_client_.claimsReplacementSupport && !mock_client_.answersZeroLength
                     ? testing::Exactly(1) : testing::AtMost(1))
          .WillRepeatedly([this, undo, move](const auto &request, const auto &, commands::Output *output) {
            ExpectUndoRequest(request);
            if (move) mock_client_.expectedRange = NSMakeRange(4, 0);
            *output = undo;
            return true;
          });
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::UNDO), _, _)).Times(0);
    }
    [controller_ invokeUndo:mock_client_];
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }

  void ConfirmReading(commands::Output output) {
    output.set_live_conversion(controller_.useLiveConversionForTest);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(output), Return(true)));
    EXPECT_TRUE(SendOrDelegate(kVK_Return, @"\n"));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }

  void Split(bool live, void (^afterPrefix)(void), int expectedInserts = 1) {
    Start(live);
    SendCharacter(PreeditOutput("この箸", 3));
    ExpectDocument(@"前この箸後", NSMakeRange(1, 3), NSMakeRange(4, 0));
    mock_client_.afterInsert = ^{
      mock_client_.afterInsert = nil;
      ExpectDocument(@"前この後", NSMakeRange(NSNotFound, 0), NSMakeRange(3, 0));
      afterPrefix();
    };
    auto split = PreeditOutput("箸", 1);
    *split.mutable_result() = Commit("この").result();
    *split.mutable_candidate_window() = FocusedCandidate("箸").candidate_window();
    SendCharacter(split);
    EXPECT_EQ(mock_client_.afterInsert, nil);
    EXPECT_EQ([mock_client_ getCounter:kInserts], expectedInserts);
  }

  bool SendOptionAOrDelegate() {
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                      location:NSZeroPoint
                                 modifierFlags:NSEventModifierFlagOption
                                     timestamp:NSProcessInfo.processInfo.systemUptime
                                  windowNumber:0
                                       context:nil
                                    characters:@"å"
                   charactersIgnoringModifiers:@"a"
                                     isARepeat:NO
                                       keyCode:kVK_ANSI_A];
    if ([controller_ handleEvent:event client:mock_client_]) return true;
    [mock_client_ replaceText:event.characters range:NSMakeRange(NSNotFound, 0) marked:NO];
    return false;
  }

  bool SendOrDelegate(unsigned short code, NSString *text) {
    const bool handled = SendKeyEvent(code, controller_, mock_client_, text);
    if (!handled) {
      NSString *replacement = code == kVK_Delete || code == kVK_ForwardDelete ? @"" : text;
      [mock_client_ replaceText:replacement range:NSMakeRange(NSNotFound, 0) marked:NO];
    }
    return handled;
  }
};

TEST(SplitMarkTest, ImmediatePermissionDependsOnOriginalCapabilities) {
  const NSRange none = NSMakeRange(NSNotFound, 0);
  const NSRange hidden = NSMakeRange(NSNotFound, NSNotFound);
  const NSRange caret = NSMakeRange(4, 0);
  const NSRange old = NSMakeRange(1, 3);
  for (BOOL canSelect : {YES, NO}) {
    for (BOOL canRead : {YES, NO}) {
      const TitiqSplitAccess normal{NO, canSelect, canRead};
      const TitiqSplitAccess secure{YES, canSelect, canRead};
      EXPECT_EQ(TitiqSplitPathForWrite(normal, NO),
                !canSelect ? TitiqSplitPathImplicit
                           : canRead ? TitiqSplitPathLocated : TitiqSplitPathCaret);
      EXPECT_EQ(TitiqSplitPathForWrite(secure, YES), TitiqSplitPathImplicit);
      EXPECT_EQ(TitiqSplitPathForWrite(normal, YES), TitiqSplitPathBlocked);
      EXPECT_EQ(TitiqSplitPathForWrite(secure, NO), TitiqSplitPathBlocked);
    }
  }
  for (BOOL canRead : {YES, NO}) {
    EXPECT_TRUE(TitiqSplitCanLocateMark(old, old, canRead));
    EXPECT_FALSE(TitiqSplitCanLocateMark(old, NSMakeRange(1, 2), canRead));
    EXPECT_FALSE(TitiqSplitCanLocateMark(old, NSMakeRange(2, 3), canRead));
    EXPECT_EQ(TitiqSplitCanLocateMark(old, NSMakeRange(4, 3), canRead), canRead);
  }
  for (NSRange ended : {none, hidden, caret}) {
    EXPECT_TRUE(TitiqSplitAllowsImmediate(TitiqSplitPathImplicit, ended, none, none));
    EXPECT_TRUE(TitiqSplitAllowsImmediate(TitiqSplitPathCaret, ended, caret, caret));
    EXPECT_FALSE(TitiqSplitAllowsImmediate(TitiqSplitPathLocated, ended, caret, caret));
    EXPECT_FALSE(TitiqSplitAllowsImmediate(TitiqSplitPathBlocked, ended, caret, caret));
  }
  for (TitiqSplitPath path : {TitiqSplitPathImplicit, TitiqSplitPathCaret}) {
    EXPECT_FALSE(TitiqSplitAllowsImmediate(path, old, caret, caret));
    EXPECT_FALSE(TitiqSplitAllowsImmediate(path, NSMakeRange(NSNotFound, 1), caret, caret));
  }
  for (NSRange invalid : {none, hidden, NSMakeRange(4, 1), NSMakeRange(5, 0)}) {
    EXPECT_FALSE(TitiqSplitAllowsImmediate(TitiqSplitPathCaret, none, caret, invalid));
  }
  EXPECT_FALSE(TitiqSplitAllowsImmediate(TitiqSplitPathCaret, none, none, none));
  EXPECT_FALSE(TitiqSplitAllowsImmediate(TitiqSplitPathCaret, none, old, old));
}

// #218: a protection change blocks the second write. It cannot authorize
// replacing a narrower part of the original conversion with the first part.
TEST_F(InputComparisonTest, ShorterMarkWhileSplitChangesProtection) {
  for (bool live : {false, true}) {
    for (bool starts : {false, true}) {
      for (bool fresh : {false, true}) {
        SCOPED_TRACE(testing::Message() << live << "/" << starts << "/" << fresh);
        Start(live);
        controller_.secureEventInputStateForTest = 0;
        SendCharacter(fresh ? PreeditOutput("今日は", 3) : PreeditOutput("今日は雨", 4));
        NSString *original = fresh ? @"前今日は後" : @"前今日は雨後";
        ExpectDocument(original, NSMakeRange(1, fresh ? 3 : 4), NSMakeRange(fresh ? 4 : 5, 0));
        controller_.secureEventInputStateForTest = !starts;
        int selections = 0;
        int reads = 0;
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
            .WillOnce(Return(true));
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
            .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
              selections = [mock_client_ getCounter:"selectedRange"];
              reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
              mock_client_.documentMarkedRange = NSMakeRange(1, 2);
              mock_client_.expectedRange = NSMakeRange(3, 0);
              controller_.secureEventInputStateForTest = starts;
              *reply = PreeditOutput(fresh ? "い" : "雨", 1);
              *reply->mutable_result() = Commit("今日は").result();
              reply->set_live_conversion(live);
              reply->set_replay_key_after_commit(fresh);
              return true;
            });
        EXPECT_TRUE(SendOrDelegate(kVK_ANSI_I, @"i"));
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
        ExpectDocument(original, NSMakeRange(1, 2), NSMakeRange(3, 0));
        EXPECT_EQ([mock_client_ getCounter:kInserts], 0);
        EXPECT_EQ([mock_client_ getCounter:kMarks], 1);
        if (starts) {
          EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selections);
          EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
        }
      }
    }
  }
}

TEST_F(InputComparisonTest, SplitCommitRespectsOriginalFieldCapabilities) {
  enum Field { kReadable, kOffice, kSecure, kEvernote };
  enum Change { kStable, kHiddenMark, kProtectionChanged, kOldMark, kMoved, kSelected,
                kLostSelection, kLostText, kMarkException, kNotifiedMove, kProtectionDuringMark,
                kProtectionBeforeSend, kProtectionDuringSend, kEndReport };
  for (bool live : {false, true}) {
    for (bool fresh : {false, true}) {
      for (Field field : {kReadable, kOffice, kSecure, kEvernote}) {
        const bool implicit = field == kOffice || field == kSecure;
        for (Change change : {kStable, kHiddenMark, kProtectionChanged, kOldMark,
                              kMoved, kSelected, kLostSelection, kLostText, kMarkException,
                              kNotifiedMove, kProtectionDuringMark, kProtectionBeforeSend, kProtectionDuringSend, kEndReport}) {
          if (implicit && (change == kMoved || change == kSelected || change == kLostSelection)) {
            continue;  // No observable selection. See SplitCommitCannotDisableTheNextFreshKey.
          }
          if (field != kReadable && change == kLostText) continue;
          if (implicit && change == kEndReport) continue;
          SCOPED_TRACE(testing::Message() << live << "/" << fresh << "/" << field << "/" << change);
          mock_client_ = [[MockClient alloc] init];
          if (field == kOffice) mock_client_.bundleIdentifier = @"com.microsoft.Word";
          if (field == kEvernote) mock_client_.bundleIdentifier = @"com.evernote.Evernote";
          SetUpController();
          controller_.mode = commands::HIRAGANA;
          controller_.useLiveConversionForTest = live;
          controller_.secureEventInputStateForTest = field == kSecure;
          SetDocument(@"前後", NSMakeRange(1, 0));
          const int selections = [mock_client_ getCounter:"selectedRange"];
          const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
          SendCharacter(fresh ? PreeditOutput("今日は", 3) : PreeditOutput("今日は雨", 4));
          const NSRange old = NSMakeRange(1, fresh ? 3 : 4);
          ASSERT_TRUE(NSEqualRanges(mock_client_.documentMarkedRange, old));
          const NSRange caret = NSMakeRange(4, 0);
          const NSRange after = change == kMoved || change == kNotifiedMove ? NSMakeRange(5, 0)
                              : change == kSelected ? NSMakeRange(4, 1) : caret;
          if (change == kProtectionBeforeSend) {
            mock_client_.onMarkedRange = ^{
              mock_client_.onMarkedRange = nil;
              controller_.secureEventInputStateForTest = field != kSecure;
            };
          }
          mock_client_.refuseInsert = change == kOldMark;
          mock_client_.reportMarkAtEnd = change == kEndReport;
          mock_client_.afterInsert = ^{
            mock_client_.afterInsert = nil;
            mock_client_.reportMarkAtEnd = NO;
            mock_client_.expectedRange = after;
            mock_client_.hideMarkedRange = change == kHiddenMark;
            mock_client_.hideSelection = change == kLostSelection;
            mock_client_.readsNil = change == kLostText;
            if (change == kProtectionChanged) {
              controller_.secureEventInputStateForTest = field != kSecure;
            } else if (change == kMarkException) {
              mock_client_.onMarkedRange = ^{
                [NSException raise:NSRangeException format:@"mark unavailable"];
              };
            } else if (change == kProtectionDuringMark) {
              mock_client_.onMarkedRange = ^{
                mock_client_.onMarkedRange = nil;
                controller_.secureEventInputStateForTest = field != kSecure;
              };
            } else if (change == kNotifiedMove) {
              EXPECT_FALSE([controller_ handleEvent:LeftClick() client:mock_client_]);
            }
          };
          mock_client_.afterMark = ^{ mock_client_.hideMarkedRange = NO; };
          auto split = PreeditOutput(fresh ? "い" : "雨", 1);
          *split.mutable_result() = Commit("今日は").result();
          split.set_live_conversion(live);
          split.set_replay_key_after_commit(fresh);
          int beforeSelection = 0;
          int beforeText = 0;
          EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
              .WillOnce([&](const auto &, const auto &context, commands::Output *reply) {
                if (change == kProtectionBeforeSend || change == kProtectionDuringSend) {
                  EXPECT_EQ(context.input_field_type() == commands::Context::PASSWORD,
                            change == kProtectionBeforeSend || field == kSecure);
                  beforeSelection = [mock_client_ getCounter:"selectedRange"];
                  beforeText = [mock_client_ getCounter:"attributedSubstringFromRange:"];
                  if (change == kProtectionDuringSend) {
                    controller_.secureEventInputStateForTest = field != kSecure;
                  }
                }
                *reply = split;
                return true;
              });
          if (fresh) {
            EXPECT_TRUE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
          } else {
            NSEvent *ctrlN = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                               location:NSZeroPoint
                                          modifierFlags:NSEventModifierFlagControl
                                              timestamp:NSProcessInfo.processInfo.systemUptime
                                           windowNumber:0
                                                context:nil
                                             characters:@"\x0e"
                            charactersIgnoringModifiers:@"n"
                                              isARepeat:NO
                                                keyCode:kVK_ANSI_N];
            EXPECT_TRUE([controller_ handleEvent:ctrlN client:mock_client_]);
          }
          Mock::VerifyAndClearExpectations(mock_mozc_client_);
          const bool changedAtRequest =
              change == kProtectionBeforeSend || change == kProtectionDuringSend;
          // A held clause never reaches the prefix insert or its side effects.
          const bool held = implicit && !fresh && !changedAtRequest;
          EXPECT_EQ([mock_client_ getCounter:kInserts], held ? 0 : 1);
          if (held) {
            EXPECT_NE(mock_client_.afterInsert, nil);
            mock_client_.afterInsert = nil;
            mock_client_.refuseInsert = NO;
          }
          if (held || change == kStable || change == kHiddenMark ||
              (change == kEndReport && field == kReadable)) {
            NSString *final = fresh ? @"前今日はい後" : @"前今日は雨後";
            ExpectDocument(final, held ? old : NSMakeRange(4, 1), NSMakeRange(5, 0));
            EXPECT_EQ([mock_client_ getCounter:kMarks], 2);
            EXPECT_TRUE(NSEqualRanges(mock_client_.lastMarkedReplacementRange,
                                      implicit ? NSMakeRange(NSNotFound, 0) : caret));
            EXPECT_STREQ([controller_ originalString:nil].string.UTF8String, fresh ? "i" : "");
            EXPECT_CALL(*mock_mozc_client_,
                        SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
                .WillOnce(DoAll(SetArgPointee<2>(Commit(fresh ? "い" : "雨")), Return(true)));
            EXPECT_TRUE(SendOrDelegate(kVK_Return, @"\n"));
            Mock::VerifyAndClearExpectations(mock_mozc_client_);
            ExpectDocument(final, NSMakeRange(NSNotFound, 0), NSMakeRange(5, 0));
            EXPECT_EQ([mock_client_ getCounter:kInserts], held ? 1 : 2);
          } else {
            const bool refused = change == kOldMark;
            ExpectDocument(refused && !fresh ? @"前今日は雨後" : @"前今日は後",
                           refused ? old : NSMakeRange(NSNotFound, 0), after);
            EXPECT_EQ([mock_client_ getCounter:kMarks], 1);
          }
          if (changedAtRequest) {
            EXPECT_EQ([mock_client_ getCounter:"selectedRange"], beforeSelection);
            EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], beforeText);
            controller_.secureEventInputStateForTest = field == kSecure;
          }
          if (changedAtRequest || (!held && field == kOffice && change == kNotifiedMove)) {
            EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
                .WillOnce(Return(true));
            EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
            EXPECT_FALSE(SendOrDelegate(kVK_Return, @"\n"));
            Mock::VerifyAndClearExpectations(mock_mozc_client_);
            ExpectDocument(change == kNotifiedMove ? @"前今日は後\n" : @"前今日は\n後",
                           NSMakeRange(NSNotFound, 0), NSMakeRange(after.location + 1, 0));
            EXPECT_EQ([mock_client_ getCounter:kInserts], 1);
            EXPECT_EQ([mock_client_ getCounter:kMarks], 1);
          }
          if (implicit) EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selections);
          if (field != kReadable) {
            EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
          }
        }
      }
    }
  }
}

TEST_F(InputComparisonTest, RejectedPrefixProtectsTheWord) {
  for (bool live : {false, true}) {
    for (bool office : {false, true}) {
      for (bool enter : {false, true}) {
        SCOPED_TRACE(testing::Message() << live << "/" << office << "/" << enter);
        mock_client_ = [[MockClient alloc] init];
        if (office) mock_client_.bundleIdentifier = @"com.microsoft.Word";
        SetUpController();
        controller_.mode = commands::HIRAGANA;
        controller_.useLiveConversionForTest = live;
        SetDocument(@"前後", NSMakeRange(1, 0));
        SendCharacter(PreeditOutput("今日は", 3));
        auto split = PreeditOutput("い", 1);
        *split.mutable_result() = Commit("今日は").result();
        split.set_live_conversion(live);
        split.set_replay_key_after_commit(true);
        mock_client_.refuseInsert = YES;
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
            .WillOnce(DoAll(SetArgPointee<2>(split), Return(true)));
        EXPECT_TRUE(SendOrDelegate(kVK_ANSI_I, @"i"));
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
        mock_client_.refuseInsert = NO;
        EXPECT_EQ([mock_client_ getCounter:kInserts], 1);
        ExpectDocument(@"前今日は後", NSMakeRange(1, 3), NSMakeRange(4, 0));
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
            .Times(testing::AtMost(1)).WillRepeatedly(Return(true));
        mock_client_.hideMarkedRange = enter;
        EXPECT_TRUE(enter ? SendOrDelegate(kVK_Return, @"\n") : SendOrDelegate(kVK_ANSI_U, @"u"));
        mock_client_.hideMarkedRange = YES;
        EXPECT_TRUE(SendOrDelegate(kVK_Return, @"\n"));
        mock_client_.hideMarkedRange = NO;
        ExpectDocument(@"前今日は後", NSMakeRange(1, 3), NSMakeRange(4, 0));
        mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
        EXPECT_FALSE(SendOrDelegate(kVK_Return, @"\n"));
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
        ExpectDocument(@"前今日は\n後", NSMakeRange(NSNotFound, 0), NSMakeRange(5, 0));
      }
    }
  }
}

TEST_F(InputComparisonTest, ReentrantKeyCannotDisplaceTheHeldClauseOrItsRetry) {
  const auto check = [&](bool live, bool secure, bool updating, bool before,
                         unsigned short code, NSString *text, bool option = false) {
    SCOPED_TRACE(testing::Message() << live << "/" << secure << "/" << updating << "/"
                                    << before << "/" << code << "/" << option);
    mock_client_ = [[MockClient alloc] init];
    if (!secure) mock_client_.bundleIdentifier = @"com.microsoft.Word";
    SetUpController();
    controller_.mode = commands::HIRAGANA;
    controller_.useLiveConversionForTest = live;
    controller_.secureEventInputStateForTest = secure;
    SetDocument(@"前後", NSMakeRange(1, 0));
    const int selections = [mock_client_ getCounter:"selectedRange"];
    const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
    SendCharacter(PreeditOutput("この箸", 3));
    auto split = PreeditOutput("箸", 1);
    *split.mutable_result() = Commit("この").result();
    if (updating) SendCharacter(split);
    auto response = updating ? PreeditOutput("橋", 1) : split;
    response.set_live_conversion(live);

    // The nested key must neither reach the application nor reset the session.
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
        .Times(0);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
    void (^interrupt)(void) = ^{
      mock_client_.beforeMark = nil;
      mock_client_.afterMark = nil;
      EXPECT_TRUE(option ? SendOptionAOrDelegate() : SendOrDelegate(code, text));
      ExpectDocument(updating && !before ? @"前この橋後" : @"前この箸後",
                     NSMakeRange(1, 3), NSMakeRange(4, 0));
    };
    if (before) {
      mock_client_.beforeMark = interrupt;
    } else {
      mock_client_.afterMark = interrupt;
    }
    [controller_ processOutput:&response client:mock_client_];
    ASSERT_EQ(mock_client_.beforeMark, nil);
    ASSERT_EQ(mock_client_.afterMark, nil);
    ExpectDocument(updating ? @"前この橋後" : @"前この箸後", NSMakeRange(1, 3), NSMakeRange(4, 0));
    EXPECT_EQ([mock_client_ getCounter:kInserts], 0);

    // Retry a character, then commit just the editable suffix. Both operations
    // still need the prefix even when the interrupted write looked successful.
    auto next = PreeditOutput(updating ? "橋あ" : "箸あ", 2);
    next.set_live_conversion(live);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(next), Return(true)));
    EXPECT_TRUE(SendOrDelegate(kVK_ANSI_A, @"a"));
    NSString *expected = updating ? @"前この橋あ後" : @"前この箸あ後";
    ExpectDocument(expected, NSMakeRange(1, 4), NSMakeRange(5, 0));
    EXPECT_EQ([mock_client_ getCounter:kInserts], 0);
    EXPECT_CALL(*mock_mozc_client_,
                SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(Commit(updating ? "橋あ" : "箸あ")), Return(true)));
    EXPECT_TRUE(SendOrDelegate(kVK_Return, @"\n"));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
    ExpectDocument(expected, NSMakeRange(NSNotFound, 0), NSMakeRange(5, 0));
    EXPECT_EQ([mock_client_ getCounter:kInserts], 1);
    EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selections);
    EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
  };
  for (bool live : {false, true}) {
    for (bool secure : {false, true}) {
      for (bool updating : {false, true}) {
        for (bool before : {false, true}) {
          check(live, secure, updating, before, kVK_ANSI_A, @"a");
          check(live, secure, updating, before, kVK_ANSI_A, @"å", true);
          check(live, secure, updating, before, kVK_Space, @" ");
          check(live, secure, updating, before, kVK_Return, @"\r");
          check(live, secure, updating, before, kVK_Delete, @"");
          check(live, secure, updating, before, kVK_Delete, @"\x7f");
          check(live, secure, updating, before, kVK_ForwardDelete, @"");
        }
      }
    }
  }
}

TEST_F(InputComparisonTest, EscapeCancelsOnlyTheRemainingClauseWithoutSelectionAccess) {
  for (bool live : {false, true}) {
    for (bool secure : {false, true}) {
      SCOPED_TRACE(testing::Message() << live << "/" << secure);
      mock_client_ = [[MockClient alloc] init];
      if (!secure) mock_client_.bundleIdentifier = @"com.microsoft.Word";
      SetUpController();
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      controller_.secureEventInputStateForTest = secure;
      SetDocument(@"前後", NSMakeRange(1, 0));
      const int selections = [mock_client_ getCounter:"selectedRange"];
      const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
      SendCharacter(PreeditOutput("この箸", 3));
      auto split = PreeditOutput("箸", 1);
      *split.mutable_result() = Commit("この").result();
      SendCharacter(split);
      ExpectDocument(@"前この箸後", NSMakeRange(1, 3), NSMakeRange(4, 0));
      EXPECT_EQ([mock_client_ getCounter:kInserts], 0);
      // A rejected key must not reach the application and replace the whole mark.
      const auto rejected = [&](unsigned short key, NSString *text) {
        SCOPED_TRACE(key);
        commands::Output unhandled;
        unhandled.set_consumed(false);
        unhandled.set_live_conversion(live);
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
            .WillOnce(DoAll(SetArgPointee<2>(unhandled), Return(true)));
        EXPECT_TRUE(SendOrDelegate(key, text));
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
        ExpectDocument(@"前この箸後", NSMakeRange(1, 3), NSMakeRange(4, 0));
        EXPECT_EQ([mock_client_ getCounter:kInserts], 0);
      };
      rejected(kVK_ANSI_I, @"i");
      rejected(kVK_Space, @" ");
      rejected(kVK_Return, @"\r");
      rejected(kVK_Delete, @"\x7f");
      commands::Output cancel;
      cancel.set_consumed(true);
      cancel.set_live_conversion(live);
      EXPECT_CALL(*mock_mozc_client_,
                  SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ESCAPE), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(cancel), Return(true)));
      EXPECT_TRUE(SendKeyEvent(kVK_Escape, controller_, mock_client_));
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
      ExpectDocument(@"前この後", NSMakeRange(NSNotFound, 0), NSMakeRange(3, 0));
      EXPECT_EQ([mock_client_ getCounter:kInserts], 1);
      EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selections);
      EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
    }
  }
}

TEST_F(InputComparisonTest, RepeatedImplicitSplitKeepsBothPrefixesAndStopsIfProtectionChanges) {
  for (bool live : {false, true}) {
    for (bool protect : {false, true}) {
      SCOPED_TRACE(testing::Message() << live << "/" << protect);
      mock_client_ = [[MockClient alloc] init];
      mock_client_.bundleIdentifier = @"com.microsoft.Word";
      SetUpController();
      controller_.mode = commands::HIRAGANA;
      controller_.useLiveConversionForTest = live;
      SetDocument(@"前後", NSMakeRange(1, 0));
      const int selections = [mock_client_ getCounter:"selectedRange"];
      const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
      SendCharacter(PreeditOutput("今日はいい天気", 7));
      auto first = PreeditOutput("いい天気", 4);
      *first.mutable_result() = Commit("今日は").result();
      SendCharacter(first);
      ExpectDocument(@"前今日はいい天気後", NSMakeRange(1, 7), NSMakeRange(8, 0));
      EXPECT_EQ([mock_client_ getCounter:kInserts], 0);
      if (protect) {
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
            .WillOnce(Return(true));
      } else {
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
            .Times(0);
      }
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
            controller_.secureEventInputStateForTest = protect;
            *reply = PreeditOutput("天気", 2);
            *reply->mutable_result() = Commit("いい").result();
            reply->set_live_conversion(live);
            return true;
          });
      EXPECT_TRUE(SendOrDelegate(kVK_ANSI_N, @"n"));
      if (protect) {
        ExpectDocument(@"前今日はいい天気後", NSMakeRange(NSNotFound, 0), NSMakeRange(8, 0));
        EXPECT_EQ([mock_client_ getCounter:kInserts], 1);
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
            .WillOnce(DoAll(SetArgPointee<2>(PreeditOutput("い", 1)), Return(true)));
        EXPECT_TRUE(SendOrDelegate(kVK_ANSI_I, @"i"));
        ExpectDocument(@"前今日はいい天気い後", NSMakeRange(8, 1), NSMakeRange(9, 0));
      } else {
        ExpectDocument(@"前今日はいい天気後", NSMakeRange(1, 7), NSMakeRange(8, 0));
        EXPECT_EQ([mock_client_ getCounter:kInserts], 0);
        EXPECT_CALL(*mock_mozc_client_,
                    SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
            .WillOnce(DoAll(SetArgPointee<2>(Commit("転機")), Return(true)));
        EXPECT_TRUE(SendOrDelegate(kVK_Return, @"\n"));
        ExpectDocument(@"前今日はいい転機後", NSMakeRange(NSNotFound, 0), NSMakeRange(8, 0));
      }
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
      EXPECT_EQ([mock_client_ getCounter:kInserts], 1);
      EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selections);
      EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
    }
  }
}

TEST_F(InputComparisonTest, SplitCommitWaitsForAClientPolicyAfterABundleException) {
  for (bool live : {false, true}) {
    Start(live);
    mock_client_.onBundleRead = ^{
      [NSException raise:NSInternalInconsistencyException format:@"bundle unavailable"];
    };
    [controller_ activateServer:mock_client_];
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
    EXPECT_FALSE(SendKeyEvent(kVK_ANSI_I, controller_, mock_client_, @"i"));
    EXPECT_EQ([mock_client_ getCounter:"selectedRange"], 0);
    EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
    mock_client_.onBundleRead = nil;
    [controller_ activateServer:mock_client_];
    SendCharacter(PreeditOutput("日本", 2));
    mock_client_.afterInsert = ^{ mock_client_.expectedRange = NSMakeRange(4, 0); };
    auto split = PreeditOutput("い", 1);
    *split.mutable_result() = Commit("日本").result();
    split.set_replay_key_after_commit(true);
    SendCharacter(split);
    ExpectDocument(@"前日本後", NSMakeRange(NSNotFound, 0), NSMakeRange(4, 0));
    EXPECT_EQ([mock_client_ getCounter:kInserts], 1);
    EXPECT_EQ([mock_client_ getCounter:kMarks], 1);
  }
}

TEST_F(InputComparisonTest, SplitCommitRequiresTheWholeOriginalMarkBeforeInserting) {
  enum Change { kShrunk, kMovesDuringLength };
  for (bool live : {false, true}) {
    for (Change change : {kShrunk, kMovesDuringLength}) {
      SCOPED_TRACE(testing::Message() << live << "/" << change);
      Start(live, @"前後続文");
      SendCharacter(PreeditOutput("この箸", 3));
      ExpectDocument(@"前この箸後続文", NSMakeRange(1, 3), NSMakeRange(4, 0));
      const NSRange changed = change == kShrunk ? NSMakeRange(1, 2) : NSMakeRange(3, 3);
      auto split = PreeditOutput("箸", 1);
      *split.mutable_result() = Commit("この").result();
      split.set_live_conversion(live);
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
          .WillOnce(Return(true));
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
            *reply = split;
            if (change == kShrunk) {
              mock_client_.documentMarkedRange = changed;
            } else {
              mock_client_.onLengthRead = ^{
                mock_client_.onLengthRead = nil;
                mock_client_.documentMarkedRange = changed;
              };
            }
            return true;
          });
      EXPECT_TRUE(SendKeyEvent(kVK_ANSI_A, controller_, mock_client_, @"a"));
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
      ExpectDocument(@"前この箸後続文", changed, NSMakeRange(4, 0));
      EXPECT_EQ([mock_client_ getCounter:kInserts], 0);
      EXPECT_EQ([mock_client_ getCounter:kMarks], 1);
    }
  }
}

TEST_F(InputComparisonTest, ProtectedReturnAfterFieldSwitchPreservesChangedMark) {
  for (bool live : {false, true}) {
    for (bool secure : {false, true}) {
      SCOPED_TRACE(testing::Message() << live << "/" << secure);
      Start(live);
      SendCharacter(PreeditOutput("きょう", 3));
      ExpectDocument(@"前きょう後", NSMakeRange(1, 3), NSMakeRange(4, 0));
      MockClient *other = [[MockClient alloc] init];
      other.document = @"別欄";
      other.documentMarkedRange = NSMakeRange(NSNotFound, 0);
      other.expectedRange = NSMakeRange(1, 0);
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
          .Times(2).WillRepeatedly(Return(true));
      [controller_ deactivateServer:mock_client_];
      controller_.imkClientForTest = other;
      [controller_ activateServer:other];
      mock_client_.document = @"前あした後";
      [controller_ deactivateServer:other];
      const int selections = [mock_client_ getCounter:"selectedRange"];
      const int reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
      controller_.secureEventInputStateForTest = secure;
      controller_.imkClientForTest = mock_client_;
      [controller_ activateServer:mock_client_];
      ExpectDocument(@"前あした後", NSMakeRange(1, 3), NSMakeRange(4, 0));
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce([&](const auto &key, const auto &context, commands::Output *reply) {
            EXPECT_EQ(key.key_code(), 'i');
            ExpectDocument(@"前あした後", NSMakeRange(NSNotFound, 0), NSMakeRange(4, 0));
            if (secure) {
              EXPECT_EQ(context.input_field_type(), commands::Context::PASSWORD);
              EXPECT_FALSE(context.has_preceding_text() || context.has_zenz_preceding_text());
            }
            *reply = PreeditOutput("い", 1);
            reply->set_live_conversion(live);
            return true;
          });
      EXPECT_TRUE(SendOrDelegate(kVK_ANSI_I, @"i"));
      ExpectDocument(@"前あしたい後", NSMakeRange(4, 1), NSMakeRange(5, 0));
      EXPECT_EQ([mock_client_ getCounter:kInserts], 1);
      EXPECT_EQ([mock_client_ getCounter:kMarks], 2);
      EXPECT_TRUE([mock_client_.insertedText isEqualToString:(secure ? @"" : @"あした")]);
      EXPECT_TRUE([other.document isEqualToString:@"別欄"]);
      EXPECT_TRUE(NSEqualRanges(other.expectedRange, NSMakeRange(1, 0)));
      EXPECT_EQ(other.documentMarkedRange.length, 0);
      EXPECT_EQ([other getCounter:kMarks], 0);
      EXPECT_EQ([other getCounter:kInserts], 0);
      if (secure) {
        EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selections);
        EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
      }
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(InputComparisonTest, SplitCommitSurvivesRepeatedActivationDuringInsert) {
  for (bool live : {false, true}) {
    for (bool moved : {false, true}) {
      SCOPED_TRACE(testing::Message() << live << "/" << moved);
      Split(live, ^{
        mock_client_.expectedRange = NSMakeRange(moved ? 4 : 3, 0);
        [controller_ activateServer:mock_client_];
      });
      int resets = 0;
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
          .Times(testing::AtMost(1)).WillRepeatedly([&](const auto &, const auto &, auto *) {
            ++resets;
            return true;
          });
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
          .WillOnce([&](const auto &key, const auto &, commands::Output *reply) {
            EXPECT_EQ(key.key_code(), 'i');
            EXPECT_EQ(resets, moved ? 1 : 0);
            if (moved) {
              ExpectDocument(@"前この後", NSMakeRange(NSNotFound, 0), NSMakeRange(4, 0));
            } else {
              ExpectDocument(@"前この箸後", NSMakeRange(3, 1), NSMakeRange(4, 0));
            }
            *reply = moved ? PreeditOutput("い", 1) : PreeditOutput("箸い", 2);
            reply->set_live_conversion(live);
            return true;
          });
      EXPECT_TRUE(SendOrDelegate(kVK_ANSI_I, @"i"));
      ExpectDocument(moved ? @"前この後い" : @"前この箸い後",
                     moved ? NSMakeRange(4, 1) : NSMakeRange(3, 2), NSMakeRange(5, 0));
      EXPECT_EQ([mock_client_ getCounter:kInserts], 1);
      EXPECT_EQ([mock_client_ getCounter:kMarks], moved ? 2 : 3);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

// Without a mark there is no conversion to continue. Space is then the
// ordinary key and replaces the selection, whatever happened before it.
TEST_F(InputComparisonTest, ReconvertRejectedMarkLeavesSpaceOrdinary) {
  const NSRange selection = NSMakeRange(1, 2);
  const NSRange noMark = NSMakeRange(NSNotFound, 0);
  for (bool live : {false, true}) {
    for (bool refuses : {false, true}) {
      SCOPED_TRACE(testing::Message() << live << "/" << refuses);
      Start(live, @"前日本後", selection);
      auto reedit = PreeditOutput("日本", 2);
      reedit.set_live_conversion(live);
      EXPECT_CALL(*mock_mozc_client_,
                  SendCommandWithContext(Type(Command::CONVERT_REVERSE), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(reedit), Return(true)));
      mock_client_.refuseMark = refuses;
      ReconvertSelection();
      mock_client_.refuseMark = NO;
      EXPECT_EQ([mock_client_ getCounter:kMarks], 1);
      EXPECT_TRUE(NSEqualRanges(mock_client_.lastMarkedReplacementRange, selection));
      ExpectDocument(@"前日本後", refuses ? noMark : selection,
                     refuses ? selection : NSMakeRange(3, 0));
      auto space = refuses ? Commit("　") : PreeditOutput("二本", 2);
      space.set_live_conversion(live);
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
          .Times(testing::AtMost(1)).WillRepeatedly(Return(true));
      EXPECT_CALL(*mock_mozc_client_,
                  SendKeyWithContext(HasSpecialKey(commands::KeyEvent::SPACE), _, NotNull()))
          .WillOnce(DoAll(SetArgPointee<2>(space), Return(true)));
      EXPECT_TRUE(SendOrDelegate(kVK_Space, @" "));
      ExpectDocument(refuses ? @"前　後" : @"前二本後", refuses ? noMark : selection,
                     NSMakeRange(refuses ? 2 : 3, 0));
      EXPECT_EQ([mock_client_ getCounter:kInserts], refuses ? 1 : 0);
      EXPECT_EQ([mock_client_ getCounter:kMarks], refuses ? 1 : 2);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(InputComparisonTest, SplitCommitUnavailableCaretDefersReturn) {
  for (bool live : {false, true}) {
    for (bool unavailable : {false, true}) {
      SCOPED_TRACE(testing::Message() << live << "/" << unavailable);
      Split(live, ^{ mock_client_.hideSelection = unavailable; });
      if (unavailable) {
        ExpectDocument(@"前この後", NSMakeRange(NSNotFound, 0), NSMakeRange(3, 0));
      } else {
        ExpectDocument(@"前この箸後", NSMakeRange(3, 1), NSMakeRange(4, 0));
      }
      int resets = 0;
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
          .Times(testing::AnyNumber()).WillRepeatedly([&](const auto &, const auto &, auto *) {
            ++resets;
            return true;
          });
      auto finish = Commit("箸");
      finish.set_live_conversion(live);
      EXPECT_CALL(*mock_mozc_client_,
                  SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
          .Times(testing::Between(unavailable ? 0 : 1, 1))
          .WillRepeatedly([&](const auto &, const auto &, commands::Output *out) {
            EXPECT_FALSE(unavailable);
            *out = finish;
            return true;
          });
      const bool handled = SendOrDelegate(kVK_Return, @"\n");
      mock_client_.hideSelection = NO;
      EXPECT_TRUE(handled);
      EXPECT_EQ(resets, 0) << "The server lost the remaining 箸";
      ExpectDocument(unavailable ? @"前この後" : @"前この箸後", NSMakeRange(NSNotFound, 0),
                     NSMakeRange(unavailable ? 3 : 4, 0));
      EXPECT_EQ([mock_client_ getCounter:kInserts], unavailable ? 1 : 2);
      EXPECT_EQ([mock_client_ getCounter:kMarks], unavailable ? 1 : 2);
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(InputComparisonTest, DeferredReturnRequiresTheOriginalCaretAndPrefix) {
  enum Change { kSame, kMoved, kEdited };
  for (bool live : {false, true}) {
    for (Change change : {kSame, kMoved, kEdited}) {
      SCOPED_TRACE(testing::Message() << live << "/" << change);
      Split(live, ^{ mock_client_.hideSelection = YES; });
      EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
      EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
          .Times(0);
      EXPECT_TRUE(SendOrDelegate(kVK_Return, @"\n"));
      ExpectDocument(@"前この後", NSMakeRange(NSNotFound, 0), NSMakeRange(3, 0));
      Mock::VerifyAndClearExpectations(mock_mozc_client_);

      mock_client_.hideSelection = NO;
      if (change == kSame) {
        auto finish = Commit("箸");
        finish.set_live_conversion(live);
        EXPECT_CALL(*mock_mozc_client_,
                    SendKeyWithContext(HasSpecialKey(commands::KeyEvent::ENTER), _, NotNull()))
            .WillOnce(DoAll(SetArgPointee<2>(finish), Return(true)));
        EXPECT_TRUE(SendOrDelegate(kVK_Return, @"\n"));
        ExpectDocument(@"前この箸後", NSMakeRange(NSNotFound, 0), NSMakeRange(4, 0));
        EXPECT_EQ([mock_client_ getCounter:kMarks], 2);
        EXPECT_EQ([mock_client_ getCounter:kInserts], 2);
      } else {
        if (change == kMoved) {
          mock_client_.expectedRange = NSMakeRange(4, 0);
        } else {
          mock_client_.document = @"前その後";
        }
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
        EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
            .WillOnce(Return(true));
        EXPECT_FALSE(SendOrDelegate(kVK_Return, @"\n"));
        ExpectDocument(change == kMoved ? @"前この後\n" : @"前その\n後", NSMakeRange(NSNotFound, 0),
                       NSMakeRange(change == kMoved ? 5 : 4, 0));
        EXPECT_EQ([mock_client_ getCounter:kMarks], 1);
        EXPECT_EQ([mock_client_ getCounter:kInserts], 1);
      }
      Mock::VerifyAndClearExpectations(mock_mozc_client_);
    }
  }
}

TEST_F(InputComparisonTest, SameFieldActivationDuringUndoCannotExposeAnUnconfirmedMarkToTyping) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    Start(live, @"", NSMakeRange(0, 0));
    CommitForUndo(@"日本");
    mock_client_.afterMark = ^{
      mock_client_.afterMark = nil;
      ExpectDocument(@"日本", NSMakeRange(0, 2), NSMakeRange(2, 0));
      [controller_ activateServer:mock_client_];
    };
    auto preview = UndoOutput(-2, 2);
    *preview.mutable_preedit() = PreeditOutput("日本", 2).preedit();
    preview.set_live_conversion(live);
    EXPECT_CALL(*mock_mozc_client_,
                SendCommandWithContext(Type(Command::PREPARE_UNDO), _, NotNull()))
        .WillOnce([&](const auto &request, const auto &, commands::Output *reply) {
          ExpectUndoRequest(request);
          *reply = preview;
          return true;
        });
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::UNDO), _, _))
        .Times(0);
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
        .Times(testing::AtMost(1)).WillRepeatedly(Return(true));
    [controller_ invokeUndo:mock_client_];
    EXPECT_EQ(mock_client_.afterMark, nil);
    EXPECT_TRUE([mock_client_.document isEqualToString:@"日本"]);
    auto next = PreeditOutput("い", 1);
    next.set_live_conversion(live);
    auto finish = Commit("い");
    finish.set_live_conversion(live);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(next), Return(true)))
        .WillOnce(DoAll(SetArgPointee<2>(finish), Return(true)));
    EXPECT_TRUE(SendOrDelegate(kVK_ANSI_I, @"i"));
    ExpectDocument(@"日本い", NSMakeRange(2, 1), NSMakeRange(3, 0));
    EXPECT_TRUE(SendOrDelegate(kVK_Return, @"\n"));
    ExpectDocument(@"日本い", NSMakeRange(NSNotFound, 0), NSMakeRange(3, 0));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(InputComparisonTest, ReturnCannotOverwriteAChangeDuringTheFinalMarkRead) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    Start(live);
    SendCharacter(PreeditOutput("日本", 2));
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
          *reply = CommitWithUndoId(@"日本");
          reply->set_live_conversion(live);
          mock_client_.onMarkedRange = ^{
            mock_client_.onMarkedRange = nil;
            EXPECT_FALSE([controller_ handleEvent:LeftClick() client:mock_client_]);
            [mock_client_ replaceText:@"東京" range:NSMakeRange(1, 2) marked:YES];
          };
          return true;
        });
    EXPECT_TRUE(SendOrDelegate(kVK_Return, @"\n"));
    EXPECT_EQ(mock_client_.onMarkedRange, nil);
    EXPECT_STREQ(mock_client_.document.UTF8String, "前東京後");
    EXPECT_EQ([mock_client_ getCounter:kInserts], 0);
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(InputComparisonTest, SameFieldActivationDuringFirstMark) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    Start(live);
    mock_client_.beforeMark = ^{
      mock_client_.beforeMark = nil;
      EXPECT_EQ(mock_client_.documentMarkedRange.length, 0);
      [controller_ activateServer:mock_client_];
    };
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
        .Times(0);
    SendCharacter(PreeditOutput("あ", 1));
    EXPECT_EQ(mock_client_.beforeMark, nil);
    ExpectDocument(@"前あ後", NSMakeRange(1, 1), NSMakeRange(2, 0));
    auto next = PreeditOutput("あい", 2);
    next.set_live_conversion(live);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(next), Return(true)));
    EXPECT_TRUE(SendOrDelegate(kVK_ANSI_I, @"i"));
    ExpectDocument(@"前あい後", NSMakeRange(1, 2), NSMakeRange(3, 0));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(InputComparisonTest, FailedUndoPreservesTheApplicationsEditWhenProtectionStarts) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    Start(live);
    CommitForUndo(@"日本", @"前", @"後");
    auto preview = UndoOutput(-2, 2);
    preview.set_live_conversion(live);
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::PREPARE_UNDO), _, _))
        .WillOnce(DoAll(SetArgPointee<2>(preview), Return(true)));
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::UNDO), _, _))
        .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
          ExpectDocument(@"前よみ後", NSMakeRange(1, 2), NSMakeRange(3, 0));
          [mock_client_ replaceText:@"東京" range:NSMakeRange(1, 2) marked:YES];
          reply->set_consumed(false);
          return true;
        });
    [controller_ invokeUndo:mock_client_];
    EXPECT_STREQ(mock_client_.document.UTF8String, "前東京後");
    controller_.secureEventInputStateForTest = YES;
    auto next = PreeditOutput("い", 1);
    next.set_live_conversion(live);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(next), Return(true)));
    EXPECT_TRUE(SendOrDelegate(kVK_ANSI_I, @"i"));
    ExpectDocument(@"前東京い後", NSMakeRange(3, 1), NSMakeRange(4, 0));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(InputComparisonTest, ReactivationDuringUndoConfirmationDoesNotDuplicateTheRestoredWord) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    Start(live, @"", NSMakeRange(0, 0));
    CommitForUndo(@"きょうは");
    auto preview = UndoOutput(-4, 4);
    *preview.mutable_preedit() = PreeditOutput("きょうは", 4).preedit();
    preview.set_live_conversion(live);
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::PREPARE_UNDO), _, _))
        .WillOnce(DoAll(SetArgPointee<2>(preview), Return(true)));
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::UNDO), _, _))
        .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
          *reply = preview;
          [controller_ activateServer:mock_client_];
          return true;
        });
    [controller_ invokeUndo:mock_client_];
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
          ExpectDocument(@"きょうは", NSMakeRange(0, 4), NSMakeRange(4, 0));
          *reply = PreeditOutput("きょうはい", 5);
          reply->set_live_conversion(live);
          return true;
        });
    EXPECT_TRUE(SendOrDelegate(kVK_ANSI_I, @"i"));
    ExpectDocument(@"きょうはい", NSMakeRange(0, 5), NSMakeRange(5, 0));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(InputComparisonTest, ConsecutiveClauseCommitsKeepTheLastClause) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    Start(live);
    SendCharacter(PreeditOutput("きょうはいいてんき", 9));
    mock_client_.afterInsert = ^{
      mock_client_.afterInsert = nil;
      mock_client_.expectedRange = NSMakeRange(4, 1);
    };
    auto first = PreeditOutput("いい天気", 4);
    *first.mutable_result() = Commit("今日は").result();
    SendCharacter(first);
    ExpectDocument(@"前今日は後", NSMakeRange(NSNotFound, 0), NSMakeRange(4, 1));
    mock_client_.expectedRange = NSMakeRange(4, 0);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce([&](const auto &, const auto &, commands::Output *reply) {
          ExpectDocument(@"前今日はいい天気後", NSMakeRange(4, 4), NSMakeRange(8, 0));
          *reply = PreeditOutput("天気", 2);
          *reply->mutable_result() = Commit("いい").result();
          reply->set_live_conversion(live);
          return true;
        });
    EXPECT_TRUE(SendOrDelegate(kVK_ANSI_A, @"a"));
    ExpectDocument(@"前今日はいい天気後", NSMakeRange(6, 2), NSMakeRange(8, 0));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(InputComparisonTest, FirstProtectedCharacterAfterClickSurvives) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    Start(live);
    SendCharacter(PreeditOutput("きょう", 3));
    EXPECT_FALSE([controller_ handleEvent:LeftClick() client:mock_client_]);
    controller_.secureEventInputStateForTest = YES;
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
        .WillOnce(Return(true));
    auto next = PreeditOutput("い", 1);
    next.set_live_conversion(live);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(next), Return(true)));
    EXPECT_TRUE(SendOrDelegate(kVK_ANSI_I, @"i"));
    ExpectDocument(@"前きょうい後", NSMakeRange(4, 1), NSMakeRange(5, 0));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(InputComparisonTest, FirstCharacterAfterHostCommitSurvivesResetFailure) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    Start(live);
    SendCharacter(PreeditOutput("日本", 2));
    mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
    mock_client_.expectedRange = NSMakeRange(3, 0);
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, _))
        .WillOnce(Return(false));
    auto next = PreeditOutput("い", 1);
    next.set_live_conversion(live);
    EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(next), Return(true)));
    EXPECT_TRUE(SendOrDelegate(kVK_ANSI_I, @"i"));
    ExpectDocument(@"前日本い後", NSMakeRange(3, 1), NSMakeRange(4, 0));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(InputComparisonTest, UndoMustNotInsertAtTheStartOfTheCommit) {
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    Start(live);
    CommitForUndo(@"い", @"前", @"後", -1, 1);
    ExpectDocument(@"前い後", NSMakeRange(NSNotFound, 0), NSMakeRange(1, 0));
    mock_client_.ignoresReplacementRange = YES;
    mock_client_.claimsReplacementSupport = YES;
    auto undo = UndoOutput(0, 1);
    *undo.mutable_preedit() = PreeditOutput("い", 1).preedit();
    undo.set_live_conversion(controller_.useLiveConversionForTest);
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::PREPARE_UNDO), _, NotNull()))
        .WillOnce(DoAll(SetArgPointee<2>(undo), Return(true)));
    EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::UNDO), _, _)).Times(0);
    [controller_ invokeUndo:mock_client_];
    ExpectDocument(@"前い後", NSMakeRange(NSNotFound, 0), NSMakeRange(1, 0));
    Mock::VerifyAndClearExpectations(mock_mozc_client_);
  }
}

TEST_F(InputComparisonTest, UndoLeavesAnInsertedMarkAloneWhenEvidenceChanges) {
  enum Change { kMove, kEdit, kProtect, kLength };
  for (bool live : {false, true}) {
    for (Change change : {kMove, kEdit, kProtect, kLength}) {
      SCOPED_TRACE(testing::Message() << live << "/" << change);
      Start(live);
      CommitForUndo(@"い", @"前", @"後");
      mock_client_.ignoresReplacementRange = YES;
      mock_client_.claimsReplacementSupport = YES;
      const int inserts = [mock_client_ getCounter:kInserts];
      __block int reads = 0;
      __block int selections = 0;
      mock_client_.afterMark = ^{
        mock_client_.afterMark = nil;
        ExpectDocument(@"前いい後", NSMakeRange(2, 1), NSMakeRange(3, 0));
        if (change == kMove) mock_client_.expectedRange = NSMakeRange(4, 0);
        if (change == kEdit) mock_client_.document = @"前別い後";
        if (change == kLength) {
          __block int count = 0;
          mock_client_.onLengthRead = ^{
            if (++count == 2) mock_client_.document = @"前いX後";
          };
        }
        if (change == kProtect) {
          reads = [mock_client_ getCounter:"attributedSubstringFromRange:"];
          selections = [mock_client_ getCounter:"selectedRange"];
          controller_.secureEventInputStateForTest = 1;
        }
      };
      UndoI(false);
      EXPECT_EQ([mock_client_ getCounter:kInserts], inserts);
      mock_client_.onLengthRead = nil;
      NSString *expected = change == kEdit ? @"前別い後" : @"前いい後";
      ExpectDocument(change == kLength ? @"前いX後" : expected, NSMakeRange(2, 1),
                     NSMakeRange(change == kMove ? 4 : 3, 0));
      if (change == kProtect) {
        EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], reads);
        EXPECT_EQ([mock_client_ getCounter:"selectedRange"], selections);
        controller_.secureEventInputStateForTest = 0;
      }
    }
  }
}

TEST_F(InputComparisonTest, UndoMustNotInsertBetweenIdenticalNeighbors) {
  enum Host { kHonors, kIgnores, kUnsupported, kMoves, kZeroLength, kShortRead };
  for (bool live : {false, true}) {
    for (Host host : {kHonors, kIgnores, kUnsupported, kMoves, kZeroLength, kShortRead}) {
      SCOPED_TRACE(testing::Message() << live << "/" << host);
      Start(live);
      CommitForUndo(@"い", @"前い", @"い後");
      mock_client_.ignoresReplacementRange = host != kHonors;
      mock_client_.claimsReplacementSupport = host != kUnsupported;
      if (host == kShortRead) mock_client_.readLimit = 1;
      mock_client_.answersZeroLength = host == kZeroLength;
      const int marks = [mock_client_ getCounter:kMarks];
      UndoI(host == kHonors, host == kMoves);
      if (host == kZeroLength) EXPECT_EQ([mock_client_ getCounter:kMarks], marks);
      const NSRange none = NSMakeRange(NSNotFound, 0);
      ExpectDocument(@"前いいい後", host == kHonors ? NSMakeRange(2, 1) : none,
                     NSMakeRange(host == kMoves ? 4 : 3, 0));
      if (host == kHonors) ConfirmReading(Commit("い"));
      SendCharacter(PreeditOutput("あ", 1));
      ConfirmReading(Commit("あ"));
      ExpectDocument(host == kMoves ? @"前いいいあ後" : @"前いいあい後", none,
                     NSMakeRange(host == kMoves ? 5 : 4, 0));
    }
  }
}

TEST_F(InputComparisonTest, NativeKeyDuringRemainderPreservesTheClause) {
  enum Host { kHonors, kIgnores, kUnsupported };
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    for (Host host : {kHonors, kIgnores, kUnsupported}) {
      SCOPED_TRACE(host);
      Split(live, ^{
        mock_client_.afterMark = ^{
          mock_client_.afterMark = nil;
          ExpectDocument(@"前この箸後", NSMakeRange(3, 1), NSMakeRange(4, 0));
          mock_client_.expectedRange = NSMakeRange(4, 1);
          mock_client_.ignoresReplacementRange = host != kHonors;
          mock_client_.claimsReplacementSupport = host == kIgnores;
          EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(Type(Command::RESET_CONTEXT), _, NotNull()))
              .WillOnce(Return(true));
          EXPECT_TRUE(SendOrDelegate(kVK_ANSI_A, @"a"));
          ExpectDocument(@"前この箸後", NSMakeRange(3, 1), NSMakeRange(4, 1));
          if (host == kUnsupported) return;
          mock_client_.afterInsert = ^{
            mock_client_.afterInsert = nil;
            ExpectDocument(@"前この箸後", NSMakeRange(NSNotFound, 0), NSMakeRange(4, 0));
            // A range-ignoring client leaves the caret at the start of the selection.
            if (host == kHonors) mock_client_.expectedRange = NSMakeRange(4, 1);
          };
        };
      }, host == kUnsupported ? 1 : 3);
      EXPECT_EQ(mock_client_.afterMark, nil);
      if (host == kUnsupported) {
        ExpectDocument(@"前この箸後", NSMakeRange(3, 1), NSMakeRange(4, 1));
        // Retrying while both ranges remain cannot be delegated either.
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, _)).Times(0);
        EXPECT_TRUE(SendOrDelegate(kVK_ANSI_A, @"a"));
        Mock::VerifyAndClearExpectations(mock_mozc_client_);
        ExpectDocument(@"前この箸後", NSMakeRange(3, 1), NSMakeRange(4, 1));
        EXPECT_EQ([mock_client_ getCounter:kInserts], 1);
      } else {
        ExpectDocument(host == kIgnores ? @"前この箸a後" : @"前この箸a", NSMakeRange(NSNotFound, 0),
                       NSMakeRange(5, 0));
        NSString *expected = host == kIgnores ? @"前この箸aい後" : @"前この箸aい";
        auto next = PreeditOutput("い", 1);
        next.set_live_conversion(live);
        EXPECT_CALL(*mock_mozc_client_, SendKeyWithContext(_, _, NotNull()))
            .WillOnce(DoAll(SetArgPointee<2>(next), Return(true)));
        EXPECT_TRUE(SendOrDelegate(kVK_ANSI_I, @"i"));
        ExpectDocument(expected, NSMakeRange(5, 1), NSMakeRange(6, 0));
        ConfirmReading(CommitWithUndoId(@"い"));
        ExpectDocument(expected, NSMakeRange(NSNotFound, 0), NSMakeRange(6, 0));
        UndoI(host == kHonors);
        ExpectDocument(expected, host == kHonors ? NSMakeRange(5, 1) : NSMakeRange(NSNotFound, 0),
                       NSMakeRange(6, 0));
      }
    }
  }
}

TEST_F(InputComparisonTest, OptionCharacterDuringRemainderRequiresAnEndedMarkToDelegate) {
  enum Mark { kPresent, kUnknown, kEnded };
  for (bool live : {false, true}) {
    for (Mark mark : {kPresent, kUnknown, kEnded}) {
      SCOPED_TRACE(testing::Message() << live << "/" << mark);
      Split(live, ^{
        mock_client_.afterMark = ^{
          mock_client_.afterMark = nil;
          ExpectDocument(@"前この箸後", NSMakeRange(3, 1), NSMakeRange(4, 0));
          mock_client_.expectedRange = NSMakeRange(4, 1);
          if (mark == kEnded) mock_client_.documentMarkedRange = NSMakeRange(NSNotFound, 0);
          mock_client_.hideMarkedRange = mark == kUnknown;
          EXPECT_EQ(SendOptionAOrDelegate(), mark != kEnded);
        };
      });
      EXPECT_EQ(mock_client_.afterMark, nil);
      if (mark == kEnded) {
        ExpectDocument(@"前この箸å", NSMakeRange(NSNotFound, 0), NSMakeRange(5, 0));
      } else {
        ExpectDocument(@"前この箸後", NSMakeRange(3, 1), NSMakeRange(4, 1));
      }
    }
  }
}

TEST_F(InputComparisonTest, NativeKeyDuringRemainderCannotReplaceChangedTextOrFollowACaret) {
  enum Change { kClause, kSelectionText, kCaret };
  for (bool live : {false, true}) {
    SCOPED_TRACE(live);
    for (Change change : {kClause, kSelectionText, kCaret}) {
      SCOPED_TRACE(change);
      Split(live, ^{
        mock_client_.afterMark = ^{
          mock_client_.afterMark = nil;
          mock_client_.expectedRange = NSMakeRange(4, 1);
          EXPECT_TRUE(SendOrDelegate(kVK_ANSI_A, @"a"));
          if (change == kClause) {
            mock_client_.document = @"前この別後";
            return;
          }
          mock_client_.afterInsert = ^{
            mock_client_.afterInsert = nil;
            ExpectDocument(@"前この箸後", NSMakeRange(NSNotFound, 0), NSMakeRange(4, 0));
            if (change == kSelectionText) {
              mock_client_.expectedRange = NSMakeRange(4, 1);
              mock_client_.document = @"前この箸新";
            } else {
              mock_client_.expectedRange = NSMakeRange(0, 0);
            }
          };
        };
      }, change == kClause ? 1 : 2);
      EXPECT_EQ(mock_client_.afterMark, nil);
      if (change == kClause) {
        ExpectDocument(@"前この別後", NSMakeRange(3, 1), NSMakeRange(4, 1));
      } else if (change == kSelectionText) {
        ExpectDocument(@"前この箸新", NSMakeRange(NSNotFound, 0), NSMakeRange(4, 1));
      } else {
        ExpectDocument(@"前この箸後", NSMakeRange(NSNotFound, 0), NSMakeRange(0, 0));
      }
    }
  }
}

#endif  // TITIQ_TEXTEDIT_STRESS_TEST

}  // namespace
}  // namespace mozc
