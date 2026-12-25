// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "renderer/renderer_client.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <deque>
#include <functional>
#include <iostream>
#include <memory>
#include <optional>
#include <string>
#include <thread>  // NOLINT(build/c++11): only for the ID of a thread.
#include <utility>
#include <vector>

#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"
#include "absl/synchronization/notification.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "base/clock.h"
#include "base/thread.h"
#include "base/version.h"
#include "ipc/ipc.h"
#include "ipc/named_event.h"
#include "protocol/renderer_command.pb.h"
#include "renderer/renderer_link.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc {
namespace renderer {
namespace {

using commands::RendererCommand;
using Seen = RendererProcess::Seen;
using Labels = std::vector<std::string>;

constexpr char kOldVersion[] = "0.0.0.1";
constexpr char kNewVersion[] = "9999.0.0.0";

RendererCommand Show(absl::string_view label) {
  RendererCommand command;
  command.set_type(RendererCommand::UPDATE);
  command.set_visible(true);
  command.mutable_output()->set_url(std::string(label));
  return command;
}

RendererCommand Hide() {
  RendererCommand command;
  command.set_type(RendererCommand::UPDATE);
  command.set_visible(false);
  return command;
}

RendererCommand OfType(RendererCommand::CommandType type) {
  RendererCommand command;
  command.set_type(type);
  return command;
}

// The wall clock, which the user and the system change. Nothing may depend on
// it.
class WallClock : public ClockInterface {
 public:
  WallClock() { Clock::SetClockForUnitTest(this); }
  ~WallClock() override { Clock::SetClockForUnitTest(nullptr); }

  absl::Time GetAbslTime() override {
    absl::MutexLock lock(mutex_);
    return time_;
  }
  absl::TimeZone GetTimeZone() override { return absl::UTCTimeZone(); }
  void Advance(absl::Duration duration) {
    absl::MutexLock lock(mutex_);
    time_ += duration;
  }

 private:
  absl::Mutex mutex_;
  absl::Time time_ = absl::FromUnixSeconds(1'000'000'000);
};

// launchd, the renderer it runs, the mailbox that launchd keeps for it, and the
// file the renderer writes. Time passes only in Advance(), which lets each
// watch run whenever it is due and waits until all of them pause again.
class World {
 public:
  // kThrottle: like launchd, accepts at once but starts no sooner than 10
  // seconds after the previous start.
  enum class OnRequest { kRefuse, kAccept, kStart, kThrottle };

  explicit World(std::string service) : service_(std::move(service)) {}

  // ---- What a test does to the process.

  // Starts one. Until Receive(), it only has a process ID.
  uint32_t Start() {
    absl::MutexLock lock(mutex_);
    WaitForPauses();
    return StartLocked();
  }

  // Writes the file, then takes what is in the mailbox and answers.
  void Receive() {
    absl::MutexLock lock(mutex_);
    WaitForPauses();
    ReceiveLocked();
  }

  void Die() {
    absl::MutexLock lock(mutex_);
    WaitForPauses();
    DieLocked();
  }

  void Freeze() {
    absl::MutexLock lock(mutex_);
    WaitForPauses();
    receiving_ = false;
  }

  void Thaw() {
    absl::MutexLock lock(mutex_);
    WaitForPauses();
    receiving_ = true;
    DeliverLocked();
  }

  // The next display reaches the mailbox, but its receiver dies.
  void DieOnNextDisplay() {
    absl::MutexLock lock(mutex_);
    WaitForPauses();
    die_on_display_ = true;
  }

  // Between the next look and the command sent after it, the process ends and
  // another one starts and receives.
  void ReplaceBeforeNextCommand() {
    absl::MutexLock lock(mutex_);
    WaitForPauses();
    replace_on_send_ = true;
  }

  void Advance(absl::Duration duration) {
    absl::MutexLock lock(mutex_);
    const absl::Duration until = uptime_ + duration;
    WaitForPauses();
    while (true) {
      Pauser* next = nullptr;
      for (Pauser* pauser : pausers_) {
        if (!next || pauser->until < next->until) next = pauser;
      }
      if (start_at_ && *start_at_ <= until &&
          (!next || *start_at_ <= next->until)) {
        SetUptime(std::max(uptime_, *start_at_));
        LaunchLocked();
        continue;
      }
      if (!next || next->until > until) break;
      SetUptime(std::max(uptime_, next->until));
      WakeLocked(*next);
      WaitForPauses();
    }
    SetUptime(until);
  }

  // While false, launchd takes its time over a request.
  void SetAnswersRequests(bool answers) {
    absl::MutexLock lock(mutex_);
    answers_requests_ = answers;
  }

  // While true, a watch that starts sees nothing yet, so the input comes first.
  // Nothing may wait for the watches meanwhile.
  void HoldWatches(bool hold) {
    absl::MutexLock lock(mutex_);
    watches_may_look_ = !hold;
  }

  // Only the wall clock moves, as when the system sleeps.
  void MoveWallClock(absl::Duration duration) {
    absl::MutexLock lock(mutex_);
    WaitForPauses();
    wall_clock_.Advance(duration);
  }

  // From now on the watches run on their own.
  void RunFreely() {
    absl::MutexLock lock(mutex_);
    free_ = true;
  }

  // ---- What the link asks.

  bool Request() {
    absl::MutexLock lock(mutex_);
    mutex_.Await(absl::Condition(&answers_requests_));
    request_pids.push_back(pid_);
    if (IsInput()) ++input_requests;
    if (on_request == OnRequest::kRefuse) return false;
    if (pid_ != 0) return true;
    if (on_request == OnRequest::kThrottle &&
        uptime_ - last_start_ < absl::Seconds(10)) {
      start_at_ = last_start_ + absl::Seconds(10);
    } else if (on_request != OnRequest::kAccept) {
      LaunchLocked();
    }
    return true;
  }

  Seen Look() {
    absl::MutexLock lock(mutex_);
    if (IsInput()) {
      ++input_looks;
    } else {
      mutex_.Await(absl::Condition(&watches_may_look_));
    }
    if (launchd_silent) return {Seen::kUnknown};
    const Seen seen =
        pid_ ? Seen{Seen::kRunning, pid_} : Seen{Seen::kNotRunning};
    if (after_look) std::exchange(after_look, nullptr)();
    return seen;
  }

  std::optional<IPCServerInfo> ReadInfo() {
    absl::MutexLock lock(mutex_);
    return file;
  }

  bool Send(const RendererCommand& command) {
    absl::MutexLock lock(mutex_);
    if (replace_on_send_) {
      replace_on_send_ = false;
      DieLocked();
      StartLocked();
      ReceiveLocked();
    }
    if (command.type() == RendererCommand::NOOP) noop_pids.push_back(pid_);
    if (die_on_display_ && command.visible()) {
      die_on_display_ = false;
      mailbox_.push_back(command);
      DieLocked();
      return false;
    }
    if (receiving_ && ends_on_displays && command.visible()) {
      DieLocked();
      return false;
    }
    if (receiving_) {
      mailbox_.push_back(command);
      DeliverLocked();
      return true;
    }
    if (IsInput()) ++unanswered_input;
    // The mailbox is not that large.
    if (mailbox_.size() < 5) mailbox_.push_back(command);
    return false;
  }

  void Terminate(uint32_t pid) {
    absl::MutexLock lock(mutex_);
    terminated.push_back(pid);
    termination_times.push_back(uptime_);
    if (pid == pid_ && !ends_slowly) DieLocked();
  }

