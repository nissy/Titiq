// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import <AppKit/AppKit.h>
#import <InputMethodKit/InputMethodKit.h>

#include <functional>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#import "mac/renderer_receiver.h"
#import "mac/swift_input/BridgeTypes.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "protocol/renderer_command.pb.h"
#include "renderer/renderer_interface.h"
#include "testing/gunit.h"

// #238: what RendererBridge sends, with the renderer process replaced. No
// IMK process or window takes part; the client answers only line positions.

using mozc::commands::Output;
using mozc::commands::RendererCommand;

// The bridge builds a reply only for a tool result, which these tests never
// send; MozcBridge.mm, which defines it, would bring the conversion client.
@implementation TitiqKeyReply
- (instancetype)initWithOutput:(const Output &)output sent:(BOOL)sent {
  return [super init];
}
@end

@interface BridgeTestClient : NSObject
// The input modes the bridge selected, in order.
@property(nonatomic, readonly) NSArray<NSString *> *selected;
@property(nonatomic) NSRect line;
@property(nonatomic, strong) NSValue *baseline;
@property(nonatomic, strong) NSNumber *horizontal;
@property(nonatomic, copy) void (^onPositionRead)(void);
@property(nonatomic, readonly) NSMutableArray<NSNumber *> *indices;
@property(nonatomic) NSRange markedRange;
@property(nonatomic) NSUInteger wrapAt;
@property(nonatomic, readonly) NSMutableArray<NSValue *> *ranges;
@end

@implementation BridgeTestClient {
  NSMutableArray<NSString *> *_selected;
}
- (instancetype)init {
  self = [super init];
  if (self) {
    _line = NSMakeRect(100, 100, 10, 20);
    _baseline = [NSValue valueWithPoint:NSMakePoint(100, 500)];
    _indices = [NSMutableArray array];
    _ranges = [NSMutableArray array];
  }
  return self;
}
- (NSArray<NSString *> *)selected {
  return _selected ?: @[];
}
- (void)selectInputMode:(NSString *)identifier {
  if (!_selected) _selected = [NSMutableArray array];
  [_selected addObject:identifier];
}
- (NSDictionary *)attributesForCharacterIndex:(NSUInteger)index lineHeightRectangle:(NSRect *)rect {
  [_indices addObject:@(index)];
  if (rect) *rect = _line;
  NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
  if (_baseline) attributes[@"IMKBaseline"] = _baseline;
  if (_horizontal) attributes[IMKTextOrientationName] = _horizontal;
  void (^during)(void) = self.onPositionRead;
  self.onPositionRead = nil;
  if (during) during();
  return attributes;
}
- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actual {
  [_ranges addObject:[NSValue valueWithRange:range]];
  const bool wrapped = _wrapAt && range.location >= _wrapAt;
  if (_wrapAt && !wrapped) range.length = MIN(range.length, _wrapAt - range.location);
  if (actual) *actual = range;
  return NSMakeRect(60, wrapped ? 60 : 80, 10 * range.length, 16);
}
@end

@interface BridgeTestSink : NSObject <TitiqRendererSink>
// The candidate actions the bridge passed on.
@property(nonatomic, readonly) std::vector<TitiqCandidateAction *> &actions;
@end

@implementation BridgeTestSink {
  std::vector<TitiqCandidateAction *> _actions;
}
- (std::vector<TitiqCandidateAction *> &)actions {
  return _actions;
}
- (void)receiveCandidate:(TitiqCandidateAction *)action client:(id)client {
  _actions.push_back(action);
}
- (void)receiveToolResult:(TitiqKeyReply *)reply client:(id)client {
}
@end

namespace {

// Records each command; `accept` decides what ExecCommand answers, and
// `during` runs inside the call, as a reentrant event would.
class FakeRenderer : public mozc::renderer::RendererInterface {
 public:
  struct State {
    std::vector<RendererCommand> commands;
    bool accept = true;
    std::function<void(const RendererCommand &)> during;
  };
  explicit FakeRenderer(std::shared_ptr<State> state) : state_(std::move(state)) {}
  bool Activate() override { return true; }
  bool IsAvailable() const override { return true; }
  bool ExecCommand(const RendererCommand &command) override {
    state_->commands.push_back(command);
    if (auto during = std::move(state_->during)) {
      state_->during = nullptr;
      during(command);
    }
    return state_->accept;
  }

