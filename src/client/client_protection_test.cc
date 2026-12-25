// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// A field can become protected while the client waits for the converter. What
// was written as ordinary input then must not be sent as such (#478).

#include <functional>
#include <memory>
#include <string>
#include <utility>

#include "absl/strings/string_view.h"
#include "client/client.h"
#include "client/client_interface.h"
#include "client/converter_fake.h"
#include "protocol/commands.pb.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc::client {
namespace {

using commands::Context;
using commands::Input;
using commands::SessionCommand;

class Launcher final : public ServerLauncherInterface {
 public:
  Launcher(ConverterFake& converter, bool& is_protected, const bool& begins)
      : converter_(converter), protected_(is_protected), begins_(begins) {}
  bool StartServer(ClientInterface*) override {
    if (begins_) protected_ = true;
    converter_.Start();
    return true;
  }
  bool ForceTerminateServer(absl::string_view) override { return false; }
  bool WaitServer(uint32_t) override { return false; }
  void OnFatal(ServerErrorType) override {}
  std::string server_program() const override { return {}; }
  void set_suppress_error_dialog(bool) override {}

 private:
  ConverterFake& converter_;
  bool& protected_;
  const bool& begins_;
};

class ClientProtectionTest : public testing::TestWithTempUserProfile {
 protected:
  void SetUp() override {
    client_.SetIPCClientFactory(&converter_);
    client_.SetServerLauncher(
        std::make_unique<Launcher>(converter_, protected_, begins_));
    client_.SetProtectionProbe([this] { return protected_; });
  }

  static Context Ordinary() {
    Context context;
    context.set_preceding_text("before");
    context.set_zenz_preceding_text("long before");
    context.set_revision(7);
    return context;
  }

  bool Key(char code, const Context& context = Ordinary()) {
    commands::KeyEvent key;
    key.set_key_code(code);
    return client_.SendKeyWithContext(key, context, &out_);
  }

  bool Command(SessionCommand::CommandType type,
               const Context& context = Ordinary()) {
    SessionCommand command;
    command.set_type(type);
    if (type == SessionCommand::CONVERT_REVERSE) command.set_text("secret");
    return client_.SendCommandWithContext(command, context, &out_);
  }

  static bool IsPassword(const Input& input) {
    return input.context().input_field_type() == Context::PASSWORD;
  }

