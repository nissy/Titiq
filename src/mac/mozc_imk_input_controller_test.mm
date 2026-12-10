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

#include <objc/objc-class.h>

#include <memory>
#include <string>
#include <utility>

#include "absl/container/flat_hash_map.h"
#include "absl/log/log.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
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
@property(readwrite, weak) NSString *bundleIdentifier;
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
@property(readonly) std::string selectedMode;
@property(readonly) NSString *insertedText;
@property(readonly) NSString *overriddenLayout;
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
  return self;
}

- (void)dealloc {
}

- (int)getCounter:(const char *)selector {
  return counters_[selector];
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

- (NSRange)selectedRange {
  counters_["selectedRange"]++;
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
  return expectedRange;
}

- (void)selectInputMode:(NSString *)mode {
  counters_["selectInputMode:"]++;
  selectedMode_.assign([mode UTF8String]);
}

- (void)setAttributedString:(NSAttributedString *)newString {
  attributedString_ = [newString copy];
}

- (NSInteger)length {
  return [attributedString_ length];
}

- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
  counters_["attributedSubstringFromRange:"]++;
  counters_[std::string("attributedSubstringFromRange:") +
            std::to_string(range.location) + ":" +
            std::to_string(range.length)]++;
  return [attributedString_ attributedSubstringFromRange:range];
}

// a placeholder method which is necessary internally
- (void)setMarkedText:(id)string
       selectionRange:(NSRange)selectionRange
     replacementRange:(NSRange)replacementRange {
  counters_["setMarkedText:selectionRange:replacementRange:"]++;
  lastMarkedSelectionRange_ = selectionRange;
}

- (void)insertText:(NSString *)result replacementRange:(NSRange)range {
  counters_["insertText:replacementRange:"]++;
  insertedText_ = result;
}

- (void)overrideKeyboardWithKeyboardNamed:(NSString *)newLayout {
  counters_["overrideKeyboardWithKeyboardNamed:"]++;
  overriddenLayout_ = newLayout;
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

constexpr NSTimeInterval kDoubleTapInterval = 0.5;
int gOpenURLCount = 0;
BOOL openURL_test(id self, SEL selector, NSURL *url) {
  gOpenURLCount++;
  return true;
}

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
    // setup workspace
    Method method = class_getInstanceMethod([NSWorkspace class], @selector(openURL:));
    method_setImplementation(method, reinterpret_cast<IMP>(openURL_test));
    gOpenURLCount = 0;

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

  // As after the commit of a live conversion: the composition was measured
  // while it was composed, then a continuation comes with the result. Its
  // last character begins at (100, 200) on a line 18 high.
  void OfferContinuation(NSString *text) {
    if (!mock_client_.expectedAttributes) {
      mock_client_.expectedAttributes =
          @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(100, 200)]};
    }
    [controller_ measureEndOfComposition:@"いつもお世話に"];
    [controller_ showGhostText:text after:@"いつもお世話に"];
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
  }

  void ResetClientBundleIdentifier(NSString *new_bundle_id) {
    controller_ = nil;
    mock_client_.bundleIdentifier = new_bundle_id;
    SetUpController();
  }

  client::ClientMock *mock_mozc_client_;
  MockClient *mock_client_;
  const MockRenderer *mock_renderer_;

  MozcImkInputController *controller_;

 private:
  MockIMKServer *mock_server_;
};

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

NSTimeInterval GetDoubleTapInterval() {
  // TODO(horo): This value should be get from system configuration.
  return kDoubleTapInterval;
}

BOOL SendKeyEvent(unsigned short keyCode, MozcImkInputController *controller, MockClient *client) {
  // tap Kana-key
  NSEvent *kanaKeyEvent = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                           location:NSZeroPoint
                                      modifierFlags:0
                                          timestamp:0
                                       windowNumber:0
                                            context:nil
                                         characters:@" "
                        charactersIgnoringModifiers:@" "
                                          isARepeat:NO
                                            keyCode:keyCode];
  return [controller handleEvent:kanaKeyEvent client:client];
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

TEST_F(MozcImkInputControllerTest, GhostTextIsPlacedWhereTheCompositionEnded) {
  mock_client_.expectedRange = NSMakeRange(7, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);

  OfferContinuation(@"なっております。");
  // The selection is asked in the next event loop, as for the candidates.
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

  const commands::RendererCommand::GhostText &ghost = mock_renderer_->CalledCommand().ghost_text();
  EXPECT_EQ(ghost.text(), "なっております。");
  // The client tells where the last character begins. Without another one
  // to compare it with, it is taken to be as wide as the line is high.
  EXPECT_EQ(ghost.caret_rectangle().left(), 118);
  EXPECT_EQ(ghost.caret_rectangle().right(), 119);
  EXPECT_EQ(ghost.caret_rectangle().top(), 182);
  EXPECT_EQ(ghost.caret_rectangle().bottom(), 200);
  // Nothing was asked about the caret itself: clients differ in what they
  // tell about a caret with nothing marked.
  EXPECT_EQ([mock_client_ getCounter:"firstRectForCharacterRange"], 0);

  // Any key takes it away, before the key is handled.
  const int before = mock_renderer_->counter_ExecCommand();
  SendKeyEvent(kVK_ANSI_A, controller_, mock_client_);
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
  EXPECT_GT(mock_renderer_->counter_ExecCommand(), before);
  EXPECT_FALSE(mock_renderer_->CalledCommand().has_ghost_text());
}