 private:
  std::shared_ptr<State> state_;
};

NSData *Encoded(const Output &output) {
  const std::string bytes = output.SerializeAsString();
  return [NSData dataWithBytes:bytes.data() length:bytes.size()];
}

Output Candidates(const std::string &first, const std::string &second,
                  mozc::commands::Category category) {
  Output output;
  auto *window = output.mutable_candidate_window();
  window->set_category(category);
  window->set_position(0);
  window->set_size(2);
  int id = 0;
  for (const auto &value : {first, second}) {
    auto *row = window->add_candidate();
    row->set_index(id);
    row->set_id(id);
    row->set_value(value);
    ++id;
  }
  return output;
}

NSData *CandidateData(const std::string &first, const std::string &second,
                      mozc::commands::Category category = mozc::commands::CONVERSION) {
  return Encoded(Candidates(first, second, category));
}

void AddSegment(Output &output, const char *key, const char *value, uint32_t length) {
  auto *preedit = output.mutable_preedit();
  auto *part = preedit->add_segment();
  part->set_annotation(mozc::commands::Preedit::Segment::UNDERLINE);
  part->set_key(key);
  part->set_value(value);
  part->set_value_length(length);
  preedit->set_cursor(preedit->cursor() + length);
}

NSData *ReadingOnlyData() {
  Output output;
  output.set_live_conversion(true);
  return Encoded(output);
}

// show: schedules the display on the main queue. A marker queued after it
// runs once everything before it ran; the time is only a failure limit.
void Drain() {
  __block bool done = false;
  dispatch_async(dispatch_get_main_queue(), ^{
    done = true;
  });
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:5];
  while (!done && limit.timeIntervalSinceNow > 0) {
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:limit];
  }
  EXPECT_TRUE(done) << "the main queue did not drain";
}

class RendererBridgeTest : public ::testing::Test {
 protected:
  void SetUp() override {
    receiver_ = [[RendererReceiver alloc] init];
    [TitiqRendererBridge setReceiver:receiver_];
    sink_ = [[BridgeTestSink alloc] init];
    bridge_ = [[TitiqRendererBridge alloc] initWithSink:sink_];
    client_ = [[BridgeTestClient alloc] init];
    id client = client_;
    bridge_.owner = ^BOOL(id value) { return value == client; };
    state_ = std::make_shared<FakeRenderer::State>();
    [bridge_ setRenderer:std::make_unique<FakeRenderer>(state_)];
    ASSERT_TRUE([bridge_ bind:client_ japaneseLayout:NO]);
  }

  bool Show(uint64_t list, NSData *data, NSNumber *edit = nil, BOOL suppress = NO) {
    const bool accepted = [bridge_ show:data list:list edit:edit held:0 client:client_ suppressWindow:suppress];
    Drain();
    return accepted;
  }

  int Hides() const {
    int count = 0;
    for (const auto &command : state_->commands) count += command.visible() ? 0 : 1;
    return count;
  }

  std::string LastSessionID() const {
    for (auto it = state_->commands.rbegin(); it != state_->commands.rend(); ++it) {
      if (it->visible() && it->output().has_candidate_window()) {
        return it->output().candidate_window().mac_input_session_id();
      }
    }
    return "";
  }

  RendererReceiver *receiver_;
  BridgeTestSink *sink_;
  TitiqRendererBridge *bridge_;
  BridgeTestClient *client_;
  std::shared_ptr<FakeRenderer::State> state_;
};