  void ShowVersionMismatch() {
    absl::MutexLock lock(mutex_);
    ++mismatches_shown;
  }

  void WatchStarts() {
    absl::MutexLock lock(mutex_);
    ++running_;
  }

  void WatchEnds() {
    absl::MutexLock lock(mutex_);
    --running_;
  }

  // `woken` is what Wake() has left for this watch.
  void Pause(absl::Duration duration, bool& woken) {
    absl::MutexLock lock(mutex_);
    if (free_) {
      mutex_.AwaitWithTimeout(absl::Condition(&woken), absl::Microseconds(100));
    } else if (!woken) {
      Pauser pauser{&woken, uptime_ + duration};
      pauses.push_back(duration);
      pausers_.push_back(&pauser);
      --running_;
      mutex_.Await(absl::Condition(&pauser.woken));
    }
    woken = false;
  }

  void Wake(bool& woken) {
    absl::MutexLock lock(mutex_);
    woken = true;
    for (Pauser* pauser : pausers_) {
      if (pauser->watch == &woken) {
        WakeLocked(*pauser);
        return;
      }
    }
  }

  absl::Duration Uptime() {
    absl::MutexLock lock(mutex_);
    return uptime_;
  }

  // ---- What a test sees.

  std::string screen() {
    absl::MutexLock lock(mutex_);
    WaitForPauses();
    return screen_;
  }

  // Everything received but NOOP. A hide is "-".
  Labels received() {
    absl::MutexLock lock(mutex_);
    WaitForPauses();
    return received_;
  }

  int watches() {
    absl::MutexLock lock(mutex_);
    WaitForPauses();
    return static_cast<int>(pausers_.size());
  }

  int requests() {
    absl::MutexLock lock(mutex_);
    WaitForPauses();
    return static_cast<int>(request_pids.size());
  }

  // Set while every watch is paused.
  OnRequest on_request = OnRequest::kStart;
  bool receives_at_start = true;
  bool launchd_silent = false;
  bool ends_slowly = false;
  bool ends_on_displays = false;
  bool writes_file = true;
  std::string version = Version::GetMozcVersion();
  uint32_t protocol = IPC_PROTOCOL_VERSION;
  std::optional<IPCServerInfo> file;
  // Runs once, right after the next answer about the process.
  std::function<void()> after_look;

  std::vector<uint32_t> request_pids;
  // What the input did itself.
  int input_requests = 0;
  int input_looks = 0;
  int unanswered_input = 0;
  int mismatches_shown = 0;
  std::vector<uint32_t> noop_pids;
  std::vector<uint32_t> terminated;
  std::vector<absl::Duration> termination_times;
  std::vector<absl::Duration> pauses;

  // With the lock held, for `after_look`.
  uint32_t StartLocked() {
    pid_ = ++last_pid_;
    last_start_ = uptime_;
    return pid_;
  }
  void DieLocked() {
    pid_ = 0;
    receiving_ = false;
    screen_.clear();
  }

 private:
  struct Pauser {
    const bool* watch;
    absl::Duration until;
    bool woken = false;
  };

  bool IsInput() const { return std::this_thread::get_id() == input_thread_; }

  void SetUptime(absl::Duration uptime) {
    wall_clock_.Advance(uptime - uptime_);
    uptime_ = uptime;
  }

  void WakeLocked(Pauser& pauser) {
    pauser.woken = true;
    std::erase(pausers_, &pauser);
    ++running_;
  }

  void WaitForPauses() {
    if (free_) return;
    mutex_.Await(absl::Condition(
        +[](int* running) { return *running == 0; }, &running_));
  }

  void LaunchLocked() {
    start_at_.reset();
    StartLocked();
    if (receives_at_start) ReceiveLocked();
  }

  void ReceiveLocked() {
    if (writes_file) file = IPCServerInfo{pid_, protocol, version};
    receiving_ = true;
    DeliverLocked();
    NamedEventNotifier(service_).Notify();
  }

  void DeliverLocked() {
    for (const RendererCommand& command : mailbox_) {
      if (command.type() != RendererCommand::UPDATE) continue;
      screen_ = command.visible() ? command.output().url() : "";
      received_.push_back(command.visible() ? screen_ : "-");
    }
    mailbox_.clear();
  }

  const std::string service_;
  const std::thread::id input_thread_ = std::this_thread::get_id();
  absl::Mutex mutex_;
  WallClock wall_clock_;
  absl::Duration uptime_ = absl::Hours(100);
  uint32_t pid_ = 0;
  uint32_t last_pid_ = 100;
  absl::Duration last_start_ = -absl::InfiniteDuration();
  // When launchd will start what was requested too soon.
  std::optional<absl::Duration> start_at_;
  bool receiving_ = false;
  bool answers_requests_ = true;
  bool watches_may_look_ = true;
  bool die_on_display_ = false;
  bool replace_on_send_ = false;
  std::deque<RendererCommand> mailbox_;
  std::string screen_;
  Labels received_;
  int running_ = 0;
  bool free_ = false;
  std::vector<Pauser*> pausers_;
};

class FakeProcess : public RendererProcess {
 public:
  explicit FakeProcess(World& world) : world_(world) {}

  bool Request() override { return world_.Request(); }
  Seen Look() override { return world_.Look(); }
  std::optional<IPCServerInfo> ReadInfo() override { return world_.ReadInfo(); }
  bool Send(const RendererCommand& command) override {
    return world_.Send(command);
  }
  void Terminate(uint32_t pid) override { world_.Terminate(pid); }
  void ShowVersionMismatch() override { world_.ShowVersionMismatch(); }
  void StartWatch(std::function<void()> watch) override {
    JoinWatch();
    world_.WatchStarts();
    watch_.emplace([this, watch = std::move(watch)] {
      watch();
      world_.WatchEnds();
    });
  }
  void JoinWatch() override { watch_.reset(); }
  void Pause(absl::Duration duration) override {
    world_.Pause(duration, woken_);
  }
  void Wake() override { world_.Wake(woken_); }
  absl::Duration Uptime() override { return world_.Uptime(); }

 private:
  World& world_;
  // Guarded by the lock of `world_`.
  bool woken_ = false;
  std::optional<Thread> watch_;
};

class RendererClientTest : public testing::TestWithTempUserProfile {
 protected:
  using OnRequest = World::OnRequest;

  RendererClientTest()
      : service_(
            absl::StrCat("renderer_test.", absl::ToUnixNanos(absl::Now()))),
        world_(service_),
        link_(std::make_shared<RendererLink>(
            std::make_unique<FakeProcess>(world_))) {}

  std::unique_ptr<RendererClient> NewField() {
    return RendererClient::CreateForTesting(link_);
  }

  // A renderer that `field` has talked to, with nothing on screen.
  void Connect(RendererClient& field) {
    world_.Start();
    world_.Receive();
    field.Activate();
    field.ExecCommand(Show("first"));
    Wait(absl::Seconds(1));
    field.ExecCommand(Hide());
    // Long enough after any request.
    Wait(absl::Minutes(1));
    ASSERT_EQ(world_.screen(), "");
    before_ = world_.received().size();
  }

  void Wait(absl::Duration duration) { world_.Advance(duration); }

  // What arrived since Connect().
  Labels Received() {
    const Labels all = world_.received();
    return Labels(all.begin() + before_, all.end());
  }

