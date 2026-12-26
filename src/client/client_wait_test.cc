// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// What a client that was told how long it may wait does when the converter
// stops, does not start or does not answer (#478).

#include <algorithm>
#include <cstdint>
#include <fstream>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/strings/str_split.h"
#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "base/version.h"
#include "client/client.h"
#include "client/client_interface.h"
#include "client/converter_fake.h"
#include "client/start_record.h"
#include "client/wait_limits.h"
#include "ipc/ipc.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc::client {
namespace {

using commands::Input;
using commands::Output;
using commands::SessionCommand;

// Too late for what is brief. A key can end an edit and begin a new one.
constexpr absl::Duration kTardy = absl::Milliseconds(240);
static_assert(kBriefWait < kTardy);

// The system as the test sets it up, shared by every client.
struct World {
  ConverterFake converter;
  bool is_protected = false;
  bool refuses = false;
  bool crashes_at_start = false;
  // From the request until it answers. A process exists at once.
  absl::Duration start_takes = absl::Milliseconds(500);
  std::optional<absl::Time> ready_at;

  int requests = 0;
  int looks = 0;
  int classic_starts = 0;
  bool classic_start_works = true;
  // What the start above brings is no newer, or the old one does not end.
  bool stays_old = false;
  bool cannot_end = false;
  int terminated = 0;
  absl::Duration waited = absl::ZeroDuration();
  std::vector<ServerLauncherInterface::ServerErrorType> reports;
  // Runs after each tenth of a second of a wait.
  std::function<void()> each_step;

  bool Settle() {
    if (ready_at && converter.now >= *ready_at) {
      ready_at.reset();
      if (!crashes_at_start) converter.running = true;
    }
    return converter.running;
  }
  void Stop() {
    ready_at.reset();
    converter.Stop();
  }
};

class Launcher final : public ServerLauncherInterface {
 public:
  explicit Launcher(World& world) : world_(world) {}

  ConverterSeen LookAtConverter() override {
    ++world_.looks;
    world_.Settle();
    ConverterSeen seen;
    const bool exists = world_.converter.running || world_.ready_at.has_value();
    seen.state = exists ? ConverterSeen::kRunning : ConverterSeen::kNotRunning;
    if (exists) seen.pid = world_.converter.pid;
    seen.announced = world_.converter.running;
    seen.other_protocol =
        exists && world_.converter.protocol != IPC_PROTOCOL_VERSION;
    return seen;
  }

  std::optional<uint32_t> RequestStart() override {
    ++world_.requests;
    if (world_.refuses) return std::nullopt;
    if (!world_.converter.running && !world_.ready_at) {
      ++world_.converter.pid;
      if (!world_.stays_old) {
        world_.converter.product = Version::GetMozcVersion();
        world_.converter.protocol = IPC_PROTOCOL_VERSION;
      }
      world_.ready_at = world_.converter.now + world_.start_takes;
    }
    return world_.converter.pid;
  }

  ConverterWait WaitUntilReady(
      const ClientInterface&, uint32_t pid, absl::Duration limit,
      const std::function<bool()>& is_protected) override {
    absl::Time& now = world_.converter.now;
    const absl::Time end = now + limit;
    while (true) {
      const bool starting = world_.ready_at.has_value();
      if (world_.Settle() && !Late())
        return {ConverterWait::kReady, world_.converter.pid};
      if (starting && !world_.ready_at && !world_.converter.running) {
        return {ConverterWait::kEnded};
      }
      if (now >= end) return {ConverterWait::kTimeout};
      if (is_protected()) return {ConverterWait::kProtected};
      absl::Duration step = std::min(end - now, absl::Milliseconds(100));
      if (world_.ready_at) step = std::min(step, *world_.ready_at - now);
      now += step;
      world_.waited += step;
      if (world_.each_step) world_.each_step();
    }
  }

  bool StartServer(ClientInterface*) override {
    ++world_.classic_starts;
    if (!world_.classic_start_works) return false;
    if (!world_.stays_old) {
      world_.converter.product = Version::GetMozcVersion();
      world_.converter.protocol = IPC_PROTOCOL_VERSION;
    }
    world_.converter.Start();
    return true;
  }
  bool ForceTerminateServer(absl::string_view) override {
    ++world_.terminated;
    if (world_.cannot_end) return false;
    world_.Stop();
    return true;
  }
  // Ten seconds is what the real one waits at most.
  bool WaitServer(uint32_t) override {
    if (world_.converter.running) world_.converter.now += absl::Seconds(10);
    return !world_.converter.running;
  }
  void OnFatal(ServerErrorType type) override {
    world_.reports.push_back(type);
  }
  std::string server_program() const override { return {}; }
  void set_suppress_error_dialog(bool) override {}

 private:
  bool Late() const {
    return world_.converter.delay &&
           world_.converter.delay(Input()) > kLookWait;
  }
  World& world_;
};

class ClientWaitTest : public testing::TestWithTempUserProfile {
 protected:
  void SetUp() override {
    StartRecord::Get().ResetForTesting();
    SetUptimeForTesting([this] { return world_.converter.now; });
    client_ = MakeClient();
  }
  void TearDown() override {
    client_.reset();
    StartRecord::Get().ResetForTesting();
    SetUptimeForTesting(nullptr);
  }

  std::unique_ptr<Client> MakeClient() {
    auto client = std::make_unique<Client>();
    client->SetIPCClientFactory(&world_.converter);
    client->SetServerLauncher(std::make_unique<Launcher>(world_));
    client->SetProtectionProbe([this] { return world_.is_protected; });
    return client;
  }

  absl::Time& now() { return world_.converter.now; }

  void StartOld(bool other_protocol) {
    world_.converter.Start();
    if (other_protocol) {
      world_.converter.protocol = IPC_PROTOCOL_VERSION - 1;
    } else {
      world_.converter.product = "0.0.0.0";
    }
  }

  void Allow(Patience::Answer answer, bool typed = false,
             bool replaces = true) {
    world_.Settle();
    client_->SetPatience(
        {.answer = answer,
         .deadline = ConverterTime::Now() +
                     (answer == Patience::kWait ? kKeyWait : kBriefWait),
         .full = answer == Patience::kWait,
         .typed = typed,
         .replaces = replaces});
  }

  bool SendKey(char code) {
    commands::KeyEvent key;
    key.set_key_code(code);
    out_.Clear();
    return client_->SendKeyWithContext(key, commands::Context(), &out_);
  }
  bool Send(SessionCommand::CommandType type) {
    SessionCommand command;
    command.set_type(type);
    if (type == SessionCommand::SWITCH_COMPOSITION_MODE) {
      command.set_composition_mode(commands::HALF_ASCII);
    }
    out_.Clear();
    return client_->SendCommandWithContext(command, commands::Context(), &out_);
  }