// #226, old 2395 and 2415. A missing baseline can use the line, but a
// failed query after leaving cannot reuse a previous field's position.
TEST_F(RendererBridgeTest, TheHostLineBelongsOnlyToTheCurrentField) {
  NSScreen *screen = NSScreen.screens.firstObject;
  ASSERT_TRUE(screen != nil);
  client_.line = NSMakeRect(46, 30, 1, 12);
  client_.baseline = nil;
  NSData *data = CandidateData("候補", "公募");
  ASSERT_TRUE(Show(1, data));
  ASSERT_EQ(state_->commands.size(), 1u);
  const auto &box = state_->commands.back().preedit_rectangle();
  EXPECT_EQ(box.left(), 46);
  EXPECT_EQ(box.bottom(), NSMaxY(screen.frame) - 30);
  [bridge_ deactivate:client_];
  ASSERT_TRUE([bridge_ bind:client_ japaneseLayout:NO]);
  client_.onPositionRead = ^{
    [NSException raise:NSInternalInconsistencyException format:@"no cursor position"];
  };
  ASSERT_TRUE(Show(2, data));
  EXPECT_EQ(client_.indices.count, 2u);
  ASSERT_EQ(state_->commands.size(), 2u);
  EXPECT_FALSE(state_->commands.back().visible());
  client_.baseline = [NSValue valueWithPoint:NSMakePoint(80, 500)];
  ASSERT_TRUE(Show(3, data));
  ASSERT_EQ(state_->commands.size(), 3u);
  EXPECT_EQ(state_->commands.back().preedit_rectangle().left(), 80);
}

// #226, old 2426 and 2516. Act from inside the position request, before
// the old line is returned. Inspect every command, not just the last one.
TEST_F(RendererBridgeTest, ChangesDuringPositionReadRetireTheOldList) {
  enum Change { kLeave, kHide, kReplace, kOtherField };
  for (Change change : {kLeave, kHide, kReplace, kOtherField}) {
    SCOPED_TRACE(change);
    BridgeTestClient *client = client_;
    TitiqRendererBridge *bridge = bridge_;
    bridge.owner = ^BOOL(id target) { return target == client; };
    ASSERT_TRUE([bridge bind:client japaneseLayout:NO]);
    client.baseline = [NSValue valueWithPoint:NSMakePoint(50, 500)];
    BridgeTestClient *other = [[BridgeTestClient alloc] init];
    __weak BridgeTestClient *weakClient = client;
    client.onPositionRead = ^{
      BridgeTestClient *original = weakClient;
      if (change == kLeave) {
        [bridge deactivate:original];
      } else if (change == kHide) {
        EXPECT_TRUE([bridge hide:1 edit:nil client:original]);
      } else {
        if (change == kOtherField) {
          bridge.owner = ^BOOL(id target) { return target == other; };
          EXPECT_TRUE([bridge bind:other japaneseLayout:NO]);
          [bridge deactivate:original];  // A late notification from the old field.
        } else {
          original.baseline = [NSValue valueWithPoint:NSMakePoint(80, 500)];
        }
        BridgeTestClient *target = change == kOtherField ? other : original;
        EXPECT_TRUE([bridge show:CandidateData("新規", "新しい") list:2 edit:nil held:0
                          client:target suppressWindow:NO]);
      }
    };
    state_->commands.clear();
    ASSERT_TRUE(Show(1, CandidateData("最初", "初め")));
    Drain();  // The replacement request is queued after the first marker.
    ASSERT_TRUE(client.onPositionRead == nil);
    if (change == kReplace || change == kOtherField) {
      ASSERT_EQ(state_->commands.size(), 1u);
      const auto &command = state_->commands.back();
      ASSERT_TRUE(command.visible());
      ASSERT_EQ(command.output().candidate_window().candidate_size(), 2);
      EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "新規");
      EXPECT_EQ(command.preedit_rectangle().left(), change == kReplace ? 80 : 100);
      if (change == kOtherField) {
        // Old 2169: delayed redraw and hide for A cannot retire B's rows.
        const auto session = LastSessionID();
        ASSERT_FALSE(session.empty());
        EXPECT_FALSE(Show(3, CandidateData("最初", "初め")));
        EXPECT_FALSE([bridge hide:2 edit:nil client:client]);
        EXPECT_EQ(state_->commands.size(), 1u);
        EXPECT_EQ(LastSessionID(), session);
      }
      [bridge deactivate:(change == kOtherField ? other : client)];
    } else {
      // With nothing previously visible, withdrawing sends no hide (#238).
      EXPECT_TRUE(state_->commands.empty());
    }
  }
}