TEST_F(MozcImkInputControllerTest, TabTakesTheOfferedContinuation) {
  mock_client_.expectedRange = NSMakeRange(7, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  OfferContinuation(@"なっております。");
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());

  // The session is told, so that it offers the same again next time.
  commands::SessionCommand feedback;
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SaveArg<0>(&feedback), Return(true)));
  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));
  EXPECT_TRUE([@"なっております。" isEqualToString:mock_client_.insertedText]);
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
  EXPECT_FALSE(mock_renderer_->CalledCommand().has_ghost_text());
  EXPECT_THAT(feedback, Type(commands::SessionCommand::ZENZ_CONTINUATION_FEEDBACK));
  EXPECT_TRUE(feedback.zenz_continuation_accepted());
}

TEST_F(MozcImkInputControllerTest, TabDoesNotTakeTheContinuationUnderSecureInput) {
  mock_client_.expectedRange = NSMakeRange(7, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  OfferContinuation(@"なっております。");
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());

  // A password field took the focus: Tab goes on as any other key, and
  // nothing is inserted or told to the session.
  controller_.secureEventInputStateForTest = 1;
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  SendKeyEvent(kVK_Tab, controller_, mock_client_);
  EXPECT_EQ(mock_client_.insertedText, nil);
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
  controller_.secureEventInputStateForTest = 0;
}

TEST_F(MozcImkInputControllerTest, TabSeenBeforeTheApplicationTakesTheOfferedContinuation) {
  // Zed and Terminal keep Tab for themselves; where macOS allows it, an
  // event tap sees the key first and asks for this.
  mock_client_.expectedRange = NSMakeRange(7, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  OfferContinuation(@"なっております。");
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());

  commands::SessionCommand feedback;
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SaveArg<0>(&feedback), Return(true)));
  EXPECT_TRUE([controller_ takeOfferedContinuation]);
  EXPECT_TRUE([@"なっております。" isEqualToString:mock_client_.insertedText]);
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
  EXPECT_THAT(feedback, Type(commands::SessionCommand::ZENZ_CONTINUATION_FEEDBACK));
  EXPECT_TRUE(feedback.zenz_continuation_accepted());

  // Taken once: the next Tab is the application's.
  EXPECT_FALSE([controller_ takeOfferedContinuation]);
}

TEST_F(MozcImkInputControllerTest, TabSeenBeforeTheApplicationIsLeftAloneElsewhere) {
  // Nothing is offered: the application gets its Tab.
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  EXPECT_FALSE([controller_ takeOfferedContinuation]);

  // A click moved the caret away from where the continuation was offered.
  mock_client_.expectedRange = NSMakeRange(7, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  OfferContinuation(@"なっております。");
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());
  mock_client_.expectedRange = NSMakeRange(3, 0);
  EXPECT_FALSE([controller_ takeOfferedContinuation]);
  EXPECT_EQ(mock_client_.insertedText, nil);
}

TEST_F(MozcImkInputControllerTest, RightArrowTakesTheOfferedContinuation) {
  // Some applications (Zed) keep Tab for themselves; the arrow reaches us.
  mock_client_.expectedRange = NSMakeRange(7, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  OfferContinuation(@"なっております。");
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());

  // Zed tells no rectangle while it handles a key; none is asked for.
  mock_client_.expectedCursor = NSZeroRect;
  commands::SessionCommand feedback;
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SaveArg<0>(&feedback), Return(true)));
  EXPECT_TRUE(SendKeyEvent(kVK_RightArrow, controller_, mock_client_));
  EXPECT_TRUE([@"なっております。" isEqualToString:mock_client_.insertedText]);
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
  EXPECT_THAT(feedback, Type(commands::SessionCommand::ZENZ_CONTINUATION_FEEDBACK));
  EXPECT_TRUE(feedback.zenz_continuation_accepted());
}

TEST_F(MozcImkInputControllerTest, ContinuationGoesAwayWhenTheCaretMoves) {
  mock_client_.expectedRange = NSMakeRange(7, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  OfferContinuation(@"なっております。");
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
  // It stays as long as the caret does.
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());

  // The application took a key for itself, or a click moved the caret: no
  // event tells an input method. Nothing is said to the session either.
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  mock_client_.expectedRange = NSMakeRange(8, 0);
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
}