  // One event each.
  bool Type(char code) {
    Allow(Patience::kWait, /*typed=*/true);
    return SendKey(code);
  }
  bool Ask(char code = '\0') {
    Allow(Patience::kAsk, /*typed=*/true);
    return SendKey(code);
  }
  bool Leave(SessionCommand::CommandType type) {
    Allow(Patience::kLeave);
    return Send(type);
  }
  bool ReadConfig() {
    Allow(Patience::kLeave);
    config::Config config;
    return client_->GetConfig(&config);
  }

  std::string Text() const {
    std::string text;
    for (const auto& segment : out_.preedit().segment())
      text += segment.value();
    return text;
  }
  absl::Duration Took(const std::function<void()>& action) {
    const absl::Time start = now();
    action();
    return now() - start;
  }

  World world_;
  std::unique_ptr<Client> client_;
  Output out_;
};

TEST_F(ClientWaitTest, AKeyStartsTheConverterAndContinuesTheEdit) {
  ASSERT_TRUE(Type('a'));
  EXPECT_EQ(world_.requests, 1);
  EXPECT_EQ(world_.waited, world_.start_takes);
  world_.Stop();
  now() += absl::Minutes(1);
  ASSERT_TRUE(Type('b'));
  EXPECT_EQ(Text(), "ab");
  EXPECT_EQ(world_.requests, 2);
  EXPECT_TRUE(world_.reports.empty());
}

// The rows of the table of keys that follow each other in one place.
TEST_F(ClientWaitTest, OnlyTheFirstKeyWaitsLong) {
  world_.refuses = true;
  for (int i = 0; i < 10; ++i) {
    EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('a')); }), absl::ZeroDuration());
  }
  EXPECT_EQ(world_.requests, 1);
  EXPECT_EQ(world_.reports.size(), 1);

  now() += kRetryInterval - absl::Seconds(1);
  Type('a');
  EXPECT_EQ(world_.requests, 1);
  now() += absl::Seconds(1);
  Type('a');
  EXPECT_EQ(world_.requests, 2);
  EXPECT_EQ(world_.reports.size(), 1);
}

TEST_F(ClientWaitTest, AStartThatNeverEndsIsWaitedForOnce) {
  const auto ten = [&] {
    for (int i = 0; i < 10; ++i) EXPECT_FALSE(Type('a'));
  };
  world_.start_takes = absl::InfiniteDuration();
  EXPECT_EQ(Took(ten), kKeyWait);
  // It may only be slow.
  EXPECT_TRUE(world_.reports.empty());
  EXPECT_TRUE(client_->MayAnswerLater());
  now() += kStartWait - kKeyWait - absl::Seconds(1);
  EXPECT_EQ(Took(ten), absl::ZeroDuration());
  EXPECT_TRUE(client_->MayAnswerLater());
  now() += absl::Seconds(1);
  EXPECT_EQ(Took(ten), absl::ZeroDuration());
  EXPECT_FALSE(client_->MayAnswerLater());
  EXPECT_EQ(world_.reports.size(), 1);
  EXPECT_EQ(world_.requests, 1);

  now() += kRetryInterval;
  EXPECT_EQ(Took(ten), kKeyWait);
  EXPECT_FALSE(client_->MayAnswerLater());
  EXPECT_EQ(world_.requests, 2);
  EXPECT_EQ(world_.reports.size(), 1);

  // Another field knows all of it.
  std::unique_ptr<Client> first = std::exchange(client_, MakeClient());
  EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('a')); }), absl::ZeroDuration());
  EXPECT_EQ(world_.requests, 2);
}

// Before it answered, or after it answered something: one more is requested,
// and the second time in a row it failed.
TEST_F(ClientWaitTest, AStartThatComesToNothingIsMadeOnceMore) {
  for (const bool answers : {false, true}) {
    SCOPED_TRACE(answers);
    StartRecord::Get().ResetForTesting();
    world_.Stop();
    world_.requests = 0;
    world_.reports.clear();
    client_ = MakeClient();
    for (int start = 1; start <= 2; ++start) {
      EXPECT_FALSE(Ask());
      EXPECT_EQ(world_.requests, start);
      if (answers) {
        now() += absl::Seconds(2);
        EXPECT_TRUE(ReadConfig());
      }
      EXPECT_TRUE(client_->MayAnswerLater());
      world_.Stop();
    }
    EXPECT_FALSE(Type('a'));
    EXPECT_FALSE(client_->MayAnswerLater());
    EXPECT_EQ(world_.requests, 2);
    EXPECT_EQ(world_.reports.size(), 1);
  }
}

// What is held for it is sent without a wait. Its answers alone do not end a
// row of failures, only what the user sees of them.
TEST_F(ClientWaitTest, OnlyWhatIsShownOfAHeldEditEndsTheRow) {
  const auto send = [&] {
    client_->SetPatience({.answer = Patience::kAsk,
                          .deadline = ConverterTime::Now() + kKeyWait,
                          .full = true});
    return SendKey('a');
  };
  for (const bool shown : {false, true}) {
    SCOPED_TRACE(shown);
    StartRecord::Get().ResetForTesting();
    world_.Stop();
    client_ = MakeClient();
    for (int i = 0; i < 2; ++i) {
      EXPECT_FALSE(send());
      now() += absl::Seconds(2);
      EXPECT_TRUE(send());
      if (shown) client_->HeldEditShown();
      world_.Stop();
    }
    send();
    EXPECT_EQ(client_->MayAnswerLater(), shown);
  }
}

TEST_F(ClientWaitTest, FiveFailuresMakeThePauseLong) {
  world_.refuses = true;
  for (int i = 1; i <= kFailuresBeforeLongInterval; ++i) {
    Type('a');
    EXPECT_EQ(world_.requests, i);
    now() += kRetryInterval;
  }
  now() += kLongRetryInterval - kRetryInterval - absl::Seconds(1);
  Type('a');
  EXPECT_EQ(world_.requests, kFailuresBeforeLongInterval);
  now() += absl::Seconds(1);
  Type('a');
  EXPECT_EQ(world_.requests, kFailuresBeforeLongInterval + 1);
  EXPECT_EQ(world_.reports.size(), 1);

  world_.refuses = false;
  now() += kLongRetryInterval;
  world_.start_takes = absl::Milliseconds(500);
  EXPECT_TRUE(Type('a'));
  // A row begins again only after a key was answered.
  world_.Stop();
  world_.refuses = true;
  EXPECT_FALSE(Type('b'));
  EXPECT_EQ(world_.reports.size(), 2);
}