  // An input field must go away at once, whatever the renderer does.
  void Close(std::unique_ptr<RendererClient> field) {
    absl::Notification closed;
    Thread closer([&] {
      field.reset();
      closed.Notify();
    });
    if (closed.WaitForNotificationWithTimeout(absl::Seconds(5))) return;
    ADD_FAILURE() << "Closing a field waited for the renderer";
    while (!closed.WaitForNotificationWithTimeout(absl::Milliseconds(10))) {
      Wait(absl::Seconds(1));
    }
  }

  const std::string service_;
  World world_;
  std::shared_ptr<RendererLink> link_;
  size_t before_ = 0;
};

// ---- Commands while the renderer starts

TEST_F(RendererClientTest, OnlyTheLatestDisplayIsSentAfterStart) {
  world_.receives_at_start = false;
  auto field = NewField();
  EXPECT_TRUE(field->ExecCommand(Show("1")));
  EXPECT_TRUE(field->ExecCommand(Show("2")));
  Wait(absl::Seconds(1));
  world_.Receive();
  Wait(absl::Seconds(5));
  EXPECT_EQ(world_.received(), Labels({"2"}));
  Close(std::move(field));
}

TEST_F(RendererClientTest, HideDuringStartLeavesNothingToShow) {
  world_.receives_at_start = false;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  EXPECT_TRUE(field->ExecCommand(Hide()));
  Wait(absl::Seconds(1));
  world_.Receive();
  Wait(absl::Seconds(5));
  EXPECT_EQ(world_.received(), Labels());
  Close(std::move(field));
}

TEST_F(RendererClientTest, DisplayAfterHideDuringStartIsShown) {
  world_.receives_at_start = false;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  field->ExecCommand(Hide());
  field->ExecCommand(Show("3"));
  Wait(absl::Seconds(1));
  world_.Receive();
  Wait(absl::Seconds(5));
  EXPECT_EQ(world_.received(), Labels({"3"}));
  Close(std::move(field));
}

TEST_F(RendererClientTest, LateHideOfAnotherFieldKeepsTheDisplay) {
  world_.receives_at_start = false;
  auto a = NewField();
  auto b = NewField();
  a->ExecCommand(Show("a"));
  b->ExecCommand(Show("b"));
  EXPECT_TRUE(a->ExecCommand(Hide()));
  Close(std::move(a));
  Wait(absl::Seconds(1));
  world_.Receive();
  Wait(absl::Seconds(5));
  EXPECT_EQ(world_.received(), Labels({"b"}));
  Close(std::move(b));
}

TEST_F(RendererClientTest, ClosingAFieldDuringStartReturnsAtOnce) {
  world_.receives_at_start = false;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Close(std::move(field));
  world_.Receive();
  Wait(absl::Seconds(35));
  EXPECT_EQ(world_.screen(), "");
}

// ---- Starting

TEST_F(RendererClientTest, ProcessMayAppearLater) {
  world_.on_request = OnRequest::kAccept;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(3));
  world_.Start();
  world_.Receive();
  Wait(absl::Seconds(3));
  field->ExecCommand(Show("2"));
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "2");
  EXPECT_EQ(world_.requests(), 1);
  Close(std::move(field));
}

TEST_F(RendererClientTest, RequestsAgainWhenTheProcessNeverAppears) {
  world_.on_request = OnRequest::kAccept;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(29));
  field->ExecCommand(Show("2"));
  EXPECT_EQ(world_.requests(), 1);
  Wait(absl::Seconds(2));
  EXPECT_EQ(world_.watches(), 0);
  world_.on_request = OnRequest::kStart;
  field->ExecCommand(Show("3"));
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.requests(), 2);
  EXPECT_EQ(world_.received(), Labels({"3"}));
  EXPECT_EQ(world_.mismatches_shown, 0);
  Close(std::move(field));
}

TEST_F(RendererClientTest, SignalOfAnotherStartDoesNotMeanReady) {
  world_.receives_at_start = false;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(1));
  // Left behind, or meant for another process that waits.
  NamedEventNotifier(service_).Notify();
  Wait(absl::Seconds(1));
  field->ExecCommand(Hide());
  world_.Receive();
  Wait(absl::Seconds(5));
  EXPECT_EQ(world_.screen(), "");
  EXPECT_EQ(world_.received(), Labels());
  Close(std::move(field));
}

TEST_F(RendererClientTest, StartIsNoticedWithoutTheSignal) {
  world_.receives_at_start = false;
  auto other = std::make_unique<NamedEventListener>(service_);
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(1));
  // It made the shared name, and takes it away.
  other.reset();
  world_.Receive();
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "1");
  Close(std::move(field));
}

TEST_F(RendererClientTest, InputNeverWaitsForAStartingRenderer) {
  world_.on_request = OnRequest::kAccept;
  auto field = NewField();
  // It writes its file just before it receives.
  world_.file = IPCServerInfo{world_.Start(), IPC_PROTOCOL_VERSION,
                              Version::GetMozcVersion()};
  field->Activate();
  Wait(absl::Seconds(4));
  world_.unanswered_input = 0;
  for (int i = 0; i < 6; ++i) field->ExecCommand(Show(absl::StrCat(i)));
  field->ExecCommand(Hide());
  EXPECT_EQ(world_.unanswered_input, 0);
  world_.Receive();
  Wait(absl::Seconds(40));
  EXPECT_EQ(world_.screen(), "");
  Close(std::move(field));
}

TEST_F(RendererClientTest, RequestedAtOnceAfterALongRun) {
  auto field = NewField();
  Connect(*field);
  const int requests = world_.requests();
  world_.Die();
  world_.receives_at_start = false;
  field->ExecCommand(Show("1"));
  field->ExecCommand(Show("2"));
  EXPECT_EQ(world_.requests(), requests + 1);
  Wait(absl::Seconds(1));
  world_.Receive();
  Wait(absl::Seconds(5));
  EXPECT_EQ(Received(), Labels({"2"}));
  EXPECT_EQ(world_.requests(), requests + 1);
  Close(std::move(field));
}

TEST_F(RendererClientTest, KeepsTryingLessOftenAfterFailures) {
  world_.on_request = OnRequest::kRefuse;
  auto a = NewField();
  auto b = NewField();
  for (int i = 1; i <= 5; ++i) {
    a->ExecCommand(Show("a"));
    EXPECT_EQ(world_.requests(), i);
    // The other field does not make it more often.
    Wait(absl::Seconds(29));
    b->ExecCommand(Show("b"));
    EXPECT_EQ(world_.requests(), i);
    Wait(absl::Seconds(1));
  }
  for (int i = 6; i <= 8; ++i) {
    Wait(absl::Seconds(269));
    a->ExecCommand(Show("a"));
    EXPECT_EQ(world_.requests(), i - 1);
    Wait(absl::Seconds(1));
    b->ExecCommand(Show("b"));
    EXPECT_EQ(world_.requests(), i);
    Wait(absl::Seconds(30));
  }
  world_.on_request = OnRequest::kStart;
  Wait(absl::Minutes(5));
  b->ExecCommand(Show("shown"));
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "shown");
  Close(std::move(a));
  Close(std::move(b));
}

TEST_F(RendererClientTest, RendererStartedByOthersIsUsedAtOnce) {
  world_.on_request = OnRequest::kRefuse;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(1));
  world_.Start();
  world_.Receive();
  field->ExecCommand(Show("2"));
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "2");
  EXPECT_EQ(world_.requests(), 1);
  Close(std::move(field));
}