TEST_F(MozcImkInputControllerTest, EndOfCompositionIsTheLastCharacterAndItsWidth) {
  // As TextEdit and Zed: where a character begins, and a rectangle 1 wide.
  mock_client_.expectedRange = NSMakeRange(5, 0);
  mock_client_.expectedCursor = NSMakeRect(0, 0, 1, 24);
  mock_client_.expectedAttributes = @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(91, 166)]};
  mock_client_.characterAdvance = 15;
  ASSERT_TRUE([controller_ measureEndOfComposition:@"ありがとう"]);
  // The last character, and the one before it for its width.
  EXPECT_EQ([mock_client_ getCounter:"attributesForCharacterIndex:4"], 1);
  EXPECT_EQ([mock_client_ getCounter:"attributesForCharacterIndex:3"], 1);
  [controller_ showGhostText:@"ございます。" after:@"ありがとう"];
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());
  const auto &caret = controller_.rendererCommand.ghost_text().caret_rectangle();
  EXPECT_EQ(caret.left(), 91 + 4 * 15 + 15);
  EXPECT_EQ(caret.top(), 166 - 24);
  EXPECT_EQ(caret.bottom(), 166);
  [controller_ hideGhostText];

  // Another text was committed than the one measured: its end is not known.
  ASSERT_TRUE([controller_ measureEndOfComposition:@"ありがとう"]);
  [controller_ showGhostText:@"ございます。" after:@"有難う"];
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());

  // The measure is for one commit only.
  [controller_ showGhostText:@"ございます。" after:@"ありがとう"];
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
}

TEST_F(MozcImkInputControllerTest, WidthOfALastCharacterAloneOnItsLine) {
  mock_client_.expectedRange = NSMakeRange(5, 0);
  mock_client_.expectedCursor = NSMakeRect(0, 0, 1, 24);
  mock_client_.expectedAttributes = @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(91, 166)]};
  mock_client_.characterAdvance = 15;
  // "ありがと" on one line and "う" on the next: the step between "が" and
  // "と" tells how wide "う" is.
  mock_client_.charactersPerLine = 4;
  ASSERT_TRUE([controller_ measureEndOfComposition:@"ありがとう"]);
  EXPECT_EQ([mock_client_ getCounter:"attributesForCharacterIndex:lineHeightRectangle:"], 3);
  [controller_ showGhostText:@"ございます。" after:@"ありがとう"];
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());
  const auto &caret = controller_.rendererCommand.ghost_text().caret_rectangle();
  EXPECT_EQ(caret.left(), 91 + 15);
  EXPECT_EQ(caret.top(), 166);
  EXPECT_EQ(caret.bottom(), 166 + 24);
  [controller_ hideGhostText];

  // One character on each line, or one character in all: about as wide as
  // the line is high.
  mock_client_.charactersPerLine = 1;
  ASSERT_TRUE([controller_ measureEndOfComposition:@"ありが"]);
  [controller_ showGhostText:@"とう。" after:@"ありが"];
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());
  EXPECT_EQ(controller_.rendererCommand.ghost_text().caret_rectangle().left(), 91 + 24);
  [controller_ hideGhostText];
  const int asked = [mock_client_ getCounter:"attributesForCharacterIndex:lineHeightRectangle:"];
  ASSERT_TRUE([controller_ measureEndOfComposition:@"あ"]);
  EXPECT_EQ([mock_client_ getCounter:"attributesForCharacterIndex:lineHeightRectangle:"], asked + 1);
}

TEST_F(MozcImkInputControllerTest, ContinuationStaysWhenTheCommittedTextArrivesLate) {
  // As Terminal: the caret is still before the committed text when the
  // continuation is shown, and after it once the shell has echoed it.
  mock_client_.expectedRange = NSMakeRange(675, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  OfferContinuation(@"なっております。");
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());
  mock_client_.expectedRange = NSMakeRange(675 + 7, 0);
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
  EXPECT_TRUE(controller_.rendererCommand.has_ghost_text());

  // Once only: the caret that moves on by as much again has moved.
  mock_client_.expectedRange = NSMakeRange(675 + 14, 0);
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
}

TEST_F(MozcImkInputControllerTest, TabIsNotTakenOnceTheCaretHasMoved) {
  mock_client_.expectedRange = NSMakeRange(7, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  OfferContinuation(@"なっております。");
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());

  // A click put the caret elsewhere; an input method is not told.
  mock_client_.expectedRange = NSMakeRange(2, 0);
  mock_client_.expectedCursor = NSMakeRect(40, 200, 0, 18);
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  SendKeyEvent(kVK_Tab, controller_, mock_client_);
  EXPECT_EQ(mock_client_.insertedText, nil);
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());

  // Nor is Escape a decline there.
  OfferContinuation(@"なっております。");
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());
  mock_client_.expectedRange = NSMakeRange(4, 0);
  SendKeyEvent(kVK_Escape, controller_, mock_client_);
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
}

