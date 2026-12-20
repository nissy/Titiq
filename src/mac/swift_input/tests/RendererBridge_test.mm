// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import <AppKit/AppKit.h>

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
@end

@implementation BridgeTestClient {
  NSMutableArray<NSString *> *_selected;
}
- (NSArray<NSString *> *)selected {
  return _selected ?: @[];
}
- (void)selectInputMode:(NSString *)identifier {
  if (!_selected) _selected = [NSMutableArray array];
  [_selected addObject:identifier];
}
- (NSDictionary *)attributesForCharacterIndex:(NSUInteger)index lineHeightRectangle:(NSRect *)rect {
  if (rect) *rect = NSMakeRect(100, 100, 10, 20);
  return @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(100, 500)]};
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

NSData *CandidateData(const std::string &first, const std::string &second,
                      mozc::commands::Category category = mozc::commands::CONVERSION) {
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
  const std::string bytes = output.SerializeAsString();
  return [NSData dataWithBytes:bytes.data() length:bytes.size()];
}

NSData *ReadingOnlyData() {
  Output output;
  output.set_live_conversion(true);
  const std::string bytes = output.SerializeAsString();
  return [NSData dataWithBytes:bytes.data() length:bytes.size()];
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

  bool Show(uint64_t list, NSData *data) {
    const bool accepted = [bridge_ show:data list:list edit:nil held:0 client:client_ suppressWindow:NO];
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