// The converter ran, answered the settings only, and then stopped.
TEST_F(ClientWaitTest, OneThatOnlyGaveTheSettingsIsWaitedForInFull) {
  world_.converter.Start();
  ASSERT_TRUE(ReadConfig());
  world_.Stop();
  EXPECT_EQ(Took([&] { EXPECT_TRUE(Type('a')); }), world_.start_takes);

  for (const auto ran : {absl::Seconds(1), kSteadyRun}) {
    StartRecord::Get().ResetForTesting();
    world_.Stop();
    client_ = MakeClient();
    ASSERT_FALSE(Ask());
    now() += world_.start_takes;
    ASSERT_TRUE(ReadConfig());
    now() += ran;
    world_.Stop();
    EXPECT_EQ(Took([&] { EXPECT_TRUE(Type('a')); }), world_.start_takes);
  }
}

TEST_F(ClientWaitTest, OnlyAnAnsweredKeyEndsTheRow) {
  const std::function<void()> others[] = {
      [&] { EXPECT_TRUE(ReadConfig()); },
      [&] { EXPECT_TRUE(Leave(SessionCommand::RESET_CONTEXT)); },
      [&] { EXPECT_TRUE(Leave(SessionCommand::SWITCH_COMPOSITION_MODE)); },
      [&] {
        Allow(Patience::kWait);
        EXPECT_TRUE(Send(SessionCommand::SELECT_CANDIDATE));
      },
  };
  for (const auto& other : others) {
    StartRecord::Get().ResetForTesting();
    world_.Stop();
    client_ = MakeClient();
    world_.reports.clear();
    world_.refuses = true;
    EXPECT_FALSE(Type('a'));
    world_.refuses = false;
    now() += kRetryInterval;
    EXPECT_FALSE(Ask());
    now() += absl::Seconds(2);
    ASSERT_TRUE(ReadConfig());
    other();
    // Ended right after it began: the row goes on, and nothing is requested.
    world_.Stop();
    const int requests = world_.requests;
    EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('a')); }), absl::ZeroDuration());
    EXPECT_EQ(world_.requests, requests);
    EXPECT_EQ(world_.reports.size(), 1);
    // A steady run only gives the next start its time again.
    now() += kRetryInterval;
    EXPECT_FALSE(Ask());
    now() += absl::Seconds(2);
    ASSERT_TRUE(ReadConfig());
    now() += kSteadyRun;
    world_.Stop();
    world_.start_takes = absl::InfiniteDuration();
    EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('a')); }), kKeyWait);
    EXPECT_EQ(world_.reports.size(), 1);
    world_.start_takes = absl::Milliseconds(500);
  }
}

TEST_F(ClientWaitTest, AStartThatEndsLateIsFoundByTheNextKey) {
  world_.start_takes = kKeyWait + absl::Seconds(4);
  EXPECT_FALSE(Type('a'));
  now() += absl::Seconds(4);
  EXPECT_EQ(Took([&] { EXPECT_TRUE(Type('b')); }), absl::ZeroDuration());
  EXPECT_EQ(world_.requests, 1);
}

TEST_F(ClientWaitTest, AskingNeverWaitsAndRequestsOnce) {
  world_.start_takes = absl::Seconds(6);
  EXPECT_EQ(Took([&] {
              for (int i = 0; i < 10; ++i) EXPECT_FALSE(Ask());
            }),
            absl::ZeroDuration());
  EXPECT_EQ(world_.requests, 1);
  now() += absl::Milliseconds(5500);
  EXPECT_EQ(Took([&] { EXPECT_TRUE(Type('a')); }), absl::Milliseconds(500));
  EXPECT_EQ(world_.requests, 1);
}

TEST_F(ClientWaitTest, OneBudgetForAllOfAKey) {
  ASSERT_TRUE(Type('a'));
  world_.Stop();
  now() += absl::Minutes(1);
  world_.converter.delay = [](const Input&) { return kKeyWait / 5; };
  // Each answer arrives in time, but not all of them.
  world_.converter.on_input = nullptr;
  Allow(Patience::kWait, true);
  const auto delay = world_.converter.delay;
  world_.converter.delay = nullptr;
  ASSERT_TRUE(client_->EnsureConnection());
  world_.converter.delay = delay;
  EXPECT_FALSE(SendKey('b'));
  for (size_t i = 0; i < world_.converter.timeouts.size(); ++i) {
    EXPECT_LE(world_.converter.timeouts[i], kKeyWait);
  }
  EXPECT_EQ(out_.error_code(), Output::RESTORE_FAILED);
  // It was slow after a start, which is not being stuck.
  EXPECT_FALSE(StartRecord::Get().IsStuck());
  world_.converter.delay = nullptr;
  EXPECT_EQ(Took([&] { EXPECT_TRUE(Type('c')); }), absl::ZeroDuration());
}

// What the application takes between two requests of one event is not the
// converter's.
TEST_F(ClientWaitTest, ASlowApplicationTakesNoneOfTheTime) {
  const absl::Duration slow = kKeyWait + absl::Seconds(5);
  for (const auto command :
       {SessionCommand::SWITCH_COMPOSITION_MODE, SessionCommand::SUBMIT,
        SessionCommand::RESET_CONTEXT}) {
    SCOPED_TRACE(command);
    ASSERT_TRUE(Type('a'));
    Allow(Patience::kLeave);
    now() += slow;
    const absl::Duration answer = kBriefWait * 0.6;
    world_.converter.delay = [answer](const Input&) { return answer; };
    EXPECT_TRUE(Send(command));
    EXPECT_EQ(world_.converter.timeouts.back(), kBriefWait);
    // Its own time counts, however long the application takes again.
    now() += slow;
    const absl::Duration left = kBriefWait - answer;
    EXPECT_EQ(Took([&] { Send(SessionCommand::SWITCH_COMPOSITION_MODE); }),
              left);
    EXPECT_EQ(world_.converter.timeouts.back(), left);
    world_.converter.delay = nullptr;
  }
  Allow(Patience::kWait, true);
  now() += slow;
  EXPECT_TRUE(SendKey('b'));
  // The same for a start.
  world_.Stop();
  now() += absl::Minutes(1);
  Allow(Patience::kWait, true);
  now() += slow;
  EXPECT_EQ(Took([&] { EXPECT_TRUE(SendKey('c')); }), world_.start_takes);
}