TEST_F(MozcImkInputControllerTest, EscapeOnlyDeclinesTheOfferedContinuation) {
  mock_client_.expectedRange = NSMakeRange(7, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  OfferContinuation(@"なっております。");
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());

  // The application does not see this Escape, and nothing is inserted. The
  // session is told, so that it does not offer the same again.
  commands::SessionCommand feedback;
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SaveArg<0>(&feedback), Return(true)));
  EXPECT_TRUE(SendKeyEvent(kVK_Escape, controller_, mock_client_));
  EXPECT_EQ(mock_client_.insertedText, nil);
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
  EXPECT_THAT(feedback, Type(commands::SessionCommand::ZENZ_CONTINUATION_FEEDBACK));
  EXPECT_FALSE(feedback.zenz_continuation_accepted());
}

TEST_F(MozcImkInputControllerTest, AnotherKeySaysNothingAboutTheContinuation) {
  mock_client_.expectedRange = NSMakeRange(7, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  OfferContinuation(@"なっております。");
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  ASSERT_TRUE(controller_.rendererCommand.has_ghost_text());

  // Typing on is not an answer: people do it before they have read the offer.
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, _)).Times(0);
  SendKeyEvent(kVK_ANSI_A, controller_, mock_client_);
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
}

TEST_F(MozcImkInputControllerTest, GhostTextIsNotShownWithoutACaret) {
  const auto shown = [&] {
    OfferContinuation(@"なっております。");
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    const bool result = controller_.rendererCommand.has_ghost_text();
    [controller_ hideGhostText];
    return result;
  };
  mock_client_.expectedRange = NSMakeRange(7, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  EXPECT_TRUE(shown());

  // The client does not tell where the composition is.
  mock_client_.expectedCursor = NSZeroRect;
  EXPECT_FALSE(shown());
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  // Nor its selection: nothing would tell that the caret has moved.
  mock_client_.expectedRange = NSMakeRange(NSNotFound, 0);
  EXPECT_FALSE(shown());

  // A selection: typing would replace it, so nothing continues it.
  mock_client_.expectedRange = NSMakeRange(3, 4);
  EXPECT_FALSE(shown());
  mock_client_.expectedRange = NSMakeRange(7, 0);

  // A password field.
  controller_.secureEventInputStateForTest = 1;
  EXPECT_FALSE(shown());
  controller_.secureEventInputStateForTest = 0;

  // A composition: the text after the caret belongs to the conversion.
  commands::Preedit preedit;
  commands::Preedit::Segment *segment = preedit.add_segment();
  segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
  segment->set_value("あ");
  segment->set_value_length(1);
  [controller_ updateComposedString:&preedit];
  EXPECT_FALSE(shown());
  [controller_ updateComposedString:nullptr];
  EXPECT_TRUE(shown());

  // Hiding twice sends nothing more.
  const int before = mock_renderer_->counter_ExecCommand();
  [controller_ hideGhostText];
  EXPECT_EQ(mock_renderer_->counter_ExecCommand(), before);
}

TEST_F(MozcImkInputControllerTest, GhostTextIsNotAskedOfClientsThatCrashOnSelectedRange) {
  ResetClientBundleIdentifier(@"com.microsoft.Word");
  mock_client_.expectedRange = NSMakeRange(7, 0);
  mock_client_.expectedCursor = NSMakeRect(100, 200, 0, 18);
  OfferContinuation(@"なっております。");
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  EXPECT_FALSE(controller_.rendererCommand.has_ghost_text());
  EXPECT_EQ([mock_client_ getCounter:"selectedRange"], 0);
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
  const commands::RendererCommand::Rectangle &preedit_rectangle =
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
  EXPECT_EQ(gOpenURLCount, 0);
  [controller_ openLink:[NSURL URLWithString:@"http://www.example.com/"]];
  // openURL is invoked
  EXPECT_EQ(gOpenURLCount, 1);
  // Change to the unsecure bundle ID
  ResetClientBundleIdentifier(@"com.apple.securityagent");
  // The counter does not change during the initialization
  EXPECT_EQ(gOpenURLCount, 1);
  [controller_ openLink:[NSURL URLWithString:@"http://www.example.com/"]];
  // openURL is not invoked
  EXPECT_EQ(gOpenURLCount, 1);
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

TEST_F(MozcImkInputControllerTest, commitText) {
  controller_.replacementRange = NSMakeRange(0, 1);
  [controller_ commitText:"foo" client:mock_client_];

  EXPECT_EQ([mock_client_ getCounter:"insertText:replacementRange:"], 1);
  EXPECT_TRUE([@"foo" isEqualToString:mock_client_.insertedText]);
  // location has to be cleared after the commit.
  EXPECT_EQ([controller_ replacementRange].location, NSNotFound);
}

TEST_F(MozcImkInputControllerTest, ReplacementRangeIsUsedOnceForTheMarkedText) {
  // A reconverted selection of 4 characters is replaced by the marked text.
  controller_.replacementRange = NSMakeRange(0, 4);
  commands::Preedit preedit;
  commands::Preedit::Segment *segment = preedit.add_segment();
  segment->set_annotation(commands::Preedit::Segment::HIGHLIGHT);
  segment->set_value("肩がこる");
  segment->set_value_length(4);
  [controller_ updateComposedString:&preedit];
  // From now on the marked text itself is replaced, whatever its length
  // becomes (かたがこる after Escape is 5 characters), and so is it by the
  // commit.
  EXPECT_EQ([controller_ replacementRange].location, NSNotFound);
  preedit.mutable_segment(0)->set_value("かたがこる");
  preedit.mutable_segment(0)->set_value_length(5);
  [controller_ updateComposedString:&preedit];
  EXPECT_EQ([controller_ replacementRange].location, NSNotFound);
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
      {@"org.mozc.inputmethod.Japanese.Tool.DictionaryCostInspector", true},
      {@"org.mozc.inputmethod.Japanese.Tool.DictionaryCostInspector.Other", false},
      {@"com.example.DictionaryCostInspector", false},
      {@"org.mozc.inputmethod.Japanese.Tool.DictionaryTool", true},
      {@"org.mozc.inputmethod.Japanese.Tool.WordRegisterDialog", true},
      {@"org.mozc.inputmethod.Japanese.Tool.ConfigDialog", false},
      {@"org.mozc.inputmethod.Japanese.Tool.DictionaryTool.Other", false},
      {@"com.example.DictionaryTool", false},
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
  // tap (short) tap -> emit undo command
  controller_.mode = commands::HIRAGANA;

  // set attributedString for Reconvert
  [mock_client_ setAttributedString:[[NSAttributedString alloc] initWithString:@"abcde"]];
  mock_client_.expectedRange = NSMakeRange(1, 3);

  // Send Kana-key.
  // Because of special hack for Eisu/Kana keys, it returns YES.
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);
  // Check if it did not send keys or commands.
  Mock::VerifyAndClearExpectations(mock_mozc_client_);

  // Sleep less than DoubleTapInterval (sec)
  absl::SleepFor(absl::Seconds(GetDoubleTapInterval()) / 2);

  // Send Kana-key.
  commands::SessionCommand actual_command;
  EXPECT_CALL(*mock_mozc_client_, SendCommandWithContext(_, _, NotNull()))
      .WillOnce(DoAll(SaveArg<0>(&actual_command), Return(true)));
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);
  // Check if it sent an undo command.
  EXPECT_THAT(actual_command, Type(commands::SessionCommand::CONVERT_REVERSE));
  EXPECT_THAT(actual_command, Text("bcd"));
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

TEST_F(MozcImkInputControllerTest, DoubleTapKanaUndo) {
  // tap (short) tap -> emit undo command
  controller_.mode = commands::HIRAGANA;

  // set expectedRange for Undo
  mock_client_.expectedRange = NSMakeRange(1, 0);

  // Send Kana-key.
  // Because of special hack for Eisu/Kana keys, it returns YES.
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);
  // Check if it did not send keys or commands.
  Mock::VerifyAndClearExpectations(mock_mozc_client_);

  // Sleep less than DoubleTapInterval (sec)
  absl::SleepFor(absl::Seconds(GetDoubleTapInterval()) / 2);

  // Send Kana-key.
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::UNDO), _, NotNull()))
      .WillOnce(Return(true));
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);
}