// #226, old 1341, 1628 and 2224. The field can finish its mark while
// being queried for a line. A valid line alone cannot keep a list visible.
TEST_F(RendererBridgeTest, TheMarkMustStillExistAfterMeasuringTheLine) {
  Output output = Candidates("今日", "京", mozc::commands::CONVERSION);
  AddSegment(output, "きょう", "きょう", 3);
  client_.markedRange = NSMakeRange(1, 3);
  ASSERT_TRUE(Show(1, Encoded(output), @1));
  ASSERT_FALSE(LastSessionID().empty());
  __weak BridgeTestClient *field = client_;
  client_.onPositionRead = ^{ field.markedRange = NSMakeRange(NSNotFound, 0); };
  ASSERT_TRUE(Show(1, Encoded(output), @1));
  EXPECT_TRUE(client_.onPositionRead == nil);
  ASSERT_EQ(state_->commands.size(), 2u);
  EXPECT_FALSE(state_->commands.back().visible());

  client_.markedRange = NSMakeRange(1, 3);
  ASSERT_TRUE([bridge_ show:Encoded(output) list:2 edit:@2 held:0 client:client_ suppressWindow:NO]);
  [bridge_ deactivate:client_];
  ASSERT_TRUE([bridge_ bind:client_ japaneseLayout:NO]);
  client_.baseline = [NSValue valueWithPoint:NSMakePoint(70, 500)];
  ASSERT_TRUE(Show(3, Encoded(output), @3));
  ASSERT_EQ(state_->commands.size(), 3u);
  EXPECT_EQ(state_->commands.back().preedit_rectangle().left(), 70);
  EXPECT_EQ(client_.indices.count, 3u);
}

// #226, old 2614–2750. These are the renderer inputs after the Swift
// presentation decision. The live reading has its own position even when
// the suggestion rows are withheld.
TEST_F(RendererBridgeTest, SuppressingSuggestionsPreservesOnlyThePreLiveReading) {
  Output output = Candidates("ありがとう", "明日", mozc::commands::SUGGESTION);
  ASSERT_TRUE(Show(1, Encoded(output)));
  ASSERT_FALSE(state_->commands.empty());
  EXPECT_TRUE(state_->commands.back().output().has_candidate_window());
  const NSUInteger reads = client_.indices.count;
  EXPECT_FALSE(Show(2, nil, @1, YES));
  EXPECT_EQ(client_.indices.count, reads);
  EXPECT_FALSE(state_->commands.back().visible());

  output.set_pre_live_conversion_reading(true);
  AddSegment(output, "あ", "あ", 1);
  client_.markedRange = NSMakeRange(20, 1);
  ASSERT_TRUE(Show(3, Encoded(output), @1, YES));
  ASSERT_EQ(state_->commands.size(), 3u);
  const auto &reading = state_->commands.back();
  EXPECT_TRUE(reading.visible());
  EXPECT_TRUE(reading.output().pre_live_conversion_reading());
  EXPECT_FALSE(reading.output().live_conversion());
  EXPECT_FALSE(reading.output().has_candidate_window());
  EXPECT_TRUE(reading.has_ruby_preedit_rectangle());
  EXPECT_EQ(client_.indices.count, reads + 1);
  EXPECT_EQ(client_.indices.lastObject.integerValue, 0);

  output.clear_pre_live_conversion_reading();
  auto *window = output.mutable_candidate_window();
  for (const auto category : {mozc::commands::CONVERSION, mozc::commands::PREDICTION}) {
    window->set_category(category);
    for (int focus = 0; focus < 2; ++focus) {
      window->set_focused_index(focus);
      ASSERT_TRUE(Show(4, Encoded(output), @1));
      const auto &shown = state_->commands.back();
      ASSERT_TRUE(shown.visible());
      const auto &rows = shown.output().candidate_window();
      ASSERT_EQ(rows.candidate_size(), 2);
      EXPECT_EQ(rows.category(), category);
      EXPECT_EQ(rows.focused_index(), focus);
      EXPECT_EQ(rows.candidate(focus).value(), focus ? "明日" : "ありがとう");
    }
  }
}