  ConverterFake converter_;
  bool protected_ = false;
  // The start of the converter takes long enough for the field to change.
  bool begins_ = false;
  Client client_;
  commands::Output out_;
};

TEST_F(ClientProtectionTest, WhatWaitedForTheStartIsSentAsAPassword) {
  begins_ = true;
  ASSERT_TRUE(Key('a'));
  const Input key = converter_.received.back();
  EXPECT_TRUE(IsPassword(key));
  EXPECT_FALSE(key.context().has_preceding_text());
  EXPECT_FALSE(key.context().has_zenz_preceding_text());
  EXPECT_EQ(key.context().revision(), 7);

  for (const auto type :
       {SessionCommand::SUBMIT, SessionCommand::APPLY_ZENZ_LIVE_CORRECTION,
        SessionCommand::SWITCH_COMPOSITION_MODE}) {
    SCOPED_TRACE(type);
    converter_.Stop();
    protected_ = false;
    ASSERT_TRUE(Command(type));
    EXPECT_TRUE(IsPassword(converter_.received.back()));
    EXPECT_EQ(converter_.received.back().context().preceding_text(), "");
  }
}

// Protection seen before the first send, or only before the second one.
TEST_F(ClientProtectionTest, EverySendLooksAgain) {
  ASSERT_TRUE(Command(SessionCommand::RESET_CONTEXT));
  converter_.on_input = [&](const Input& input) {
    if (input.type() != Input::SEND_KEY || input.key().key_code() != 'b')
      return;
    converter_.on_input = nullptr;
    converter_.Stop();
    protected_ = true;
  };
  ASSERT_TRUE(Key('b'));
  EXPECT_EQ(converter_.received.back().key().key_code(), 'b');
  EXPECT_TRUE(IsPassword(converter_.received.back()));
  EXPECT_EQ(converter_.sessions.begin()->second.text, "b");
}

// The same with a word that is being typed: it cannot be read again, and
// neither it nor the key goes out once more.
TEST_F(ClientProtectionTest, ProtectionInTheMiddleOfASendEndsTheWord) {
  ASSERT_TRUE(Command(SessionCommand::RESET_CONTEXT));
  ASSERT_TRUE(Key('a'));
  converter_.received.clear();
  int sent = 0;
  converter_.on_input = [&](const Input& input) {
    if (input.type() != Input::SEND_KEY) return;
    if (++sent > 1) return;
    converter_.Stop();
    protected_ = true;
  };
  EXPECT_FALSE(Key('b'));
  EXPECT_EQ(out_.error_code(), commands::Output::RESTORE_FAILED);
  EXPECT_EQ(sent, 1);
  for (const Input& input : converter_.received) {
    if (input.type() == Input::SEND_KEY) {
      EXPECT_NE(input.key().key_code(), 'a');
    }
  }
}

// The selected text and the request for text never go out, and the edit that
// is being typed is still there for the next key.
TEST_F(ClientProtectionTest, SelectedTextIsWithheldAndTheEditStays) {
  for (const bool probe : {false, true}) {
    SCOPED_TRACE(probe);
    protected_ = begins_ = false;
    ASSERT_TRUE(Command(SessionCommand::RESET_CONTEXT));
    ASSERT_TRUE(Key('a'));
    converter_.Stop();
    begins_ = true;
    if (probe) {
      commands::KeyEvent key;
      key.set_key_code('x');
      EXPECT_FALSE(client_.TestSendKeyWithContext(key, Ordinary(), &out_));
    } else {
      EXPECT_FALSE(Command(SessionCommand::CONVERT_REVERSE));
    }
    EXPECT_EQ(out_.error_code(), commands::Output::SESSION_FAILURE);
    for (const Input& input : converter_.received) {
      EXPECT_FALSE(input.command().has_text());
      EXPECT_NE(input.type(), Input::TEST_SEND_KEY);
    }
    protected_ = false;
    ASSERT_TRUE(Key('b'));
    EXPECT_EQ(out_.preedit().segment(0).value(), "ab");
  }
}

// A caller that knew about the protection decided itself what to send. Some
// callers send commands without a mark, and that stays as it is: the converter
// reads the same as from a client that never asks.
TEST_F(ClientProtectionTest, ProtectedFromTheStartIsSentAsWritten) {
  Context password;
  password.set_input_field_type(Context::PASSWORD);
  const auto type_everything = [&](bool asks) {
    protected_ = true;
    client_.Reset();
    client_.SetProtectionProbe(
        asks ? std::function<bool()>([this] { return protected_; }) : nullptr);
    converter_.Start();
    Command(SessionCommand::RESET_CONTEXT, Context());
    converter_.received.clear();
    for (const bool stopped : {false, true}) {
      for (const Context& context : {Ordinary(), password, Context()}) {
        for (const auto type :
             {SessionCommand::SUBMIT, SessionCommand::SWITCH_COMPOSITION_MODE,
              SessionCommand::PREPARE_UNDO, SessionCommand::UNDO,
              SessionCommand::CONVERT_REVERSE,
              SessionCommand::APPLY_ZENZ_LIVE_CORRECTION}) {
          if (stopped) converter_.Stop();
          EXPECT_TRUE(Command(type, context)) << type;
        }
        if (stopped) converter_.Stop();
        EXPECT_TRUE(Key('a', context));
        Command(SessionCommand::SUBMIT, context);
      }
    }
    std::string sent;
    for (Input input : converter_.received) {
      input.clear_id();
      sent += input.SerializeAsString();
    }
    return sent;
  };
  type_everything(false);  // The first run starts without a history.
  const std::string sent = type_everything(false);
  EXPECT_FALSE(sent.empty());
  EXPECT_EQ(type_everything(true), sent);
}

// A lost session is given its edit again from what was typed before. None of
// that goes out once the field is protected, whenever that began (#542).
TEST_F(ClientProtectionTest, NothingTypedBeforeIsReplayedUnderProtection) {
  enum Begins { kBefore, kAtTheStart, kInTheReplay };
  for (const Begins begins : {kBefore, kAtTheStart, kInTheReplay}) {
    for (const bool marked : {true, false}) {
      SCOPED_TRACE(begins);
      SCOPED_TRACE(marked);
      protected_ = begins_ = false;
      converter_.on_input = nullptr;
      ASSERT_TRUE(Command(SessionCommand::RESET_CONTEXT));
      ASSERT_TRUE(Command(SessionCommand::SWITCH_COMPOSITION_MODE));
      if (marked) {
        ASSERT_TRUE(Key('a'));
        ASSERT_TRUE(Key('b'));
      }
      converter_.Stop();
      converter_.received.clear();
      protected_ = begins == kBefore;
      begins_ = begins == kAtTheStart;
      if (begins == kInTheReplay) {
        converter_.on_input = [&](const Input& input) {
          if (input.type() == Input::SEND_KEY ||
              input.command().type() ==
                  SessionCommand::SWITCH_COMPOSITION_MODE) {
            protected_ = true;
          }
        };
      }
      Context password;
      password.set_input_field_type(Context::PASSWORD);
      const bool sent = Key('c', begins == kBefore ? password : Ordinary());
      EXPECT_EQ(sent, !marked);
      if (marked) {
        EXPECT_EQ(out_.error_code(), commands::Output::RESTORE_FAILED);
      }
      bool first = true;
      for (const Input& input : converter_.received) {
        if (IsPassword(input)) continue;
        // The one during which it began.
        if (begins == kInTheReplay && input.has_context() &&
            std::exchange(first, false)) {
          continue;
        }
        EXPECT_NE(input.type(), Input::SEND_KEY);
        EXPECT_FALSE(input.context().has_preceding_text());
      }
      protected_ = false;
      converter_.on_input = nullptr;
      ASSERT_TRUE(Key('d'));
      EXPECT_EQ(out_.preedit().segment(0).value(), marked ? "d" : "cd");
    }
  }
}

TEST_F(ClientProtectionTest, AResetCarriesNoTextAndStaysAReset) {
  ASSERT_TRUE(Key('a'));
  converter_.Stop();
  begins_ = true;
  ASSERT_TRUE(Command(SessionCommand::RESET_CONTEXT, Context()));
  EXPECT_FALSE(IsPassword(converter_.received.back()));
}

}  // namespace
}  // namespace mozc::client