TEST_F(MozcImkInputControllerTest, DoubleTapKanaUndoTimeOver) {
  // tap (long) tap -> don't emit undo command
  controller_.mode = commands::HIRAGANA;

  // set expectedRange for Undo
  mock_client_.expectedRange = NSMakeRange(1, 0);

  // Send Kana-key.
  // Because of special hack for Eisu/Kana keys, it returns YES.
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);

  // Sleep more than DoubleTapInterval (sec)
  absl::SleepFor(absl::Seconds(GetDoubleTapInterval()) * 2);

  // Send Kana-key.
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);
}

TEST_F(MozcImkInputControllerTest, SingleAndDoubleTapKanaUndo) {
  // tap (long) tap (short) tap -> emit once
  controller_.mode = commands::HIRAGANA;

  // set expectedRange for Undo
  mock_client_.expectedRange = NSMakeRange(1, 0);

  // Send Kana-key.
  // Because of special hack for Eisu/Kana keys, it returns YES.
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);

  // Sleep more than DoubleTapInterval (sec)
  absl::SleepFor(absl::Seconds(GetDoubleTapInterval()) * 2);

  // Send Kana-key.
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);
  // Check if it did not send keys or commands.
  Mock::VerifyAndClearExpectations(mock_mozc_client_);

  // Sleep less than DoubleTapInterval (sec)
  absl::SleepFor(absl::Seconds(GetDoubleTapInterval()) / 2);

  // Send Kana-key.
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::UNDO), _, NotNull()))
      .WillOnce(Return(true));
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);
}