// #226, old 2792. The prefix is three UTF-16 units, including the emoji.
// A wrapped correction uses the final character of the word on the new line.
TEST_F(RendererBridgeTest, OnlyTheActiveCorrectionAsksForTheWordsRectangle) {
  ASSERT_TRUE(NSScreen.screens.firstObject != nil);
  Output output;
  output.set_live_conversion(true);
  AddSegment(output, "📅の", "📅の", 2);
  AddSegment(output, "ふいんき", "雰囲気", 3);
  client_.markedRange = NSMakeRange(20, 6);
  NSValue *word = [NSValue valueWithRange:NSMakeRange(23, 3)];
  NSValue *tail = [NSValue valueWithRange:NSMakeRange(25, 1)];
  ASSERT_TRUE(Show(1, Encoded(output), @1));
  ASSERT_EQ(state_->commands.size(), 1u);
  EXPECT_FALSE([client_.ranges containsObject:word]);
  EXPECT_FALSE(state_->commands.back().has_correction_rectangle());

  auto *part = output.mutable_preedit()->mutable_segment(1);
  part->set_corrected_reading("ふんいき");
  part->set_reading_correction_type(mozc::commands::SPELLING_CORRECTION);
  ASSERT_TRUE(Show(2, Encoded(output), @1));
  ASSERT_EQ(state_->commands.size(), 2u);
  ASSERT_TRUE([client_.ranges containsObject:word]);
  ASSERT_TRUE(state_->commands.back().has_correction_rectangle());
  const int top = state_->commands.back().correction_rectangle().top();
  [client_.ranges removeAllObjects];
  client_.wrapAt = 24;
  client_.onPositionRead = ^{
    [NSException raise:NSInternalInconsistencyException format:@"layout in progress"];
  };
  ASSERT_TRUE(Show(3, Encoded(output), @1));
  ASSERT_EQ(state_->commands.size(), 3u);
  const auto &pending = state_->commands.back();
  EXPECT_TRUE(pending.visible());
  EXPECT_TRUE(pending.has_preedit_rectangle());
  EXPECT_FALSE(pending.has_ruby_preedit_rectangle());
  EXPECT_FALSE(pending.has_correction_rectangle());
  EXPECT_FALSE(pending.has_conversion_status_preedit_bounds());
  EXPECT_EQ(client_.ranges.count, 0u);

  ASSERT_TRUE(Show(4, Encoded(output), @1));
  ASSERT_EQ(state_->commands.size(), 4u);
  EXPECT_TRUE([client_.ranges containsObject:word]);
  EXPECT_TRUE([client_.ranges containsObject:tail]);
  EXPECT_EQ(state_->commands.back().correction_rectangle().top(), top + 20);
  [client_.ranges removeAllObjects];
  AddSegment(output, "を", "を", 1);
  client_.markedRange = NSMakeRange(20, 7);
  ASSERT_TRUE(Show(5, Encoded(output), @1));
  ASSERT_EQ(state_->commands.size(), 5u);
  EXPECT_FALSE([client_.ranges containsObject:word]);
  EXPECT_FALSE([client_.ranges containsObject:tail]);
  EXPECT_FALSE(state_->commands.back().has_correction_rectangle());
}