// A key in the middle of an event with less time left it: that it ran out
// says nothing about the converter.
TEST_F(ClientWaitTest, ACutShortTimeoutMarksAndShowsNothing) {
  const auto interrupt = [&](char code) {
    client_->SetPatience({.answer = Patience::kWait,
                          .deadline = ConverterTime::Now() + kBriefWait,
                          .cut_short = true,
                          .typed = true});
    return SendKey(code);
  };
  ASSERT_TRUE(Type('a'));
  world_.converter.delay = [](const Input&) { return kTardy; };
  world_.converter.acts_late = false;
  EXPECT_EQ(Took([&] { EXPECT_FALSE(interrupt('b')); }), kBriefWait);
  EXPECT_FALSE(StartRecord::Get().IsStuck());
  EXPECT_TRUE(world_.reports.empty());
  // The next one has its own time.
  EXPECT_TRUE(Type('c'));
  world_.converter.delay = nullptr;

  const int requests = world_.requests;
  world_.Stop();
  now() += absl::Minutes(1);
  world_.start_takes = kBriefWait * 2;
  EXPECT_EQ(Took([&] { EXPECT_FALSE(interrupt('d')); }), kBriefWait);
  EXPECT_TRUE(world_.reports.empty());
  EXPECT_TRUE(Type('e'));
  EXPECT_EQ(world_.requests, requests + 1);

  // The start was in time and the answer was not: no failure either.
  world_.Stop();
  now() += absl::Minutes(1);
  world_.start_takes = absl::Milliseconds(100);
  world_.converter.on_input = [&](const Input&) {
    world_.converter.delay = [](const Input&) { return kTardy; };
  };
  EXPECT_FALSE(interrupt('f'));
  EXPECT_TRUE(world_.reports.empty());
  EXPECT_FALSE(StartRecord::Get().TakeReport());
}

// Each input has a client of its own, and all of them meet the same converter.
TEST_F(ClientWaitTest, EveryClientKnowsAStuckConverter) {
  ASSERT_TRUE(Type('a'));
  world_.converter.delay = [](const Input&) { return absl::Hours(1); };
  EXPECT_FALSE(Type('b'));
  EXPECT_FALSE(StartRecord::Get().IsStuck());
  now() += kLookInterval;
  EXPECT_EQ(Took([&] {
              for (int i = 0; i < 5; ++i) {
                client_ = MakeClient();
                EXPECT_FALSE(ReadConfig());
              }
            }),
            kLookWait);
  now() += kStartWait;
  EXPECT_EQ(Took([&] { EXPECT_FALSE(ReadConfig()); }), kLookWait);
  EXPECT_TRUE(StartRecord::Get().IsStuck());
  world_.converter.delay = nullptr;
  now() += kLookInterval;
  client_ = MakeClient();
  EXPECT_TRUE(ReadConfig());
  EXPECT_FALSE(StartRecord::Get().IsStuck());
}

TEST_F(ClientWaitTest, ABriefTimeoutDoesNotShortenTheNextKey) {
  const std::function<void()> brief[] = {
      [&] { EXPECT_FALSE(Leave(SessionCommand::SWITCH_COMPOSITION_MODE)); },
      [&] { EXPECT_FALSE(Leave(SessionCommand::SUBMIT)); },
      [&] { EXPECT_FALSE(Leave(SessionCommand::APPLY_ZENZ_LIVE_CORRECTION)); },
      [&] { EXPECT_FALSE(ReadConfig()); },
      [&] { EXPECT_TRUE(Leave(SessionCommand::RESET_CONTEXT)); },
  };
  for (const auto& operation : brief) {
    ASSERT_TRUE(Type('a'));
    world_.converter.delay = [](const Input&) { return kTardy; };
    world_.converter.acts_late = false;
    EXPECT_EQ(Took(operation), kBriefWait);
    EXPECT_TRUE(world_.reports.empty());
    EXPECT_FALSE(StartRecord::Get().IsStuck());
    bool first = true;
    world_.converter.delay = [&](const Input&) {
      return std::exchange(first, false) ? kTardy : kGlance;
    };
    EXPECT_GE(Took([&] { EXPECT_TRUE(Type('b')); }), kTardy);
    world_.converter.delay = nullptr;
    ASSERT_TRUE(Leave(SessionCommand::RESET_CONTEXT));
  }
}

TEST_F(ClientWaitTest, ASilentConverterIsOnlyLookedAt) {
  ASSERT_TRUE(Type('a'));
  world_.converter.delay = [](const Input&) { return absl::Hours(1); };
  world_.converter.acts_late = false;
  EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('b')); }), kKeyWait);
  EXPECT_TRUE(world_.reports.empty());
  EXPECT_TRUE(client_->MayAnswerLater());
  const int requests = world_.requests;
  EXPECT_EQ(Took([&] {
              for (int i = 0; i < 10; ++i) EXPECT_FALSE(Type('c'));
            }),
            kLookWait);
  now() += kLookInterval;
  EXPECT_EQ(Took([&] {
              EXPECT_FALSE(ReadConfig());
              EXPECT_FALSE(client_->EnsureConnection());
            }),
            kLookWait);
  EXPECT_EQ(world_.requests, requests);
  EXPECT_TRUE(world_.reports.empty());

  // Now it is stuck, and the next key says so.
  now() += kStartWait;
  EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('c')); }), kLookWait);
  EXPECT_FALSE(client_->MayAnswerLater());
  ASSERT_EQ(world_.reports.size(), 1);
  EXPECT_EQ(world_.reports[0], ServerLauncherInterface::SERVER_TIMEOUT);

  now() += kLookInterval;
  world_.converter.delay = nullptr;
  EXPECT_TRUE(Type('d'));
  // One that is gone is started as usual.
  world_.converter.delay = [](const Input&) { return absl::Hours(1); };
  EXPECT_FALSE(Type('e'));
  world_.converter.delay = nullptr;
  world_.Stop();
  now() += kLookInterval;
  EXPECT_TRUE(Type('f'));
  EXPECT_EQ(world_.requests, requests + 1);
}