TEST_F(MozcImkInputControllerTest, TripleTapKanaUndo) {
  // tap (short) tap (short) tap -> emit twice
  controller_.mode = commands::HIRAGANA;

  // set expectedRange for Undo
  mock_client_.expectedRange = NSMakeRange(1, 0);

  // Send Kana-key.
  // Because of special hack for Eisu/Kana keys, it returns YES.
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);
  // Check if it did not send keys or commands.
  Mock::VerifyAndClearExpectations(mock_mozc_client_);

  // Sleep less than DoubleTapInterval (sec)
  absl::SleepFor(absl::Seconds(GetDoubleTapInterval()) / 2);

  // Send Kana-key.
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::UNDO), _, NotNull()))
      .Times(2)
      .WillRepeatedly(Return(true));
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);

  // Sleep less than DoubleTapInterval (sec)
  absl::SleepFor(absl::Seconds(GetDoubleTapInterval()) / 2);

  // Send Kana-key.
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);
}

TEST_F(MozcImkInputControllerTest, QuadrupleTapKanaUndo) {
  // tap (short) tap (short) tap (short) tap -> emit thrice
  controller_.mode = commands::HIRAGANA;

  // set expectedRange for Undo
  mock_client_.expectedRange = NSMakeRange(1, 0);

  // Send Kana-key.
  // Because of special hack for Eisu/Kana keys, it returns YES.
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);
  Mock::VerifyAndClearExpectations(mock_mozc_client_);

  // Sleep less than DoubleTapInterval (sec)
  absl::SleepFor(absl::Seconds(GetDoubleTapInterval()) / 2);

  // Send Kana-key.
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::UNDO), _, NotNull()))
      .Times(3)
      .WillRepeatedly(Return(true));
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);

  // Sleep less than DoubleTapInterval (sec)
  absl::SleepFor(absl::Seconds(GetDoubleTapInterval()) / 2);

  // Send Kana-key.
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);

  // Sleep less than DoubleTapInterval (sec)
  absl::SleepFor(absl::Seconds(GetDoubleTapInterval()) / 2);

  // Send Kana-key.
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Kana, controller_, mock_client_), YES);
}

TEST_F(MozcImkInputControllerTest, DoubleTapEisuCommitRawText) {
  // Send Eisu-key.
  // Because of special hack for Eisu/Kana keys, it returns YES.
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Eisu, controller_, mock_client_), YES);
  Mock::VerifyAndClearExpectations(mock_mozc_client_);

  // Sleep less than DoubleTapInterval (sec)
  absl::SleepFor(absl::Seconds(GetDoubleTapInterval()) / 2);

  // Send Eisu-key.
  EXPECT_CALL(*mock_mozc_client_,
              SendCommandWithContext(Type(commands::SessionCommand::COMMIT_RAW_TEXT), _, NotNull()))
      .WillOnce(Return(true));
  EXPECT_EQ(SendKeyEvent(kVK_JIS_Eisu, controller_, mock_client_), YES);
}

TEST_F(MozcImkInputControllerTest,
       ZenzContextPreflightAttachesRequestedPrecedingContext) {
  controller_.mode = commands::HIRAGANA;
  controller_.useZenzContextAcquisitionForTest = true;
  [mock_client_ setAttributedString:[[NSAttributedString alloc]
      initWithString:@"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"]];
  mock_client_.expectedRange = NSMakeRange(30, 0);

  commands::Output testOutput;
  testOutput.set_zenz_preceding_text_request_length(24);
  commands::Output sendOutput;
  sendOutput.set_consumed(true);
  commands::Context testContext;
  commands::Context sendContext;

  {
    InSequence sequence;
    EXPECT_CALL(*mock_mozc_client_,
                TestSendKeyWithContext(
                    HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
        .WillOnce(DoAll(SaveArg<1>(&testContext),
                        SetArgPointee<2>(testOutput), Return(true)));
    EXPECT_CALL(*mock_mozc_client_,
                SendKeyWithContext(
                    HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
        .WillOnce(DoAll(SaveArg<1>(&sendContext),
                        SetArgPointee<2>(sendOutput), Return(true)));
  }

  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));
  EXPECT_EQ(testContext.preceding_text(), "ABCDEFGHIJKLMNOPQRST");
  EXPECT_FALSE(testContext.has_zenz_preceding_text());

  EXPECT_EQ(sendContext.preceding_text(), "ABCDEFGHIJKLMNOPQRST");
  EXPECT_EQ(sendContext.zenz_preceding_text(),
            "6789ABCDEFGHIJKLMNOPQRST");
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 2);
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:10:20"], 1);
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:0:30"], 1);
}

TEST_F(MozcImkInputControllerTest,
       ZenzContextPreflightDoesNotReadWithoutRequest) {
  controller_.mode = commands::HIRAGANA;
  controller_.useZenzContextAcquisitionForTest = true;
  [mock_client_ setAttributedString:[[NSAttributedString alloc]
      initWithString:@"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"]];
  mock_client_.expectedRange = NSMakeRange(20, 0);

  commands::Output testOutput;
  commands::Output sendOutput;
  sendOutput.set_consumed(true);
  commands::Context sendContext;

  EXPECT_CALL(*mock_mozc_client_,
              TestSendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(testOutput), Return(true)));
  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&sendContext),
                      SetArgPointee<2>(sendOutput), Return(true)));

  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));
  EXPECT_FALSE(sendContext.has_zenz_preceding_text());
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 1);
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:0:20"], 1);
}