TEST_F(RendererClientTest, EarlyDeathCountsOnceAsAFailure) {
  // It ends before it answers.
  world_.receives_at_start = false;
  auto field = NewField();
  for (int i = 1; i <= 5; ++i) {
    field->ExecCommand(Show("1"));
    EXPECT_EQ(world_.requests(), i);
    Wait(absl::Seconds(5));
    world_.Die();
    field->ExecCommand(Show("2"));
    EXPECT_FALSE(field->IsAvailable());
    EXPECT_EQ(world_.requests(), i);
    Wait(absl::Seconds(25));
  }
  field->ExecCommand(Show("3"));
  EXPECT_EQ(world_.requests(), 5);
  Wait(absl::Minutes(5));
  field->ExecCommand(Show("4"));
  EXPECT_EQ(world_.requests(), 6);
  Close(std::move(field));
}

// ---- After an answer

TEST_F(RendererClientTest, AnsweredRendererIsRequestedAtOnceEachTime) {
  auto field = NewField();
  int requests = 0;
  for (const int seconds : {60, 1, 17}) {
    field->ExecCommand(Show("1"));
    EXPECT_EQ(world_.requests(), ++requests);
    Wait(absl::Seconds(seconds));
    EXPECT_EQ(world_.screen(), "1");
    world_.Die();
    // Nothing happens without a display.
    Wait(absl::Seconds(2));
    EXPECT_EQ(world_.requests(), requests);
  }
  field->ExecCommand(Show("2"));
  Wait(absl::Seconds(1));
  EXPECT_EQ(world_.screen(), "2");
  Close(std::move(field));
}

TEST_F(RendererClientTest, DisplayLostByAShortRunIsRequestedAtOnce) {
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(5));
  world_.DieOnNextDisplay();
  field->ExecCommand(Show("2"));
  // It would be requested even without the answer, but only at the interval.
  Wait(absl::Seconds(1));
  EXPECT_EQ(world_.requests(), 2);
  EXPECT_EQ(world_.screen(), "2");
  Close(std::move(field));
}

TEST_F(RendererClientTest,
       RendererThatEndsOnEveryDisplayIsNotRequestedOnItsOwn) {
  auto field = NewField();
  Connect(*field);
  const int requests = world_.requests();
  world_.ends_on_displays = true;
  field->ExecCommand(Show("1"));
  Wait(absl::Minutes(10));
  EXPECT_EQ(world_.requests(), requests + 1);
  EXPECT_EQ(world_.watches(), 0);
  Close(std::move(field));
}

TEST_F(RendererClientTest, DisplayAfterOneLostAtTheStartRequestsAtOnce) {
  auto field = NewField();
  world_.ends_on_displays = true;
  field->ExecCommand(Show("1"));
  // It has answered and ended on the display. The watch has not seen that yet.
  Wait(absl::Milliseconds(100));
  EXPECT_EQ(world_.requests(), 1);
  EXPECT_EQ(world_.noop_pids.size(), 1);
  EXPECT_EQ(world_.watches(), 1);
  world_.ends_on_displays = false;
  field->ExecCommand(Show("2"));
  EXPECT_EQ(world_.requests(), 2);
  Wait(absl::Seconds(1));
  EXPECT_EQ(world_.received(), Labels({"2"}));
  Close(std::move(field));
}

TEST_F(RendererClientTest, TypingToARendererThatEndsOnEveryDisplayIsLimited) {
  world_.on_request = OnRequest::kThrottle;
  world_.ends_on_displays = true;
  auto field = NewField();
  for (int i = 0; i < 4 * 60; ++i) {
    field->ExecCommand(Show("1"));
    Wait(absl::Seconds(1));
  }
  EXPECT_EQ(world_.requests(), 5);
  EXPECT_EQ(world_.received(), Labels());
  // It is not given up.
  world_.ends_on_displays = false;
  Wait(absl::Minutes(5));
  field->ExecCommand(Show("2"));
  Wait(absl::Seconds(1));
  EXPECT_EQ(world_.requests(), 6);
  EXPECT_EQ(world_.screen(), "2");
  Close(std::move(field));
}

TEST_F(RendererClientTest, RefusalAfterAnEarlyEndIsASecondFailure) {
  auto field = NewField();
  int requests = 0;
  for (int i = 0; i < 2; ++i) {
    world_.on_request = OnRequest::kStart;
    field->ExecCommand(Show("1"));
    EXPECT_EQ(world_.requests(), ++requests);
    Wait(absl::Seconds(1));
    EXPECT_EQ(world_.screen(), "1");
    world_.Die();
    world_.on_request = OnRequest::kRefuse;
    field->ExecCommand(Show("2"));
    EXPECT_EQ(world_.requests(), ++requests);
    // The interval starts over at the refusal.
    Wait(absl::Seconds(29));
    field->ExecCommand(Show("3"));
    EXPECT_EQ(world_.requests(), requests);
    Wait(absl::Seconds(1));
  }
  world_.on_request = OnRequest::kStart;
  field->ExecCommand(Show("4"));
  EXPECT_EQ(world_.requests(), ++requests);
  Wait(absl::Seconds(1));
  world_.Die();
  // The fifth failure.
  field->ExecCommand(Show("5"));
  Wait(absl::Seconds(298));
  field->ExecCommand(Show("6"));
  EXPECT_EQ(world_.requests(), requests);
  Wait(absl::Seconds(1));
  field->ExecCommand(Show("7"));
  EXPECT_EQ(world_.requests(), requests + 1);
  Close(std::move(field));
}

TEST_F(RendererClientTest, RendererThatKeepsEndingIsRequestedLessOften) {
  world_.on_request = OnRequest::kThrottle;
  auto field = NewField();
  for (int i = 1; i <= 5; ++i) {
    field->ExecCommand(Show("1"));
    EXPECT_EQ(world_.requests(), i);
    // The wait for launchd is not a failure of its own.
    Wait(absl::Seconds(11));
    EXPECT_EQ(world_.screen(), "1");
    world_.Die();
  }
  field->ExecCommand(Show("2"));
  Wait(absl::Seconds(288));
  field->ExecCommand(Show("3"));
  EXPECT_EQ(world_.requests(), 5);
  Wait(absl::Seconds(1));
  field->ExecCommand(Show("4"));
  EXPECT_EQ(world_.requests(), 6);
  // One long run, and it is requested at once again.
  Wait(absl::Seconds(40));
  EXPECT_TRUE(field->IsAvailable());
  world_.Die();
  field->ExecCommand(Show("5"));
  EXPECT_EQ(world_.requests(), 7);
  Close(std::move(field));
}

TEST_F(RendererClientTest, FailureAfterAnAnswerKeepsTheInterval) {
  for (const bool refused : {true, false}) {
    auto field = NewField();
    Connect(*field);
    const int requests = world_.requests();
    world_.Die();
    world_.on_request = refused ? OnRequest::kRefuse : OnRequest::kStart;
    world_.receives_at_start = false;
    field->ExecCommand(Show("1"));
    EXPECT_EQ(world_.requests(), requests + 1);
    Wait(absl::Seconds(1));
    world_.Die();
    Wait(absl::Seconds(28));
    field->ExecCommand(Show("2"));
    EXPECT_EQ(world_.requests(), requests + 1);
    Wait(absl::Seconds(1));
    field->ExecCommand(Show("3"));
    EXPECT_EQ(world_.requests(), requests + 2);
    world_.Die();
    Wait(absl::Minutes(5));
    Close(std::move(field));
  }
}