// The converter runs and does not answer, and nothing waits for a key.
TEST_F(ClientWaitTest, WhatDoesNotWaitIsStoppedOnce) {
  const std::unique_ptr<Client> other = MakeClient();
  const std::function<void()> arrow = [&] { EXPECT_FALSE(Ask()); };
  // Out of one field and into another.
  const std::function<void()> move = [&] {
    Leave(SessionCommand::SWITCH_COMPOSITION_MODE);
    other->SetPatience({.answer = Patience::kLeave,
                        .deadline = ConverterTime::Now() + kBriefWait});
    config::Config config;
    EXPECT_FALSE(other->GetConfig(&config));
  };
  const auto never = [](const Input&) { return absl::Hours(1); };
  world_.converter.acts_late = false;
  for (const auto& operation : {arrow, move}) {
    ASSERT_TRUE(Type('a'));
    now() += kLookInterval;
    world_.converter.delay = never;
    const int requests = world_.requests;
    EXPECT_EQ(Took([&] {
                for (int i = 0; i < 10; ++i) operation();
              }),
              kBriefWait + kLookWait);
    for (int i = 0; i < 3; ++i) {
      now() += kLookInterval;
      EXPECT_EQ(Took(operation), kLookWait);
    }
    // It is neither a failure nor stuck, and a key has all of its time.
    EXPECT_EQ(world_.requests, requests);
    EXPECT_TRUE(world_.reports.empty());
    EXPECT_FALSE(StartRecord::Get().IsStuck());
    world_.converter.delay = [](const Input&) { return kTardy; };
    EXPECT_TRUE(Type('b'));

    // The answer ended it, so what does not wait has its own time again.
    world_.converter.delay = [](const Input&) { return kBriefWait / 2; };
    EXPECT_EQ(Took([&] {
                EXPECT_TRUE(Leave(SessionCommand::SWITCH_COMPOSITION_MODE));
              }),
              kBriefWait / 2);
    world_.converter.delay = never;
    EXPECT_EQ(Took([&] { EXPECT_FALSE(ReadConfig()); }), kBriefWait);
    // A look that finds it answering ends it as well.
    now() += kLookInterval;
    world_.converter.delay = nullptr;
    EXPECT_TRUE(ReadConfig());
    world_.converter.delay = never;
    EXPECT_EQ(Took([&] { EXPECT_FALSE(ReadConfig()); }), kBriefWait);
    world_.converter.delay = nullptr;
    ASSERT_TRUE(Type('c'));
    // The key itself still takes its own time.
    world_.converter.delay = never;
    EXPECT_FALSE(ReadConfig());
    EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('d')); }), kKeyWait);
    EXPECT_FALSE(StartRecord::Get().IsStuck());
    world_.converter.delay = nullptr;
    now() += kLookInterval;
    ASSERT_TRUE(Type('e'));
    ASSERT_TRUE(Leave(SessionCommand::RESET_CONTEXT));
  }
}

// It started, never answered a key, and then ended by itself.
TEST_F(ClientWaitTest, TimeWithoutAnAnswerIsNoSteadyRun) {
  world_.start_takes = absl::Milliseconds(100);
  world_.converter.acts_late = false;
  world_.converter.delay = [](const Input& input) {
    return input.has_type() ? absl::Hours(1) : absl::ZeroDuration();
  };
  EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('a')); }), kKeyWait);
  now() += kSteadyRun;
  world_.Stop();
  const int requests = world_.requests;
  EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('b')); }), kKeyWait);
  now() += kSteadyRun;
  world_.Stop();
  EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('b')); }), absl::ZeroDuration());
  EXPECT_EQ(world_.requests, requests + 1);
  EXPECT_EQ(world_.reports.size(), 1);
  now() += kRetryInterval;
  world_.converter.delay = nullptr;
  EXPECT_TRUE(Type('c'));
  EXPECT_EQ(world_.requests, requests + 2);
}

TEST_F(ClientWaitTest, AResetNeverStartsOrEndsTheConverter) {
  enum Case { kStopped, kUnknown, kTimedOut, kStopsOnReset, kLate, kLost };
  for (const Case state :
       {kStopped, kUnknown, kTimedOut, kStopsOnReset, kLate, kLost}) {
    SCOPED_TRACE(state);
    StartRecord::Get().ResetForTesting();
    client_ = MakeClient();
    world_.Stop();
    world_.converter.Start();
    world_.converter.delay = nullptr;
    world_.converter.on_input = nullptr;
    world_.converter.acts_late = true;
    ASSERT_TRUE(Type('a'));
    const auto hours = [](const Input&) { return absl::Hours(1); };
    switch (state) {
      case kStopped:
        world_.Stop();
        EXPECT_FALSE(Leave(SessionCommand::SUBMIT));
        break;
      case kUnknown:
        client_->Reset();
        break;
      case kTimedOut:
        world_.converter.delay = hours;
        EXPECT_FALSE(Leave(SessionCommand::SUBMIT));
        break;
      case kStopsOnReset:
        world_.converter.on_input = [&](const Input&) { world_.Stop(); };
        break;
      case kLate:
        world_.converter.delay = hours;
        break;
      case kLost:
        world_.converter.sessions.clear();
        break;
    }
    const int requests = world_.requests;
    EXPECT_TRUE(Leave(SessionCommand::RESET_CONTEXT));
    EXPECT_EQ(world_.requests, requests);
    EXPECT_EQ(world_.classic_starts, 0);
    EXPECT_EQ(world_.terminated, 0);
    EXPECT_TRUE(world_.reports.empty());
    world_.converter.delay = nullptr;
    world_.converter.on_input = nullptr;
    now() += absl::Minutes(1);
    EXPECT_TRUE(Type('b'));
    EXPECT_EQ(Text(), "b");
  }
}

// The session was lost, and the converter runs again: a field that is left
// makes no new one only to reset it, nor does it ask or wait for anything.
TEST_F(ClientWaitTest, AResetOfALostSessionTouchesNothing) {
  ASSERT_TRUE(Type('a'));
  world_.Stop();
  EXPECT_FALSE(Leave(SessionCommand::SUBMIT));
  world_.converter.Start();
  world_.converter.delay = [](const Input&) { return kTardy; };
  const size_t received = world_.converter.timeouts.size();
  const int looks = world_.looks;
  EXPECT_EQ(Took([&] { EXPECT_TRUE(Leave(SessionCommand::RESET_CONTEXT)); }),
            absl::ZeroDuration());
  EXPECT_EQ(world_.converter.timeouts.size(), received);
  EXPECT_EQ(world_.looks, looks);
  world_.converter.delay = nullptr;
  ASSERT_TRUE(Type('b'));
  EXPECT_EQ(Text(), "b");
}

TEST_F(ClientWaitTest, APrivateFieldStaysPrivateThroughAReset) {
  commands::KeyEvent key;
  key.set_key_code('a');
  commands::Context context;
  context.set_is_private_input(true);
  Allow(Patience::kWait, true);
  ASSERT_TRUE(client_->SendKeyWithContext(key, context, &out_));
  world_.Stop();
  EXPECT_FALSE(Leave(SessionCommand::SUBMIT));
  EXPECT_TRUE(Leave(SessionCommand::RESET_CONTEXT));
  now() += absl::Minutes(1);
  ASSERT_TRUE(Type('b'));
  EXPECT_TRUE(world_.converter.received.back().context().is_private_input());
}

TEST_F(ClientWaitTest, WhatIsLeftAloneFailsWithoutTouchingTheEdit) {
  for (const auto type :
       {SessionCommand::SUBMIT, SessionCommand::SWITCH_COMPOSITION_MODE,
        SessionCommand::APPLY_ZENZ_LIVE_CORRECTION,
        SessionCommand::CONVERT_REVERSE, SessionCommand::PREPARE_UNDO}) {
    SCOPED_TRACE(type);
    ASSERT_TRUE(Type('a'));
    world_.Stop();
    const int requests = world_.requests;
    EXPECT_EQ(Took([&] { EXPECT_FALSE(Leave(type)); }), absl::ZeroDuration());
    EXPECT_EQ(out_.error_code(), Output::SESSION_FAILURE);
    EXPECT_EQ(world_.requests, requests);
    now() += absl::Minutes(1);
    ASSERT_TRUE(Type('b'));
    EXPECT_EQ(Text(), "ab");
    ASSERT_TRUE(Leave(SessionCommand::RESET_CONTEXT));
  }
  EXPECT_TRUE(world_.reports.empty());
}