TEST_F(MozcImkInputControllerTest,
       ZenzContextPreflightFailureFallsBackToGenericSend) {
  controller_.mode = commands::HIRAGANA;
  controller_.useZenzContextAcquisitionForTest = true;
  [mock_client_ setAttributedString:[[NSAttributedString alloc]
      initWithString:@"abcdefghij"]];
  mock_client_.expectedRange = NSMakeRange(5, 0);

  commands::Output sendOutput;
  sendOutput.set_consumed(true);
  commands::Context sendContext;

  EXPECT_CALL(*mock_mozc_client_,
              TestSendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(Return(false));
  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&sendContext),
                      SetArgPointee<2>(sendOutput), Return(true)));

  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));
  EXPECT_EQ(sendContext.preceding_text(), "abcde");
  EXPECT_FALSE(sendContext.has_zenz_preceding_text());
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 1);
}

TEST_F(MozcImkInputControllerTest,
       LongDocumentStillAcquiresBoundedZenzContext) {
  controller_.mode = commands::HIRAGANA;
  controller_.useZenzContextAcquisitionForTest = true;
  controller_.secureEventInputStateForTest = 0;

  NSMutableString *document =
      [NSMutableString stringWithCapacity:1200];
  for (int i = 0; i < 1100; ++i) {
    [document appendString:@"L"];
  }
  for (int i = 0; i < 100; ++i) {
    [document appendString:@"R"];
  }

  [mock_client_ setAttributedString:[[NSAttributedString alloc]
      initWithString:document]];
  mock_client_.expectedRange = NSMakeRange(1100, 0);

  commands::Output testOutput;
  testOutput.set_zenz_preceding_text_request_length(4);

  commands::Output sendOutput;
  sendOutput.set_consumed(true);
  commands::Context testContext;
  commands::Context sendContext;

  EXPECT_CALL(*mock_mozc_client_,
              TestSendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&testContext),
                      SetArgPointee<2>(testOutput), Return(true)));
  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&sendContext),
                      SetArgPointee<2>(sendOutput), Return(true)));

  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));

  EXPECT_FALSE(testContext.has_preceding_text());
  EXPECT_FALSE(sendContext.has_preceding_text());

  EXPECT_EQ(sendContext.zenz_preceding_text(), "LLLL");

  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 1);
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:1091:9"], 1);
}

TEST_F(MozcImkInputControllerTest,
       SecureEventInputSuppressesAllSurroundingContext) {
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
              SendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&sendContext),
                      SetArgPointee<2>(sendOutput), Return(true)));

  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));

  ASSERT_TRUE(sendContext.has_input_field_type());
  EXPECT_EQ(sendContext.input_field_type(), commands::Context::PASSWORD);
  EXPECT_FALSE(sendContext.has_preceding_text());
  EXPECT_FALSE(sendContext.has_following_text());
  EXPECT_FALSE(sendContext.has_zenz_preceding_text());

  EXPECT_EQ([mock_client_ getCounter:"selectedRange"], 0);
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
}

TEST_F(MozcImkInputControllerTest,
       NonSecureOverridePreservesZenzContextPreflight) {
  controller_.mode = commands::HIRAGANA;
  controller_.useZenzContextAcquisitionForTest = true;
  controller_.secureEventInputStateForTest = 0;

  [mock_client_ setAttributedString:[[NSAttributedString alloc]
      initWithString:@"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"]];
  mock_client_.expectedRange = NSMakeRange(20, 0);

  commands::Output testOutput;
  testOutput.set_zenz_preceding_text_request_length(3);
  commands::Output sendOutput;
  sendOutput.set_consumed(true);
  commands::Context sendContext;

  EXPECT_CALL(*mock_mozc_client_,
              TestSendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SetArgPointee<2>(testOutput), Return(true)));
  EXPECT_CALL(*mock_mozc_client_,
              SendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&sendContext),
                      SetArgPointee<2>(sendOutput), Return(true)));

  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));

  EXPECT_FALSE(sendContext.has_input_field_type());
  EXPECT_EQ(sendContext.preceding_text(), "0123456789ABCDEFGHIJ");
  EXPECT_EQ(sendContext.zenz_preceding_text(), "HIJ");
}