TEST_F(RendererClientTest, ProcessStartedByOthersDoesNotForgetFailures) {
  world_.on_request = OnRequest::kRefuse;
  auto field = NewField();
  for (int i = 1; i <= 5; ++i) {
    field->ExecCommand(Show("1"));
    Wait(absl::Seconds(31));
  }
  EXPECT_EQ(world_.requests(), 5);
  world_.Start();
  world_.Receive();
  field->ExecCommand(Show("2"));
  Wait(absl::Seconds(1));
  EXPECT_EQ(world_.screen(), "2");
  // Seen running, but not for long.
  EXPECT_TRUE(field->IsAvailable());
  world_.Die();
  field->ExecCommand(Show("3"));
  EXPECT_EQ(world_.requests(), 5);

  world_.Start();
  world_.Receive();
  field->ExecCommand(Show("4"));
  Wait(absl::Seconds(31));
  EXPECT_TRUE(field->IsAvailable());
  world_.Die();
  field->ExecCommand(Show("5"));
  EXPECT_EQ(world_.requests(), 6);
  Close(std::move(field));
}

TEST_F(RendererClientTest, AnotherAnswerOfTheSameProcessIsNotANewRun) {
  world_.on_request = OnRequest::kRefuse;
  auto field = NewField();
  for (int i = 1; i <= 5; ++i) {
    field->ExecCommand(Show("1"));
    Wait(absl::Seconds(31));
  }
  world_.Start();
  world_.Receive();
  field->ExecCommand(Show("2"));
  Wait(absl::Seconds(20));
  world_.Freeze();
  field->ExecCommand(Show("3"));
  Wait(absl::Seconds(2));
  world_.Thaw();
  Wait(absl::Seconds(13));
  EXPECT_EQ(world_.screen(), "3");
  EXPECT_TRUE(field->IsAvailable());
  world_.Die();
  field->ExecCommand(Show("4"));
  EXPECT_EQ(world_.requests(), 6);
  Close(std::move(field));
}

TEST_F(RendererClientTest, RunIsMeasuredFromItsAnswer) {
  world_.on_request = OnRequest::kAccept;
  auto field = NewField();
  for (int i = 1; i <= 5; ++i) {
    field->ExecCommand(Show("1"));
    EXPECT_EQ(world_.requests(), i);
    // A late start does not make a short run a long one.
    Wait(absl::Seconds(7));
    world_.Start();
    world_.Receive();
    Wait(absl::Seconds(25));
    world_.Die();
  }
  field->ExecCommand(Show("2"));
  EXPECT_EQ(world_.requests(), 5);
  Close(std::move(field));
}

TEST_F(RendererClientTest, ThrottledStartShowsOnlyTheLatest) {
  world_.on_request = OnRequest::kThrottle;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(3));
  world_.Die();
  field->ExecCommand(Show("2"));
  for (const char* label : {"3", "4", "5"}) {
    Wait(absl::Seconds(2));
    field->ExecCommand(Show(label));
  }
  EXPECT_EQ(world_.screen(), "");
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.received(), Labels({"1", "5"}));
  EXPECT_EQ(world_.requests(), 2);
  Close(std::move(field));
}

TEST_F(RendererClientTest, ThrottledStartAfterAHideShowsNothing) {
  world_.on_request = OnRequest::kThrottle;
  for (const bool close : {true, false}) {
    auto field = NewField();
    field->ExecCommand(Show("1"));
    Wait(absl::Seconds(3));
    const int requests = world_.requests();
    const size_t received = world_.received().size();
    world_.Die();
    field->ExecCommand(Show("2"));
    Wait(absl::Seconds(3));
    if (close) {
      Close(std::move(field));
    } else {
      EXPECT_TRUE(field->ExecCommand(Hide()));
    }
    Wait(absl::Seconds(20));
    EXPECT_EQ(world_.requests(), requests + 1);
    EXPECT_EQ(world_.received().size(), received);
    EXPECT_EQ(world_.screen(), "");
    EXPECT_EQ(world_.watches(), 0);
    if (field) Close(std::move(field));
    // The next start is not too soon.
    world_.Die();
    Wait(absl::Minutes(1));
  }
}

TEST_F(RendererClientTest, ThrottledStartShowsTheFieldMovedTo) {
  world_.on_request = OnRequest::kThrottle;
  auto a = NewField();
  auto b = NewField();
  a->ExecCommand(Show("1"));
  Wait(absl::Seconds(3));
  world_.Die();
  a->ExecCommand(Show("a"));
  Wait(absl::Seconds(2));
  b->Activate();
  b->ExecCommand(Show("b"));
  EXPECT_TRUE(a->ExecCommand(Hide()));
  Close(std::move(a));
  Wait(absl::Seconds(20));
  EXPECT_EQ(world_.received(), Labels({"1", "b"}));
  EXPECT_EQ(world_.screen(), "b");
  EXPECT_EQ(world_.requests(), 2);
  Close(std::move(b));
}

TEST_F(RendererClientTest, ThrottledStartHidesADisplayThatArrivesLate) {
  world_.on_request = OnRequest::kThrottle;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(3));
  // The next process will draw it, and nobody can tell yet.
  world_.DieOnNextDisplay();
  field->ExecCommand(Show("2"));
  Wait(absl::Seconds(2));
  EXPECT_EQ(world_.requests(), 2);
  EXPECT_FALSE(field->ExecCommand(Hide()));
  Close(std::move(field));
  Wait(absl::Seconds(20));
  EXPECT_EQ(world_.received(), Labels({"1", "2", "-"}));
  EXPECT_EQ(world_.screen(), "");
  EXPECT_EQ(world_.requests(), 2);
  EXPECT_EQ(world_.watches(), 0);
}

TEST_F(RendererClientTest, WallClockDoesNotMatter) {
  world_.on_request = OnRequest::kRefuse;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  world_.MoveWallClock(absl::Hours(1));
  field->ExecCommand(Show("2"));
  EXPECT_EQ(world_.requests(), 1);
  world_.MoveWallClock(-absl::Hours(24));
  field->ExecCommand(Show("3"));
  EXPECT_EQ(world_.requests(), 1);
  Wait(absl::Seconds(30));
  field->ExecCommand(Show("4"));
  EXPECT_EQ(world_.requests(), 2);
  Close(std::move(field));
}

TEST_F(RendererClientTest, SleepDoesNotGiveUpAHide) {
  auto field = NewField();
  Connect(*field);
  world_.DieOnNextDisplay();
  world_.HoldWatches(true);
  field->ExecCommand(Show("1"));
  EXPECT_FALSE(field->ExecCommand(Hide()));
  Close(std::move(field));
  world_.HoldWatches(false);
  world_.MoveWallClock(absl::Hours(8));
  Wait(absl::Seconds(2));
  EXPECT_EQ(world_.watches(), 1);
  world_.Start();
  world_.Receive();
  EXPECT_EQ(world_.screen(), "1");
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "");
}