TEST_F(ClientWaitTest, ACorrectionMakesNoSession) {
  ASSERT_TRUE(Type('a'));
  world_.Stop();
  world_.converter.Start();
  ASSERT_FALSE(world_.converter.sessions.contains(1));
  const int created = world_.converter.Count(Input::CREATE_SESSION);
  const auto correct = [&] {
    client_->SetPatience({.answer = Patience::kLeave,
                          .deadline = ConverterTime::Now() + kBriefWait,
                          .new_session = false});
    return Send(SessionCommand::APPLY_ZENZ_LIVE_CORRECTION);
  };
  EXPECT_FALSE(correct());
  EXPECT_FALSE(correct());
  EXPECT_EQ(world_.converter.Count(Input::CREATE_SESSION), created);
  EXPECT_TRUE(Type('b'));
  EXPECT_EQ(Text(), "ab");
  EXPECT_TRUE(correct());
}

TEST_F(ClientWaitTest, AnEditThatIsNotTheSameIsNeverContinued) {
  ASSERT_TRUE(Type('a'));
  for (const bool wait : {true, false}) {
    world_.Stop();
    world_.converter.Start();
    world_.converter.converts_to = "other";
    EXPECT_FALSE(wait ? Type('b')
                      : Leave(SessionCommand::SWITCH_COMPOSITION_MODE));
    EXPECT_EQ(out_.error_code(), Output::RESTORE_FAILED);
    world_.converter.converts_to.clear();
    ASSERT_TRUE(Type('a'));
    EXPECT_EQ(Text(), "a");
  }
}

TEST_F(ClientWaitTest, ProtectionEndsTheWait) {
  ASSERT_TRUE(Type('a'));
  for (const bool reverse : {false, true}) {
    SCOPED_TRACE(reverse);
    world_.is_protected = false;
    world_.Stop();
    now() += absl::Minutes(1);
    world_.start_takes = absl::Milliseconds(800);
    world_.each_step = [&] { world_.is_protected = true; };
    world_.converter.received.clear();
    Allow(Patience::kWait, true);
    EXPECT_LE(Took([&] {
                EXPECT_FALSE(reverse ? Send(SessionCommand::CONVERT_REVERSE)
                                     : SendKey('b'));
              }),
              absl::Milliseconds(100));
    EXPECT_TRUE(world_.converter.received.empty());
    EXPECT_TRUE(world_.reports.empty());
    // The request stays, and is not a failure.
    world_.each_step = nullptr;
    world_.is_protected = false;
    const int requests = world_.requests;
    EXPECT_TRUE(Type('c'));
    EXPECT_EQ(world_.requests, requests);
  }
}

TEST_F(ClientWaitTest, TheReportComesWithAKeyThatNeedsTheConverter) {
  world_.refuses = true;
  Ask();
  Leave(SessionCommand::SUBMIT);
  ReadConfig();
  EXPECT_TRUE(world_.reports.empty());
  world_.is_protected = true;
  Allow(Patience::kWait, /*typed=*/true);
  EXPECT_FALSE(client_->EnsureConnection());
  EXPECT_TRUE(world_.reports.empty());
  world_.is_protected = false;
  // A choice in the list waits, but is no key.
  Allow(Patience::kWait);
  EXPECT_FALSE(Send(SessionCommand::SELECT_CANDIDATE));
  EXPECT_TRUE(world_.reports.empty());
  // The request that nobody waited for has failed. Reading the settings
  // again before the key counts as the key.
  Allow(Patience::kWait, /*typed=*/true);
  EXPECT_FALSE(client_->EnsureConnection());
  EXPECT_EQ(world_.reports.size(), 1);
}

// It starts, and every key ends it.
TEST_F(ClientWaitTest, AConverterThatEveryKeyEndsIsReportedOnce) {
  world_.converter.on_input = [&](const Input& input) {
    if (input.type() == Input::SEND_KEY) world_.Stop();
  };
  std::vector<int> requests;
  for (int round = 0; round < 8; ++round) {
    for (int i = 0; i < 4; ++i) EXPECT_FALSE(Type('a'));
    requests.push_back(world_.requests);
    now() += kRetryInterval;
    // An arrow asks for the start, and the converter then runs for a while.
    Ask();
    now() += absl::Seconds(2);
    ReadConfig();
    now() += kSteadyRun;
  }
  EXPECT_EQ(world_.reports.size(), 1);
  EXPECT_EQ(requests.back(), requests[6]);
}

TEST_F(ClientWaitTest, AWrongVersionOrAnswerIsPermanent) {
  world_.converter.Start();
  world_.converter.protocol = IPC_PROTOCOL_VERSION + 1;
  EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('a')); }), absl::ZeroDuration());
  EXPECT_FALSE(Type('a'));
  ASSERT_EQ(world_.reports.size(), 1);
  EXPECT_EQ(world_.reports[0],
            ServerLauncherInterface::SERVER_VERSION_MISMATCH);
  world_.converter.protocol = IPC_PROTOCOL_VERSION;
  EXPECT_FALSE(Type('a'));
  EXPECT_EQ(world_.reports.size(), 1);
}

// Nothing waits for the end of the old one, and the next is waited for as any
// start is (#478).
TEST_F(ClientWaitTest, AnOldConverterIsReplacedWithinTheTimeOfAKey) {
  // One that cannot be spoken to is gone at once.
  StartOld(/*other_protocol=*/true);
  EXPECT_EQ(Took([&] { EXPECT_TRUE(Type('a')); }), world_.start_takes);
  EXPECT_EQ(Text(), "a");
  EXPECT_EQ(world_.terminated, 1);
  EXPECT_EQ(world_.requests, 1);

  // Another update. This one is told, and takes a while.
  world_.Stop();
  StartOld(/*other_protocol=*/false);
  world_.converter.received.clear();
  for (int i = 0; i < 3; ++i) {
    EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('b')); }), absl::ZeroDuration());
    EXPECT_EQ(world_.converter.Count(commands::Input::SHUTDOWN), 1);
    EXPECT_TRUE(client_->MayAnswerLater());
    now() += absl::Seconds(5);
  }
  world_.Stop();
  EXPECT_EQ(Took([&] { EXPECT_TRUE(Type('c')); }), world_.start_takes);
  EXPECT_EQ(Text(), "c");
  EXPECT_EQ(world_.terminated, 1);
  EXPECT_EQ(world_.requests, 2);
  EXPECT_EQ(world_.classic_starts, 0);
  EXPECT_TRUE(world_.reports.empty());
  // Its end was not an early one.
  world_.Stop();
  EXPECT_TRUE(Type('d'));
  EXPECT_EQ(Text(), "cd");
}