// #226, old 2851, 2885 and 2954. Start the reading at index zero even
// with a two-character reading of one displayed character.
TEST_F(RendererBridgeTest, ReadingAndCandidatesUseTheirOwnLinePositions) {
  Output reading;
  reading.set_live_conversion(true);
  AddSegment(reading, "あい", "愛", 1);
  reading.mutable_preedit()->set_cursor(2);
  client_.markedRange = NSMakeRange(20, 1);
  client_.line = NSMakeRect(50, 50, 1, 10);
  client_.baseline = [NSValue valueWithPoint:NSMakePoint(50, 718)];
  ASSERT_TRUE(Show(1, Encoded(reading), @1));
  ASSERT_EQ(state_->commands.size(), 1u);
  EXPECT_EQ(state_->commands.back().output().preedit().cursor(), 2u);
  EXPECT_TRUE([client_.indices isEqualToArray:@[ @0 ]]);
  client_.baseline = [NSValue valueWithPoint:NSMakePoint(90, 698)];
  ASSERT_TRUE(Show(2, Encoded(reading), @1));
  ASSERT_EQ(state_->commands.size(), 2u);
  const auto &retained = state_->commands.back().preedit_rectangle();
  EXPECT_EQ(retained.left(), 50);
  EXPECT_EQ(retained.right(), 51);
  EXPECT_EQ(retained.bottom(), 698);

  Output mixed = Candidates("候補表示", "候補", mozc::commands::SUGGESTION);
  mixed.mutable_candidate_window()->set_position(1);
  mixed.set_live_conversion(true);
  AddSegment(mixed, "こうほひょうじ", "候補表示", 4);
  client_.markedRange = NSMakeRange(20, 4);
  [client_.indices removeAllObjects];
  __weak BridgeTestClient *field = client_;
  client_.onPositionRead = ^{ field.baseline = [NSValue valueWithPoint:NSMakePoint(40, 718)]; };
  ASSERT_TRUE(Show(3, Encoded(mixed), @2));
  ASSERT_EQ(state_->commands.size(), 3u);
  EXPECT_TRUE(([client_.indices isEqualToArray:@[ @1, @0 ]]));
  const auto &command = state_->commands.back();
  EXPECT_EQ(command.preedit_rectangle().left(), 90);
  EXPECT_EQ(command.preedit_rectangle().top(), 688);
  EXPECT_EQ(command.ruby_preedit_rectangle().left(), 40);
  EXPECT_EQ(command.ruby_preedit_rectangle().top(), 708);
}

// #226, old 2989, 3043 and 3080. A line's shape must not invent or
// override the orientation supplied by the field.
TEST_F(RendererBridgeTest, DirectionFollowsTheFieldForThisEdit) {
  client_.line = NSMakeRect(0, 0, 40, 10);
  int edit = 0;
  for (id orientation in @[ @NO, @YES, NSNull.null ]) {
    client_.horizontal = orientation == NSNull.null ? nil : orientation;
    ++edit;
    ASSERT_TRUE(Show(edit, CandidateData("候補", "公募"), @(edit)));
    ASSERT_EQ(state_->commands.size(), static_cast<size_t>(edit));
    const auto &target = state_->commands.back().application_info().composition_target();
    EXPECT_EQ(target.has_vertical_writing(), client_.horizontal != nil);
    EXPECT_EQ(target.vertical_writing(), edit == 1);
    EXPECT_EQ([bridge_ verticalForEdit:@(edit)], edit == 1);
    EXPECT_FALSE([bridge_ verticalForEdit:@(edit + 1)]);
  }
}

// Old 3637. The remaining clause keeps its direction even with the list
// hidden. A full commit ends that edit (ReplyTests and ToolAndDisplayTests).
TEST_F(RendererBridgeTest, DirectionLastsOnlyWhileAClauseRemains) {
  client_.horizontal = @NO;
  ASSERT_TRUE(Show(1, CandidateData("日本", "二本"), @1));
  ASSERT_TRUE([bridge_ hide:1 edit:@1 client:client_]);
  EXPECT_TRUE([bridge_ verticalForEdit:@1]);
  client_.horizontal = nil;
  ASSERT_TRUE(Show(2, CandidateData("語", "後"), @1));
  ASSERT_TRUE(state_->commands.back().visible());
  EXPECT_TRUE(state_->commands.back().application_info().composition_target().vertical_writing());
  ASSERT_TRUE([bridge_ hide:2 edit:nil client:client_]);
  EXPECT_FALSE([bridge_ verticalForEdit:@1]);
  EXPECT_FALSE(state_->commands.back().visible());
}

