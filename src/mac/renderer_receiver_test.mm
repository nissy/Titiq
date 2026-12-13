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

#import "mac/renderer_receiver.h"

#include <string>

#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "testing/gunit.h"

class RendererReceiverTest : public testing::Test {
 protected:
  using Command = mozc::commands::SessionCommand;

  void SetUp() override {
    // Initialize RendererReceiver with init rather than initWithName.
    // This is because the test does not use renderer_connection_.
    _receiver = [[RendererReceiver alloc] init];
  }

  Command Click() {
    mozc::commands::CandidateWindow window;
    [_receiver bindCandidateWindow:&window];
    Command click;
    click.set_type(Command::SELECT_CANDIDATE);
    click.set_id(7);
    click.set_text("今日");
    click.set_mac_input_session_id(window.mac_input_session_id());
    return click;
  }

  void Send(const Command &command) {
    const std::string bytes = command.SerializeAsString();
    [_receiver sendData:[NSData dataWithBytes:bytes.data() length:bytes.size()]];
  }

  RendererReceiver *_receiver;
};

@interface MockController : NSObject <ControllerCallback> {
  int _numSendCommand;
  mozc::commands::SessionCommand _receivedSessionCommand;
  int _numOutputResult;
  mozc::commands::Output _receivedOutput;
}
@property(readonly) int numSendCommand;
@property(readonly) mozc::commands::SessionCommand receivedSessionCommand;
@property(readonly) int numOutputResult;
@property(readonly) mozc::commands::Output receivedOutput;
@end

@implementation MockController

- (void)sendCommand:(const mozc::commands::SessionCommand &)command {
  _receivedSessionCommand = command;
  ++_numSendCommand;
}

- (void)outputResult:(const mozc::commands::Output &)output {
  _receivedOutput = output;
  ++_numOutputResult;
}
@end

TEST_F(RendererReceiverTest, OnlyMatchingClicksReachTheControllerWithoutTheirSessionID) {
  MockController *controller = [[MockController alloc] init];
  _receiver.currentController = controller;
  Command click = Click();
  ASSERT_FALSE(click.mac_input_session_id().empty());
  Command invalid = click;
  invalid.clear_mac_input_session_id();
  Send(invalid);
  invalid.set_mac_input_session_id("");
  Send(invalid);
  invalid = click;
  invalid.mutable_mac_input_session_id()->back() ^= 1;
  Send(invalid);
  // Even a matching ID must not survive a failed parse.
  const std::string malformed = click.SerializeAsString() + '\x80';
  [_receiver sendData:[NSData dataWithBytes:malformed.data() length:malformed.size()]];
  EXPECT_EQ(controller.numSendCommand, 0);

  Send(click);
  EXPECT_EQ(controller.numSendCommand, 1);
  click.clear_mac_input_session_id();
  EXPECT_FALSE(controller.receivedSessionCommand.has_mac_input_session_id());
  EXPECT_TRUE(controller.receivedSessionCommand.SerializeAsString() == click.SerializeAsString());
}

TEST_F(RendererReceiverTest, ClicksExpireOnLeavingEvenWhenReturningToTheSameController) {
  MockController *first = [[MockController alloc] init];
  MockController *second = [[MockController alloc] init];
  _receiver.currentController = first;
  const Command original = Click();
  _receiver.currentController = first;  // A redraw does not end the activation.
  Send(original);
  EXPECT_EQ(first.numSendCommand, 1);

  _receiver.currentController = second;
  Send(original);
  const Command other = Click();
  _receiver.currentController = first;
  Send(original);
  Send(other);
  EXPECT_EQ(first.numSendCommand, 1);
  EXPECT_EQ(second.numSendCommand, 0);

  const Command resumed = Click();
  _receiver.currentController = nil;
  Send(resumed);
  _receiver.currentController = first;
  Send(resumed);
  EXPECT_EQ(first.numSendCommand, 1);
  Send(Click());
  EXPECT_EQ(first.numSendCommand, 2);
}

TEST_F(RendererReceiverTest, RebindsEveryNestedListOnRedisplay) {
  MockController *controller = [[MockController alloc] init];
  mozc::commands::CandidateWindow window;
  window.mutable_sub_candidate_window()->mutable_sub_candidate_window();
  _receiver.currentController = controller;
  [_receiver bindCandidateWindow:&window];
  const std::string original = window.mac_input_session_id();
  ASSERT_FALSE(original.empty());
  EXPECT_TRUE(window.sub_candidate_window().sub_candidate_window().mac_input_session_id() ==
              original);
  _receiver.currentController = nil;
  _receiver.currentController = controller;
  [_receiver bindCandidateWindow:&window];
  EXPECT_FALSE(window.mac_input_session_id().empty());
  EXPECT_TRUE(window.mac_input_session_id() != original);
  const auto &child = window.sub_candidate_window();
  EXPECT_TRUE(child.mac_input_session_id() == window.mac_input_session_id());
  EXPECT_TRUE(child.sub_candidate_window().mac_input_session_id() == window.mac_input_session_id());
  EXPECT_EQ(_receiver.currentController, controller);
}

TEST_F(RendererReceiverTest, outputResult) {
  MockController *controller = [[MockController alloc] init];
  [_receiver setCurrentController:controller];

  mozc::commands::Output output;
  output.Clear();
  output.mutable_result()->set_type(mozc::commands::Result::STRING);
  output.mutable_result()->set_key("foobar");
  output.mutable_result()->set_value("baz");

  std::string outputData = output.SerializeAsString();
  [_receiver outputResult:[NSData dataWithBytes:outputData.data() length:outputData.size()]];
  EXPECT_EQ(controller.numOutputResult, 1);
  EXPECT_EQ(controller.receivedOutput.DebugString(), output.DebugString());
}