TEST_F(MozcImkInputControllerTest,
       ZenzContextPreflightIsSkippedWhenFeatureGateIsDisabled) {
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
              SendKeyWithContext(
                  HasSpecialKey(commands::KeyEvent::TAB), _, NotNull()))
      .WillOnce(DoAll(SaveArg<1>(&sendContext),
                      SetArgPointee<2>(sendOutput), Return(true)));

  EXPECT_TRUE(SendKeyEvent(kVK_Tab, controller_, mock_client_));
  EXPECT_EQ(sendContext.preceding_text(), "abcde");
  EXPECT_FALSE(sendContext.has_zenz_preceding_text());
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 1);
}

TEST_F(MozcImkInputControllerTest,
       ZenzContextPrecedingReadDropsLeadingLowSurrogate) {
  const unichar characters[] = {'A', 0xD83D, 0xDE00, 'B', 'C'};
  NSString *nativeText = [NSString stringWithCharacters:characters length:5];
  [mock_client_ setAttributedString:[[NSAttributedString alloc]
      initWithString:nativeText]];
  mock_client_.expectedRange = NSMakeRange(5, 0);

  commands::Context context;
  EXPECT_TRUE([controller_ fillZenzPrecedingContext:&context
                                             client:(id)mock_client_
                                    precedingLength:1]);

  ASSERT_TRUE(context.has_zenz_preceding_text());
  EXPECT_EQ(context.zenz_preceding_text(), "C");
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:2:3"], 1);
}

TEST_F(MozcImkInputControllerTest,
       ZenzContextBoundarySetsExplicitEmptyWithoutNativeRead) {
  [mock_client_ setAttributedString:[[NSAttributedString alloc]
      initWithString:@"abcde"]];
  mock_client_.expectedRange = NSMakeRange(0, 0);

  commands::Context context;
  EXPECT_TRUE([controller_ fillZenzPrecedingContext:&context
                                             client:(id)mock_client_
                                    precedingLength:4]);
  EXPECT_TRUE(context.has_zenz_preceding_text());
  EXPECT_TRUE(context.zenz_preceding_text().empty());
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 0);
}

// A client that throws while the text is read gives no context, as for the
// Zenz reader, instead of the exception leaving the controller.
TEST_F(MozcImkInputControllerTest, fillSurroundingContextCatchesClientException) {
  [mock_client_ setAttributedString:[[NSAttributedString alloc] initWithString:@"abc"]];
  // A selection past the text: reading before it raises NSRangeException.
  mock_client_.expectedRange = NSMakeRange(10, 0);
  commands::Context context;
  context.set_preceding_text("stale");
  EXPECT_FALSE([controller_ fillSurroundingContext:&context client:(id)mock_client_]);
  EXPECT_FALSE(context.has_preceding_text());
  EXPECT_EQ([mock_client_ getCounter:"attributedSubstringFromRange:"], 1);
}

TEST_F(MozcImkInputControllerTest, fillSurroundingContext) {
  [mock_client_ setAttributedString:[[NSAttributedString alloc] initWithString:@"abcde"]];
  mock_client_.expectedRange = NSMakeRange(2, 1);
  commands::Context context;
  [controller_ fillSurroundingContext:&context client:(id)mock_client_];
  EXPECT_EQ(context.preceding_text(), "ab");
  EXPECT_EQ([mock_client_ getCounter:"selectedRange"], 1);
  EXPECT_EQ([mock_client_ getCounter:"markedRange"], 0);

  [mock_client_ setAttributedString:[[NSAttributedString alloc]
                                        initWithString:@"012345678901234567890abcde"]];

  mock_client_.expectedRange = NSMakeRange(1, 0);
  [controller_ fillSurroundingContext:&context client:(id)mock_client_];
  EXPECT_EQ(context.preceding_text(), "0");
  EXPECT_EQ([mock_client_ getCounter:"selectedRange"], 2);
  EXPECT_EQ([mock_client_ getCounter:"markedRange"], 0);

  mock_client_.expectedRange = NSMakeRange(22, 1);
  [controller_ fillSurroundingContext:&context client:(id)mock_client_];
  EXPECT_EQ(context.preceding_text(), "2345678901234567890a");
  EXPECT_EQ([mock_client_ getCounter:"selectedRange"], 3);
  EXPECT_EQ([mock_client_ getCounter:"markedRange"], 0);

  [mock_client_ setAttributedString:[[NSAttributedString alloc] initWithString:@"012abc345"]];
  commands::Preedit preedit;
  commands::Preedit::Segment *new_segment = preedit.add_segment();
  new_segment->set_annotation(commands::Preedit::Segment::HIGHLIGHT);
  new_segment->set_value("abc");
  new_segment->set_value_length(3);
  [controller_ updateComposedString:&preedit];
  mock_client_.expectedRange = NSMakeRange(3, 3);
  [controller_ fillSurroundingContext:&context client:(id)mock_client_];
  EXPECT_EQ(context.preceding_text(), "012");
  EXPECT_EQ([mock_client_ getCounter:"selectedRange"], 4);
  EXPECT_EQ([mock_client_ getCounter:"markedRange"], 0);
}

}  // namespace
}  // namespace mozc