// B1: only a redraw of the issued list keeps the session UUID that names its
// rows; a new list, even with the same rows, gets a new one.
TEST_F(RendererBridgeTest, OnlyARedrawOfTheIssuedListKeepsItsRows) {
  ASSERT_TRUE(Show(1, CandidateData("今日", "京")));
  const std::string first = LastSessionID();
  ASSERT_FALSE(first.empty());
  ASSERT_TRUE(Show(1, CandidateData("今日", "京")));
  EXPECT_EQ(LastSessionID(), first);
  ASSERT_TRUE(Show(2, CandidateData("今日", "京")));
  const std::string second = LastSessionID();
  EXPECT_NE(second, first);
  // B2: an output without rows retires the rows, so the next list is new
  // even under the same number.
  ASSERT_TRUE(Show(2, ReadingOnlyData()));
  ASSERT_TRUE(Show(2, CandidateData("今日", "京")));
  EXPECT_NE(LastSessionID(), second);
}

// The bridge's own modes and the menu's identifiers, each direction on its
// own (#356). A Roman request is half ASCII, never direct input, which
// shares its identifier.
TEST_F(RendererBridgeTest, ModesAndIdentifiersAreNamedEachWay) {
  const std::pair<TitiqInputMode, NSString *> shown[] = {
      {TitiqInputModeDirect, @"com.apple.inputmethod.Roman"},
      {TitiqInputModeHalfASCII, @"com.apple.inputmethod.Roman"},
      {TitiqInputModeHiragana, @"com.apple.inputmethod.Japanese"},
      {TitiqInputModeFullKatakana, @"com.apple.inputmethod.Japanese.Katakana"},
      {TitiqInputModeHalfKatakana, @"com.apple.inputmethod.Japanese.HalfWidthKana"},
      {TitiqInputModeFullASCII, @"com.apple.inputmethod.Japanese.FullWidthRoman"},
  };
  for (const auto &[mode, identifier] : shown) {
    ASSERT_TRUE([bridge_ selectMode:mode client:client_]) << mode;
    EXPECT_TRUE([client_.selected.lastObject isEqualToString:identifier])
        << mode << " " << client_.selected.lastObject.UTF8String;
  }
  for (const auto &[mode, identifier] : shown) {
    if (mode == TitiqInputModeDirect) continue;
    TitiqInputMode got = TitiqInputModeDirect;
    ASSERT_TRUE([TitiqRendererBridge mode:&got forIdentifier:identifier]) << identifier.UTF8String;
    EXPECT_EQ(got, mode) << identifier.UTF8String;
  }
  TitiqInputMode got = TitiqInputModeHiragana;
  EXPECT_FALSE([TitiqRendererBridge mode:&got forIdentifier:@"com.apple.inputmethod.Other"]);
  EXPECT_FALSE([TitiqRendererBridge mode:&got forIdentifier:@3]);
}

// A row the person acts on carries its list, what was done, its category by
// name (#356), and the row itself.
TEST_F(RendererBridgeTest, ClickedRowsCarryTheirListAndCategoryByName) {
  const std::pair<mozc::commands::Category, TitiqCandidateCategory> categories[] = {
      {mozc::commands::CONVERSION, TitiqCandidateCategoryConversion},
      {mozc::commands::PREDICTION, TitiqCandidateCategoryPrediction},
      {mozc::commands::SUGGESTION, TitiqCandidateCategorySuggestion},
      {mozc::commands::TRANSLITERATION, TitiqCandidateCategoryTransliteration},
      {mozc::commands::USAGE, TitiqCandidateCategoryUsage},
  };
  uint64_t list = 1;
  for (const auto &[category, expected] : categories) {
    ASSERT_TRUE(Show(list, CandidateData("今日", "京", category)));
    mozc::commands::SessionCommand click;
    click.set_type(mozc::commands::SessionCommand::HIGHLIGHT_CANDIDATE);
    click.set_candidate_category(category);
    click.set_id(1);
    click.set_text("京");
    sink_.actions.clear();
    // As the renderer's receiver delivers a click.
    [static_cast<id<ControllerCallback>>(bridge_) sendCommand:click];
    ASSERT_EQ(sink_.actions.size(), 1u) << category;
    TitiqCandidateAction *action = sink_.actions.front();
    EXPECT_EQ(action.category, expected) << category;
    EXPECT_EQ(action.list, list) << category;
    EXPECT_EQ(action.kind, TitiqRowActionHighlight) << category;
    EXPECT_EQ(action.identifier, 1) << category;
    EXPECT_TRUE([action.value isEqualToString:@"京"]) << category;
    ++list;
  }
}