// launchd may be slow, right after login for example.
TEST_F(RendererClientTest, InputAsksLaunchdOnceAndNeverRequests) {
  world_.receives_at_start = false;
  RendererCommand empty = Hide();
  empty.set_visible(true);
  auto field = NewField();
  const auto run = [&](const RendererCommand& command) {
    const int looks = world_.input_looks;
    field->ExecCommand(command);
    EXPECT_LE(world_.input_looks, looks + 1);
    Wait(absl::Seconds(1));
  };
  const auto run_all = [&] {
    run(OfType(RendererCommand::NOOP));
    run(Show("1"));
    run(empty);
    run(Show("2"));
    run(Hide());
    run(Hide());
  };
  // Not running, starting, running, lost, and gone.
  run_all();
  EXPECT_EQ(world_.requests(), 1);
  world_.Receive();
  Wait(absl::Seconds(40));
  run_all();
  run(Show("3"));
  world_.Die();
  run(empty);
  run_all();
  EXPECT_EQ(world_.requests(), 2);
  world_.Receive();
  Wait(absl::Seconds(40));
  run(Show("4"));
  world_.Die();
  world_.Start();
  run(empty);
  run_all();
  EXPECT_EQ(world_.input_requests, 0);
  Close(std::move(field));
}

TEST_F(RendererClientTest, ProcessThatEndsAfterActivateWaitsForTheRequest) {
  EXPECT_TRUE(link_->WaitForRequest(absl::ZeroDuration()));
  world_.SetAnswersRequests(false);
  auto field = NewField();
  field->Activate();
  // Neither this nor closing the field waits for launchd.
  field->ExecCommand(Show("1"));
  Close(std::move(field));
  EXPECT_FALSE(link_->WaitForRequest(absl::Milliseconds(50)));
  world_.SetAnswersRequests(true);
  EXPECT_TRUE(link_->WaitForRequest(absl::Seconds(5)));
  EXPECT_EQ(world_.request_pids.size(), 1);
}

// The rest of the process's life, in a child of its own.
void ActivateAndExit() {
  class SlowLaunchd : public FakeProcess {
   public:
    using FakeProcess::FakeProcess;
    bool Request() override {
      absl::SleepFor(absl::Milliseconds(300));
      std::cerr << "requested" << std::endl;
      return false;
    }
  };
  static World* world = new World("renderer_exit_test");
  RendererClient::CreateForTesting(RendererLink::ForThisProcess([] {
    return std::make_unique<SlowLaunchd>(*world);
  }))->Activate();
  std::exit(0);
}

TEST(RendererClientDeathTest, ExitWaitsForTheRequest) {
  GTEST_FLAG_SET(death_test_style, "threadsafe");
  EXPECT_EXIT(ActivateAndExit(), ::testing::ExitedWithCode(0), "requested");
}

TEST_F(RendererClientTest, CrashAtStartLeavesNothingInTheMailbox) {
  world_.receives_at_start = false;
  auto field = NewField();
  for (int i = 1; i <= 5; ++i) {
    field->ExecCommand(Show("1"));
    EXPECT_EQ(world_.requests(), i);
    Wait(absl::Milliseconds(1500));
    world_.Die();
    Wait(absl::Seconds(29));
  }
  // launchd would start it again for anything sent.
  EXPECT_TRUE(world_.noop_pids.empty());
  EXPECT_EQ(world_.unanswered_input, 0);
  field->ExecCommand(Show("2"));
  EXPECT_EQ(world_.requests(), 5);
  Close(std::move(field));
}

TEST_F(RendererClientTest, SilentLaunchdIsNotAFailure) {
  auto field = NewField();
  world_.launchd_silent = true;
  for (int i = 0; i < 6; ++i) {
    field->ExecCommand(Show("1"));
    Wait(absl::Seconds(31));
    EXPECT_EQ(world_.watches(), 0);
  }
  EXPECT_EQ(world_.requests(), 0);
  world_.launchd_silent = false;
  field->ExecCommand(Show("2"));
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "2");
  Close(std::move(field));
}

TEST_F(RendererClientTest, DisplayIsNotLostWhenLaunchdAnswersLate) {
  auto field = NewField();
  world_.launchd_silent = true;
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(2));
  EXPECT_EQ(world_.requests(), 0);
  world_.launchd_silent = false;
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.requests(), 1);
  EXPECT_EQ(world_.screen(), "1");
  Close(std::move(field));
}

TEST_F(RendererClientTest, HideIsNotAReasonToStartWhenLaunchdAnswersLate) {
  auto field = NewField();
  world_.launchd_silent = true;
  field->ExecCommand(Show("1"));
  field->ExecCommand(Hide());
  Wait(absl::Seconds(2));
  world_.launchd_silent = false;
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.requests(), 0);
  EXPECT_EQ(world_.watches(), 0);
  Close(std::move(field));
}

TEST_F(RendererClientTest, LateAnswerOfLaunchdKeepsTheInterval) {
  world_.on_request = OnRequest::kRefuse;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(5));
  EXPECT_EQ(world_.requests(), 1);
  world_.launchd_silent = true;
  field->ExecCommand(Show("2"));
  Wait(absl::Seconds(2));
  world_.launchd_silent = false;
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.requests(), 1);
  Close(std::move(field));
}

TEST_F(RendererClientTest, LostDisplayIsRequestedOnceOnItsOwn) {
  auto field = NewField();
  Connect(*field);
  const int requests = world_.requests();
  world_.receives_at_start = false;
  world_.DieOnNextDisplay();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(1));
  EXPECT_EQ(world_.requests(), requests + 1);
  // It fails again. No loop without another display.
  world_.Die();
  Wait(absl::Minutes(10));
  EXPECT_EQ(world_.requests(), requests + 1);
  EXPECT_EQ(world_.watches(), 0);
  Close(std::move(field));
}

TEST_F(RendererClientTest, ActivateRequestsBeforeItReturns) {
  world_.on_request = OnRequest::kAccept;
  auto field = NewField();
  EXPECT_FALSE(field->IsAvailable());
  EXPECT_TRUE(field->ExecCommand(OfType(RendererCommand::NOOP)));
  EXPECT_EQ(world_.requests(), 1);
  EXPECT_TRUE(field->Activate());
  EXPECT_EQ(world_.requests(), 1);
  world_.Start();
  world_.Receive();
  Wait(absl::Seconds(3));
  EXPECT_TRUE(field->IsAvailable());
  EXPECT_EQ(world_.received(), Labels());
  EXPECT_EQ(world_.watches(), 0);
  Close(std::move(field));
}

TEST_F(RendererClientTest, HideAloneNeverStarts) {
  auto field = NewField();
  EXPECT_TRUE(field->ExecCommand(Hide()));
  Wait(absl::Seconds(40));
  EXPECT_EQ(world_.requests(), 0);
  Close(std::move(field));
}

TEST_F(RendererClientTest, ShutdownNeverStarts) {
  auto field = NewField();
  EXPECT_TRUE(field->ExecCommand(OfType(RendererCommand::SHUTDOWN)));
  Wait(absl::Seconds(40));
  EXPECT_EQ(world_.requests(), 0);
  Close(std::move(field));
}

TEST_F(RendererClientTest, NotAskedUntilItWroteItsFile) {
  world_.receives_at_start = false;
  world_.file = IPCServerInfo{7, IPC_PROTOCOL_VERSION, kOldVersion};
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Milliseconds(1500));
  EXPECT_TRUE(world_.noop_pids.empty());
  world_.Receive();
  Wait(absl::Milliseconds(400));
  EXPECT_EQ(world_.noop_pids.size(), 1);
  EXPECT_EQ(world_.screen(), "1");
  Close(std::move(field));
}

TEST_F(RendererClientTest, LinkEndsWhileItsWatchRuns) {
  world_.receives_at_start = false;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Close(std::move(field));
  EXPECT_EQ(world_.watches(), 1);
  const absl::Time start = absl::Now();
  link_.reset();
  EXPECT_LT(absl::Now() - start, absl::Seconds(5));
}

