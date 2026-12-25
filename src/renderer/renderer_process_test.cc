// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "renderer/renderer_process.h"

#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

#include <cstdint>
#include <optional>
#include <string>

#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "base/version.h"
#include "ipc/ipc.h"
#include "ipc/ipc_test_util.h"
#include "protocol/renderer_command.pb.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc {
namespace renderer {
namespace {

constexpr char kName[] = "renderer_process_test";

// Launchd is not used here: Request() and Look() need an installed renderer.
class RendererProcessTest : public testing::TestWithTempUserProfile {};

class Server : public IPCServer {
 public:
  Server() : IPCServer(kName, 1, absl::Seconds(1)) {}

  bool Process(absl::string_view request, std::string* response) override {
    absl::MutexLock lock(mutex_);
    response->clear();
    if (!last_.ParseFromString(request)) return false;
    return last_.type() != commands::RendererCommand::SHUTDOWN;
  }

  commands::RendererCommand last() {
    absl::MutexLock lock(mutex_);
    return last_;
  }

 private:
  absl::Mutex mutex_;
  commands::RendererCommand last_;
};

commands::RendererCommand OfType(commands::RendererCommand::CommandType type) {
  commands::RendererCommand command;
  command.set_type(type);
  return command;
}

#ifdef __APPLE__
TEST_F(RendererProcessTest, OnlyAnAnswerCountsAsSent) {
  IPCClientFactoryOnMemory clients;
  SystemRendererProcess process(kName, &clients);
  EXPECT_FALSE(process.ReadInfo().has_value());

  Server server;
  server.SetMachPortManager(clients.OnMemoryPortManager());
  const std::optional<IPCServerInfo> info = process.ReadInfo();
  ASSERT_TRUE(info.has_value());
  EXPECT_EQ(info->process_id, static_cast<uint32_t>(getpid()));
  EXPECT_EQ(info->product_version, Version::GetMozcVersion());

  // It exists and takes messages, but does not receive yet. The input waits
  // for the timeout only.
  const absl::Time start = absl::Now();
  EXPECT_FALSE(process.Send(OfType(commands::RendererCommand::NOOP)));
  EXPECT_LT(absl::Now() - start, absl::Seconds(2));

  server.LoopAndReturn();
  commands::RendererCommand show = OfType(commands::RendererCommand::UPDATE);
  show.set_visible(true);
  EXPECT_TRUE(process.Send(show));
  EXPECT_TRUE(server.last().visible());
  process.Send(OfType(commands::RendererCommand::SHUTDOWN));
  server.Wait();
}
#endif  // __APPLE__

TEST_F(RendererProcessTest, TerminatesTheGivenProcess) {
  const pid_t child = fork();
  ASSERT_GE(child, 0);
  if (child == 0) {
    while (true) pause();
  }
  SystemRendererProcess(kName).Terminate(static_cast<uint32_t>(child));
  int status = 0;
  ASSERT_EQ(waitpid(child, &status, 0), child);
  EXPECT_TRUE(WIFSIGNALED(status));
  EXPECT_EQ(WTERMSIG(status), SIGKILL);
}

TEST_F(RendererProcessTest, WakeEndsThePauseOnce) {
  SystemRendererProcess process(kName);
  // Before the pause.
  process.Wake();
  const absl::Duration start = process.Uptime();
  process.Pause(absl::Seconds(60));
  EXPECT_LT(process.Uptime() - start, absl::Seconds(30));

  const absl::Duration next = process.Uptime();
  process.Pause(absl::Milliseconds(50));
  EXPECT_GE(process.Uptime() - next, absl::Milliseconds(40));

  // During the pause.
  const absl::Duration last = process.Uptime();
  process.StartWatch([&process] { process.Pause(absl::Seconds(60)); });
  absl::SleepFor(absl::Milliseconds(50));
  process.Wake();
  process.JoinWatch();
  EXPECT_LT(process.Uptime() - last, absl::Seconds(30));
}

}  // namespace
}  // namespace renderer
}  // namespace mozc