// The next one starts too late for the key: the key does not wait for it.
TEST_F(ClientWaitTest, TheOneThatReplacesItCanBeLate) {
  world_.start_takes = absl::Seconds(5);
  StartOld(/*other_protocol=*/true);
  EXPECT_EQ(Took([&] { EXPECT_FALSE(Type('a')); }), kKeyWait);
  EXPECT_TRUE(client_->MayAnswerLater());
  now() += world_.start_takes;
  EXPECT_TRUE(Ask('a'));
  EXPECT_EQ(Text(), "a");
  EXPECT_EQ(world_.terminated, 1);
  EXPECT_TRUE(world_.reports.empty());
}

// It was told and stays: that is one failure, and then it is made to end.
TEST_F(ClientWaitTest, AnOldConverterThatStaysIsForced) {
  StartOld(/*other_protocol=*/false);
  EXPECT_FALSE(Type('a'));
  now() += kStartWait;
  EXPECT_FALSE(Type('a'));
  EXPECT_FALSE(client_->MayAnswerLater());
  EXPECT_EQ(world_.reports.size(), 1);
  EXPECT_EQ(world_.terminated, 0);
  now() += kRetryInterval;
  EXPECT_TRUE(Type('a'));
  EXPECT_EQ(world_.terminated, 1);
  EXPECT_EQ(world_.reports.size(), 1);
}

// An event with a word on the screen does not begin it.
TEST_F(ClientWaitTest, NotEveryEventReplacesAnOldConverter) {
  for (const bool other_protocol : {true, false}) {
    SCOPED_TRACE(other_protocol);
    StartOld(other_protocol);
    for (int i = 0; i < 3; ++i) {
      Allow(Patience::kWait, /*typed=*/true, /*replaces=*/false);
      config::Config config;
      client_->GetConfig(&config);
      EXPECT_FALSE(SendKey('a'));
    }
    EXPECT_EQ(world_.terminated, 0);
    EXPECT_EQ(world_.converter.Count(commands::Input::SHUTDOWN), 0);
    EXPECT_TRUE(client_->MayAnswerLater());
    EXPECT_TRUE(world_.reports.empty());
  }
}

// The settings come before the first session, and an old one never gives them.
TEST_F(ClientWaitTest, ReadingTheSettingsReplacesAnOldConverter) {
  for (const auto answer :
       {Patience::kLeave, Patience::kAsk, Patience::kWait}) {
    SCOPED_TRACE(answer);
    StartRecord::Get().ResetForTesting();
    client_ = MakeClient();
    world_.Stop();
    StartOld(/*other_protocol=*/true);
    world_.terminated = 0;
    Allow(answer, /*typed=*/true);
    config::Config config;
    EXPECT_FALSE(client_->GetConfig(&config));
    EXPECT_EQ(world_.terminated, answer == Patience::kLeave ? 0 : 1);
    EXPECT_TRUE(world_.reports.empty());
    EXPECT_TRUE(Type('a'));
    EXPECT_EQ(world_.terminated, 1);
    EXPECT_EQ(Text(), "a");
  }
}

// As an unread field asks before each key that waits: whatever is wrong with
// the version is told and tried once.
TEST_F(ClientWaitTest, AVersionThatStaysWrongIsToldOnce) {
  enum Case { kNewer, kStaysOld, kCannotEnd, kCannotStart };
  for (const Case state : {kNewer, kStaysOld, kCannotEnd, kCannotStart}) {
    SCOPED_TRACE(state);
    StartRecord::Get().ResetForTesting();
    client_ = MakeClient();
    world_.Stop();
    world_.converter.Start();
    world_.converter.protocol =
        IPC_PROTOCOL_VERSION + (state == kNewer ? 1 : -1);
    world_.stays_old = state == kStaysOld;
    world_.cannot_end = state == kCannotEnd;
    world_.refuses = state == kCannotStart;
    world_.requests = world_.terminated = 0;
    world_.reports.clear();
    for (int i = 0; i < 4; ++i) {
      Allow(Patience::kWait, /*typed=*/true);
      config::Config config;
      EXPECT_FALSE(
          client_->GetConfig(&config) ||
          (client_->EnsureConnection() && client_->GetConfig(&config)));
      EXPECT_FALSE(SendKey('a'));
    }
    EXPECT_FALSE(client_->MayAnswerLater());
    EXPECT_EQ(world_.reports.size(), 1);
    EXPECT_EQ(world_.terminated, state == kNewer ? 0 : 1);
    EXPECT_EQ(world_.requests,
              state == kStaysOld || state == kCannotStart ? 1 : 0);
  }
}

// Another field finds the same, and does not tell it again.
TEST_F(ClientWaitTest, AVersionThatStaysWrongIsToldOnceInAllFields) {
  for (const bool newer : {true, false}) {
    SCOPED_TRACE(newer);
    StartRecord::Get().ResetForTesting();
    world_.Stop();
    world_.converter.Start();
    world_.converter.protocol = IPC_PROTOCOL_VERSION + (newer ? 1 : -1);
    world_.stays_old = !newer;
    world_.reports.clear();
    for (int field = 0; field < 3; ++field) {
      client_ = MakeClient();
      for (int i = 0; i < 3; ++i) EXPECT_FALSE(Type('a'));
    }
    EXPECT_EQ(world_.reports.size(), 1);
  }
}

// Whoever sets the patience can wait longer for a start.
TEST_F(ClientWaitTest, TheWaitForAStartCanBeLonger) {
  world_.start_takes = absl::InfiniteDuration();
  const auto wait = [&] {
    client_->SetPatience({.answer = Patience::kWait,
                          .deadline = ConverterTime::Now() + 3 * kKeyWait,
                          .typed = true,
                          .start_wait = 2 * kKeyWait});
    return Took([&] { EXPECT_FALSE(SendKey('a')); });
  };
  EXPECT_EQ(wait(), 2 * kKeyWait);
  EXPECT_EQ(wait(), absl::ZeroDuration());
}

// Only the switch was late: its session is still whole.
TEST_F(ClientWaitTest, ASwitchThatIsLateKeepsTheSession) {
  for (const bool acts : {true, false}) {
    SCOPED_TRACE(acts);
    ASSERT_TRUE(Type('a'));
    const uint64_t id = out_.id();
    world_.converter.acts_late = acts;
    world_.converter.delay = [](const Input&) { return kTardy; };
    EXPECT_FALSE(Leave(SessionCommand::SWITCH_COMPOSITION_MODE));
    world_.converter.delay = nullptr;
    ASSERT_TRUE(Type('b'));
    EXPECT_EQ(out_.id(), id);
    EXPECT_EQ(Text(), "ab");
    ASSERT_TRUE(Leave(SessionCommand::RESET_CONTEXT));
  }
}

