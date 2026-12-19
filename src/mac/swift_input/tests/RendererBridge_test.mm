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
@end

@implementation BridgeTestClient
- (NSDictionary *)attributesForCharacterIndex:(NSUInteger)index lineHeightRectangle:(NSRect *)rect {
  if (rect) *rect = NSMakeRect(100, 100, 10, 20);
  return @{@"IMKBaseline" : [NSValue valueWithPoint:NSMakePoint(100, 500)]};
}
@end

@interface BridgeTestSink : NSObject <TitiqRendererSink>
@end

@implementation BridgeTestSink
- (void)receiveList:(uint64_t)list action:(TitiqRowAction)action
           category:(TitiqCandidateCategory)category
         identifier:(int32_t)identifier value:(NSString *)value client:(id)client {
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

NSData *CandidateData(const std::string &first, const std::string &second) {
  Output output;
  auto *window = output.mutable_candidate_window();
  window->set_category(mozc::commands::CONVERSION);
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
// The menu's identifiers name the bridge's own modes (#356). A Roman request
// is half ASCII, never direct input, which shares its identifier.
TEST(RendererBridgeModeTest, IdentifiersNameTheModes) {
  const std::pair<NSString *, TitiqInputMode> modes[] = {
      {@"com.apple.inputmethod.Roman", TitiqInputModeHalfASCII},
      {@"com.apple.inputmethod.Japanese", TitiqInputModeHiragana},
      {@"com.apple.inputmethod.Japanese.Katakana", TitiqInputModeFullKatakana},
      {@"com.apple.inputmethod.Japanese.HalfWidthKana", TitiqInputModeHalfKatakana},
      {@"com.apple.inputmethod.Japanese.FullWidthRoman", TitiqInputModeFullASCII},
  };
  for (const auto &[identifier, mode] : modes) {
    NSNumber *got = [TitiqRendererBridge modeForIdentifier:identifier];
    ASSERT_TRUE(got != nil) << identifier.UTF8String;
    EXPECT_EQ(static_cast<TitiqInputMode>(got.intValue), mode) << identifier.UTF8String;
  }
  EXPECT_EQ([TitiqRendererBridge modeForIdentifier:@"com.apple.inputmethod.Other"], nil);
  EXPECT_EQ([TitiqRendererBridge modeForIdentifier:@3], nil);
}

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