// ---- A running renderer

TEST_F(RendererClientTest, ShowsAndHides) {
  auto field = NewField();
  Connect(*field);
  EXPECT_TRUE(field->ExecCommand(Show("1")));
  EXPECT_EQ(world_.screen(), "1");
  EXPECT_TRUE(field->ExecCommand(Hide()));
  EXPECT_EQ(Received(), Labels({"1", "-"}));
  EXPECT_EQ(world_.watches(), 0);
  Close(std::move(field));
}

TEST_F(RendererClientTest, AvailableOnlyWhileAnAnsweredRendererRuns) {
  auto field = NewField();
  world_.Start();
  EXPECT_FALSE(field->IsAvailable());
  Connect(*field);
  EXPECT_TRUE(field->IsAvailable());
  world_.Die();
  EXPECT_FALSE(field->IsAvailable());
  world_.Start();
  EXPECT_FALSE(field->IsAvailable());
  Close(std::move(field));
}

TEST_F(RendererClientTest, OneDisplayWaitsForTheStart) {
  auto field = NewField();
  EXPECT_TRUE(field->ExecCommand(Show("1")));
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.received(), Labels({"1"}));
  EXPECT_EQ(world_.requests(), 1);
  Close(std::move(field));
}

TEST_F(RendererClientTest, DisplayDrawnByALaterProcessIsHidden) {
  auto field = NewField();
  Connect(*field);
  world_.ReplaceBeforeNextCommand();
  EXPECT_TRUE(field->ExecCommand(Show("1")));
  EXPECT_EQ(world_.screen(), "1");
  EXPECT_FALSE(field->ExecCommand(Hide()));
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "");
  EXPECT_TRUE(field->IsAvailable());
  Close(std::move(field));
}

TEST_F(RendererClientTest, SoIsOneThatTookTheAnsweredOnesPlace) {
  world_.receives_at_start = false;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(1));
  world_.Receive();
  // Right before the NOOP.
  world_.ReplaceBeforeNextCommand();
  Wait(absl::Seconds(1));
  EXPECT_EQ(world_.screen(), "1");
  EXPECT_FALSE(field->ExecCommand(Hide()));
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "");
  Close(std::move(field));
}

TEST_F(RendererClientTest, UnansweredHideIsDeliveredEvenAfterTheFieldCloses) {
  auto field = NewField();
  Connect(*field);
  field->ExecCommand(Show("1"));
  world_.Freeze();
  EXPECT_FALSE(field->ExecCommand(Hide()));
  EXPECT_FALSE(field->ExecCommand(Hide()));
  EXPECT_EQ(world_.unanswered_input, 1);
  Close(std::move(field));
  Wait(absl::Seconds(3));
  world_.Thaw();
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "");
  EXPECT_EQ(world_.watches(), 0);
}

TEST_F(RendererClientTest, HideFollowsADisplayThatWasStillArriving) {
  auto field = NewField();
  Connect(*field);
  world_.DieOnNextDisplay();
  world_.HoldWatches(true);
  EXPECT_TRUE(field->ExecCommand(Show("1")));
  EXPECT_FALSE(field->ExecCommand(Hide()));
  world_.HoldWatches(false);
  // launchd starts it for the message left in the mailbox.
  world_.Start();
  world_.Receive();
  EXPECT_EQ(world_.screen(), "1");
  Wait(absl::Seconds(10));
  EXPECT_EQ(world_.screen(), "");
  Close(std::move(field));
}

TEST_F(RendererClientTest, HideFollowsALostDisplayAfterTheWatchEnded) {
  auto field = NewField();
  Connect(*field);
  world_.on_request = OnRequest::kRefuse;
  world_.DieOnNextDisplay();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(35));
  EXPECT_EQ(world_.watches(), 0);
  EXPECT_FALSE(field->ExecCommand(Hide()));
  world_.Start();
  world_.Receive();
  EXPECT_EQ(world_.screen(), "1");
  Wait(absl::Seconds(10));
  EXPECT_EQ(world_.screen(), "");
  Close(std::move(field));
}

TEST_F(RendererClientTest, DisplayAfterThatRequestsAtOnce) {
  auto field = NewField();
  Connect(*field);
  const int requests = world_.requests();
  world_.DieOnNextDisplay();
  world_.HoldWatches(true);
  field->ExecCommand(Show("1"));
  EXPECT_FALSE(field->ExecCommand(Hide()));
  world_.HoldWatches(false);
  Wait(absl::Seconds(20));
  EXPECT_EQ(world_.requests(), requests);
  world_.on_request = OnRequest::kAccept;
  field->ExecCommand(Show("2"));
  EXPECT_EQ(world_.requests(), requests + 1);
  // More than 30 seconds since the hide, less since the request.
  Wait(absl::Seconds(25));
  world_.Start();
  world_.Receive();
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "2");
  EXPECT_EQ(world_.requests(), requests + 1);
  Close(std::move(field));
}

TEST_F(RendererClientTest, WindowOfAFrozenRendererIsTheNextFieldsToHide) {
  auto a = NewField();
  auto b = NewField();
  Connect(*a);
  a->ExecCommand(Show("a"));
  world_.Freeze();
  b->ExecCommand(Show("b"));
  a->ExecCommand(Hide());
  EXPECT_FALSE(b->ExecCommand(Hide()));
  world_.Thaw();
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "");
  Close(std::move(a));
  Close(std::move(b));
}

TEST_F(RendererClientTest, HideWaitsAsLongAsTheRendererIsFrozen) {
  auto field = NewField();
  Connect(*field);
  field->ExecCommand(Show("1"));
  world_.Freeze();
  field->ExecCommand(Hide());
  Close(std::move(field));
  Wait(absl::Minutes(2));
  EXPECT_EQ(world_.watches(), 1);
  ASSERT_FALSE(world_.pauses.empty());
  EXPECT_EQ(world_.pauses.back(), absl::Seconds(5));
  world_.Thaw();
  Wait(absl::Seconds(6));
  EXPECT_EQ(world_.screen(), "");
  EXPECT_EQ(world_.watches(), 0);
}

TEST_F(RendererClientTest, DroppedDisplayStillTakesOverTheWindow) {
  world_.on_request = OnRequest::kRefuse;
  auto a = NewField();
  auto b = NewField();
  Connect(*a);
  world_.DieOnNextDisplay();
  a->ExecCommand(Show("a"));
  // Refused, so this display is dropped. a's may still arrive.
  b->ExecCommand(Show("b"));
  EXPECT_TRUE(a->ExecCommand(Hide()));
  EXPECT_FALSE(b->ExecCommand(Hide()));
  world_.Start();
  world_.Receive();
  EXPECT_EQ(world_.screen(), "a");
  Wait(absl::Seconds(6));
  EXPECT_EQ(world_.screen(), "");
  Close(std::move(a));
  Close(std::move(b));
}

TEST_F(RendererClientTest, VisibleWithoutOutputNeverStarts) {
  RendererCommand empty = Hide();
  empty.set_visible(true);
  auto field = NewField();
  EXPECT_TRUE(field->ExecCommand(empty));
  EXPECT_EQ(world_.requests(), 0);
  Connect(*field);
  EXPECT_TRUE(field->ExecCommand(empty));
  EXPECT_EQ(Received(), Labels({""}));
  Close(std::move(field));
}