// A click passes on the row of the list on screen, and nothing else: here
// another row's text, a kind this list's clicks never have, and the rows of
// the list before.
TEST_F(RendererBridgeTest, AClickNamesARowOfTheListOnScreen) {
  ASSERT_TRUE(Show(7, CandidateData("今日", "京")));
  mozc::commands::SessionCommand click;
  click.set_type(mozc::commands::SessionCommand::SELECT_CANDIDATE);
  click.set_candidate_category(mozc::commands::CONVERSION);
  click.set_id(1);
  click.set_text("京");
  const id<ControllerCallback> renderer = static_cast<id<ControllerCallback>>(bridge_);
  [renderer sendCommand:click];
  ASSERT_EQ(sink_.actions.size(), 1u);
  TitiqCandidateAction *action = sink_.actions.front();
  EXPECT_EQ(action.list, 7u);
  EXPECT_EQ(action.kind, TitiqRowActionSelect);
  EXPECT_EQ(action.category, TitiqCandidateCategoryConversion);
  EXPECT_EQ(action.identifier, 1);
  EXPECT_TRUE([action.value isEqualToString:@"京"]);

  sink_.actions.clear();
  auto other = click;
  other.set_text("今日");
  [renderer sendCommand:other];
  other = click;
  other.set_type(mozc::commands::SessionCommand::SUBMIT_CANDIDATE);
  [renderer sendCommand:other];
  ASSERT_TRUE(Show(8, CandidateData("明日", "朝")));
  [renderer sendCommand:click];
  EXPECT_TRUE(sink_.actions.empty());
}

// B3: a hide the renderer did not accept is sent again by the next withdraw.
TEST_F(RendererBridgeTest, FailedHideIsSentAgain) {
  ASSERT_TRUE(Show(1, CandidateData("今日", "京")));
  state_->accept = false;
  EXPECT_FALSE([bridge_ hide:1 edit:nil client:client_]);
  EXPECT_EQ(Hides(), 1);
  state_->accept = true;
  EXPECT_TRUE([bridge_ hide:0 edit:nil client:client_]);
  EXPECT_EQ(Hides(), 2);
  // Once accepted, nothing needs hiding.
  EXPECT_TRUE([bridge_ hide:0 edit:nil client:client_]);
  EXPECT_EQ(Hides(), 2);
}

// B4: a display that starts while a hide is being sent is not marked hidden
// by that older hide, so a later withdraw still hides it.
TEST_F(RendererBridgeTest, HideInFlightDoesNotForgetANewDisplay) {
  ASSERT_TRUE(Show(1, CandidateData("今日", "京")));
  TitiqRendererBridge *bridge = bridge_;
  id client = client_;
  // The new display is drawn before the hide returns, as when the renderer
  // connection lets the run loop turn.
  state_->during = [bridge, client](const RendererCommand &) {
    [bridge show:CandidateData("明日", "朝") list:2 edit:nil held:0 client:client suppressWindow:NO];
    Drain();
  };
  EXPECT_TRUE([bridge_ hide:1 edit:nil client:client_]);
  ASSERT_EQ(Hides(), 1);
  ASSERT_TRUE(state_->commands.back().visible());
  EXPECT_TRUE([bridge_ hide:2 edit:nil client:client_]);
  EXPECT_EQ(Hides(), 2);
}

// B4: a display scheduled before a withdraw never draws after it.
TEST_F(RendererBridgeTest, WithdrawCancelsAScheduledDisplay) {
  ASSERT_TRUE(Show(1, CandidateData("今日", "京")));
  const size_t before = state_->commands.size();
  ASSERT_TRUE([bridge_ show:CandidateData("明日", "朝") list:2 edit:nil held:0 client:client_
             suppressWindow:NO]);
  EXPECT_TRUE([bridge_ hide:2 edit:nil client:client_]);
  Drain();
  ASSERT_EQ(state_->commands.size(), before + 1);
  EXPECT_FALSE(state_->commands.back().visible());
}

}  // namespace