// Any earlier step was late: the session has only a part of the edit.
TEST_F(ClientWaitTest, AHalfRestoredSessionIsNeverUsed) {
  ASSERT_TRUE(Type('a'));
  ASSERT_TRUE(Leave(SessionCommand::SWITCH_COMPOSITION_MODE));
  ASSERT_TRUE(Type('b'));
  // The switch to the lost session, then create, request, a, switch, b, and
  // the switch again.
  for (int late = 0; late < 7; ++late) {
    SCOPED_TRACE(late);
    world_.Stop();
    world_.converter.Start();
    int inputs = 0;
    world_.converter.delay = [&](const Input&) {
      return inputs++ == late ? kBriefWait * 2 : absl::ZeroDuration();
    };
    EXPECT_FALSE(Leave(SessionCommand::SWITCH_COMPOSITION_MODE));
    EXPECT_EQ(out_.error_code(), Output::SESSION_FAILURE);
    world_.converter.delay = nullptr;
    ASSERT_TRUE(Type('c'));
    EXPECT_EQ(Text(), std::string("ab") + std::string(late + 1, 'c'));
  }
}

// Time ran out between two steps, without any timeout.
TEST_F(ClientWaitTest, NothingIsSentWithoutTimeLeft) {
  ASSERT_TRUE(Type('a'));
  ASSERT_TRUE(Type('b'));
  world_.Stop();
  world_.converter.Start();
  int inputs = 0;
  world_.converter.delay = [&](const Input&) {
    return ++inputs == 4 ? kBriefWait : absl::ZeroDuration();
  };
  EXPECT_FALSE(Leave(SessionCommand::SWITCH_COMPOSITION_MODE));
  EXPECT_EQ(inputs, 4);
  EXPECT_EQ(world_.converter.received.back().key().key_code(), 'a');
  world_.converter.delay = nullptr;
  ASSERT_TRUE(Type('c'));
  EXPECT_EQ(Text(), "abc");
}

// It ends while a new session is made, not only at the key itself.
TEST_F(ClientWaitTest, ALossWhilePreparingIsTriedOnceMore) {
  ASSERT_TRUE(Type('a'));
  world_.converter.sessions.clear();
  world_.converter.on_input = [&](const Input& input) {
    if (input.type() != Input::CREATE_SESSION) return;
    world_.converter.on_input = nullptr;
    world_.Stop();
  };
  EXPECT_FALSE(Leave(SessionCommand::SUBMIT));
  world_.converter.Start();
  ASSERT_TRUE(Type('b'));
  EXPECT_EQ(Text(), "ab");
}

// The classic input method and every tool: nothing here applies to them.
TEST_F(ClientWaitTest, AClientThatWasNeverToldWaitsAsBefore) {
  world_.refuses = true;
  EXPECT_FALSE(Type('a'));
  world_.reports.clear();
  const int looks = world_.looks;
  const int requests = world_.requests;

  client_ = MakeClient();
  client_->SetProtectionProbe(nullptr);
  ASSERT_TRUE(Send(SessionCommand::RESET_CONTEXT));
  EXPECT_EQ(world_.classic_starts, 1);
  config::Config config;
  EXPECT_TRUE(client_->GetConfig(&config));
  ASSERT_TRUE(SendKey('a'));
  for (const absl::Duration timeout : world_.converter.timeouts) {
    EXPECT_GE(timeout, absl::Seconds(30));
  }
  world_.Stop();
  ASSERT_TRUE(Send(SessionCommand::RESET_CONTEXT));
  EXPECT_EQ(world_.classic_starts, 2);
  world_.Stop();
  world_.classic_start_works = false;
  EXPECT_FALSE(SendKey('b'));
  EXPECT_FALSE(SendKey('b'));
  // Debug builds also report that it is not running.
  EXPECT_EQ(std::count(world_.reports.begin(), world_.reports.end(),
                       ServerLauncherInterface::SERVER_FATAL),
            1);
  world_.classic_start_works = true;
  EXPECT_FALSE(SendKey('b'));
  EXPECT_EQ(world_.looks, looks);
  EXPECT_EQ(world_.requests, requests);
}

// The table that the model of the Swift tests keeps to as well.
TEST_F(ClientWaitTest, TheSharedTableOfAnEndedConverter) {
  const std::string path =
      testing::GetSourceFileOrDie({"client", "converter_ended.tsv"});
  std::ifstream file(path);
  int rows = 0;
  for (std::string line; std::getline(file, line);) {
    if (line.empty() || line[0] == '#') continue;
    SCOPED_TRACE(line);
    const std::vector<std::string> row = absl::StrSplit(line, '\t');
    ASSERT_EQ(row.size(), 7);
    ++rows;
    StartRecord::Get().ResetForTesting();
    client_ = MakeClient();
    world_.converter.Start();
    world_.refuses = false;
    ASSERT_TRUE(Type('a'));
    if (row[3] == "no") ASSERT_TRUE(Leave(SessionCommand::RESET_CONTEXT));
    world_.Stop();
    world_.refuses = row[0] == "refused";
    now() += absl::Minutes(1);

    Allow(row[1] == "wait"  ? Patience::kWait
          : row[1] == "ask" ? Patience::kAsk
                            : Patience::kLeave,
          /*typed=*/row[2] == "key");
    const bool sent =
        row[2] == "key"         ? SendKey('b')
        : row[2] == "mode"      ? Send(SessionCommand::SWITCH_COMPOSITION_MODE)
        : row[2] == "candidate" ? Send(SessionCommand::SELECT_CANDIDATE)
        : row[2] == "submit"    ? Send(SessionCommand::SUBMIT)
        : row[2] == "correct" ? Send(SessionCommand::APPLY_ZENZ_LIVE_CORRECTION)
                              : Send(SessionCommand::RESET_CONTEXT);
    EXPECT_EQ(sent, row[4] == "yes");
    const Output::ErrorCode error =
        row[5] == "restore_failed" ? Output::RESTORE_FAILED
        : row[5] == "failure"      ? Output::SESSION_FAILURE
                                   : Output::SESSION_SUCCESS;
    EXPECT_EQ(out_.error_code(), error);

    // It runs again, whoever started it.
    world_.refuses = false;
    now() += kLongRetryInterval;
    if (!world_.Settle()) world_.converter.Start();
    ASSERT_TRUE(Type('c'));
    const std::string typed = sent && row[2] == "key" ? "bc" : "c";
    EXPECT_EQ(Text(), (row[6] == "yes" ? "a" : "") + typed);
  }
  EXPECT_EQ(rows, 20);
}

}  // namespace
}  // namespace mozc::client