TEST_F(RendererClientTest, LostCommandWithoutOutputNeverStarts) {
  RendererCommand empty = Hide();
  empty.set_visible(true);
  auto field = NewField();
  Connect(*field);
  const int requests = world_.requests();
  world_.DieOnNextDisplay();
  EXPECT_TRUE(field->ExecCommand(empty));
  Wait(absl::Minutes(10));
  EXPECT_EQ(world_.requests(), requests);
  EXPECT_EQ(world_.watches(), 0);
  Close(std::move(field));
}

// ---- Versions

TEST_F(RendererClientTest, FileOfThePreviousProcessDoesNotEndTheNewOne) {
  world_.file = IPCServerInfo{100, IPC_PROTOCOL_VERSION, kOldVersion};
  world_.Start();
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(1));
  world_.Receive();
  Wait(absl::Seconds(3));
  EXPECT_TRUE(world_.terminated.empty());
  EXPECT_EQ(world_.screen(), "1");
  Close(std::move(field));
}

TEST_F(RendererClientTest, RendererThatCannotWriteItsFileIsUsed) {
  world_.file = IPCServerInfo{100, IPC_PROTOCOL_VERSION, kOldVersion};
  world_.writes_file = false;
  world_.Start();
  world_.Receive();
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(4));
  EXPECT_TRUE(world_.terminated.empty());
  EXPECT_EQ(world_.screen(), "1");
  Close(std::move(field));
}

TEST_F(RendererClientTest, OldRendererIsReplacedOnceItHasEnded) {
  world_.version = kOldVersion;
  const uint32_t old = world_.Start();
  world_.Receive();
  world_.version = Version::GetMozcVersion();
  world_.ends_slowly = true;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.terminated, std::vector<uint32_t>({old}));
  EXPECT_EQ(world_.requests(), 0);
  world_.Die();
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.request_pids, std::vector<uint32_t>({0}));
  EXPECT_EQ(world_.received(), Labels({"1"}));
  Close(std::move(field));
}

TEST_F(RendererClientTest, OldRenderersAreReplacedAsOftenAsNeeded) {
  world_.version = kOldVersion;
  auto field = NewField();
  for (int i = 0; i < 8; ++i) {
    field->ExecCommand(Show("1"));
    Wait(absl::Seconds(15));
  }
  EXPECT_GE(world_.terminated.size(), 3);
  for (size_t i = 1; i < world_.termination_times.size(); ++i) {
    EXPECT_GE(world_.termination_times[i] - world_.termination_times[i - 1],
              absl::Seconds(30));
  }
  EXPECT_EQ(world_.received(), Labels());
  world_.version = Version::GetMozcVersion();
  Wait(absl::Seconds(31));
  field->ExecCommand(Show("2"));
  Wait(absl::Seconds(6));
  EXPECT_EQ(world_.screen(), "2");
  Close(std::move(field));
}

TEST_F(RendererClientTest, InstalledOldRendererIsNotReplacedOnItsOwn) {
  world_.version = kOldVersion;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Minutes(20));
  EXPECT_EQ(world_.requests(), 1);
  EXPECT_EQ(world_.terminated.size(), 1);
  EXPECT_EQ(world_.watches(), 0);
  // While the user types, as often as any start that fails.
  for (int i = 0; i < 4 * 60; ++i) {
    field->ExecCommand(Show("2"));
    Wait(absl::Seconds(5));
  }
  // Four more at 30 seconds, then one every 5 minutes.
  EXPECT_EQ(world_.requests(), 1 + 4 + 3);
  EXPECT_EQ(world_.terminated.size(), 1 + 4 + 3);
  EXPECT_EQ(world_.received(), Labels());
  Close(std::move(field));
}

TEST_F(RendererClientTest, OldRendererThatDoesNotEndIsEndedAgain) {
  world_.version = kOldVersion;
  world_.Start();
  world_.Receive();
  world_.version = Version::GetMozcVersion();
  world_.ends_slowly = true;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Minutes(4));
  field->ExecCommand(Show("2"));
  EXPECT_EQ(world_.terminated.size(), 5);
  Wait(absl::Minutes(5));
  EXPECT_EQ(world_.terminated.size(), 6);
  EXPECT_EQ(world_.requests(), 0);
  EXPECT_EQ(world_.received(), Labels());
  world_.Die();
  Wait(absl::Seconds(10));
  EXPECT_EQ(world_.received(), Labels({"2"}));
  Close(std::move(field));
}

TEST_F(RendererClientTest, OldRendererAfterAnAnswerIsEndedAtTheInterval) {
  auto field = NewField();
  Connect(*field);
  world_.Die();
  world_.version = kOldVersion;
  world_.ends_slowly = true;
  world_.Start();
  world_.Receive();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(25));
  EXPECT_EQ(world_.terminated.size(), 1);
  Wait(absl::Seconds(10));
  EXPECT_EQ(world_.terminated.size(), 2);
  EXPECT_EQ(world_.received().size(), before_);
  Close(std::move(field));
}

TEST_F(RendererClientTest, ProcessThatTookTheOldOnesPlaceIsNotEnded) {
  world_.version = kOldVersion;
  world_.Start();
  world_.Receive();
  world_.version = Version::GetMozcVersion();
  auto field = NewField();
  // After the watch looked and before it looks again to end the process.
  world_.after_look = [this] {
    world_.after_look = [this] {
      world_.DieLocked();
      world_.StartLocked();
    };
  };
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(1));
  EXPECT_TRUE(world_.terminated.empty());
  world_.Receive();
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "1");
  Close(std::move(field));
}

TEST_F(RendererClientTest, NewerProductVersionIsUsed) {
  world_.version = kNewVersion;
  auto field = NewField();
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.screen(), "1");
  EXPECT_TRUE(world_.terminated.empty());
  Close(std::move(field));
}

TEST_F(RendererClientTest, NewerProtocolIsReportedOnceForAllFields) {
  world_.protocol = IPC_PROTOCOL_VERSION + 1;
  auto a = NewField();
  auto b = NewField();
  a->ExecCommand(Show("a"));
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.mismatches_shown, 1);
  b->ExecCommand(Show("b"));
  EXPECT_EQ(world_.watches(), 0);
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.mismatches_shown, 1);
  EXPECT_EQ(world_.received(), Labels());
  EXPECT_TRUE(world_.terminated.empty());
  Close(std::move(a));
  Close(std::move(b));
}

TEST_F(RendererClientTest, SuppressedErrorIsNotShown) {
  world_.protocol = IPC_PROTOCOL_VERSION + 1;
  auto field = NewField();
  field->set_suppress_error_dialog(true);
  field->ExecCommand(Show("1"));
  Wait(absl::Seconds(3));
  EXPECT_EQ(world_.mismatches_shown, 0);
  Close(std::move(field));
}

// For the thread sanitizer: the watch really runs beside the input.
TEST_F(RendererClientTest, InputAndWatchRunTogether) {
  world_.RunFreely();
  auto field = NewField();
  for (int i = 0; i < 300; ++i) {
    field->ExecCommand(Show(absl::StrCat(i)));
    if (i % 3 == 0) field->ExecCommand(Hide());
    if (i % 7 == 0) world_.Freeze();
    if (i % 7 == 3) world_.Thaw();
    field->IsAvailable();
  }
  world_.Thaw();
  field->ExecCommand(Show("last"));
  for (int i = 0; i < 5000 && world_.screen() != "last"; ++i) {
    absl::SleepFor(absl::Milliseconds(1));
  }
  EXPECT_EQ(world_.screen(), "last");
}

}  // namespace
}  // namespace renderer
}  // namespace mozc
