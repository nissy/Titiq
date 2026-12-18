// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "renderer/mac/latest_command.h"

#import <AppKit/AppKit.h>

#include <chrono>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include "testing/gunit.h"

namespace mozc::renderer::mac {
namespace {

// Runs this thread's run loop in the default mode until nothing is signalled.
void Drain() {
  for (int i = 0; i < 100; ++i) {
    if (CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true) == kCFRunLoopRunTimedOut) return;
  }
}

TEST(LatestCommandTest, OnlyTheLatestOfManyRunsAndOnce) {
  std::vector<std::string> ran;
  LatestCommand latest(CFRunLoopGetCurrent(), [&](std::string c) { ran.push_back(c); });
  EXPECT_TRUE(latest.Post("1"));
  EXPECT_TRUE(latest.Post("2"));
  EXPECT_TRUE(latest.Post("3"));
  Drain();
  EXPECT_EQ(ran, std::vector<std::string>({"3"}));
  Drain();
  EXPECT_EQ(ran.size(), 1u);
}

// An empty command is a command, not "nothing pending".
TEST(LatestCommandTest, AnEmptyCommandStillRuns) {
  std::vector<std::string> ran;
  LatestCommand latest(CFRunLoopGetCurrent(), [&](std::string c) { ran.push_back(c); });
  EXPECT_TRUE(latest.Post(""));
  Drain();
  EXPECT_EQ(ran, std::vector<std::string>({""}));
}

// Codex: a command that arrives while one runs is not lost.
TEST(LatestCommandTest, ACommandPostedWhileOneRunsRunsNext) {
  std::vector<std::string> ran;
  std::unique_ptr<LatestCommand> latest;
  latest = std::make_unique<LatestCommand>(CFRunLoopGetCurrent(), [&](std::string c) {
    ran.push_back(c);
    if (c == "first") {
      // From another thread, as the IPC thread does, while this one draws.
      std::thread([&] { EXPECT_TRUE(latest->Post("second")); }).join();
    }
  });
  EXPECT_TRUE(latest->Post("first"));
  Drain();
  EXPECT_EQ(ran, std::vector<std::string>({"first", "second"}));
}

TEST(LatestCommandTest, PostsFromAnotherThreadWakeTheRunLoop) {
  std::vector<std::string> ran;
  CFRunLoopRef loop = CFRunLoopGetCurrent();
  LatestCommand latest(loop, [&](std::string c) {
    ran.push_back(c);
    CFRunLoopStop(loop);
  });
  // Posts only once the run loop sleeps, so that only the wake-up can end it.
  std::thread poster([&] {
    const auto limit = std::chrono::steady_clock::now() + std::chrono::seconds(4);
    while (!CFRunLoopIsWaiting(loop) && std::chrono::steady_clock::now() < limit) {
      std::this_thread::yield();
    }
    // Posts even if the wait was not seen, so the run loop below still ends.
    EXPECT_TRUE(CFRunLoopIsWaiting(loop)) << "the run loop never slept";
    EXPECT_TRUE(latest.Post("hide"));
  });
  // Waits in the run loop; only the post can end it before the limit.
  CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5, false);
  poster.join();
  EXPECT_EQ(ran, std::vector<std::string>({"hide"}));
}

// It runs in every common mode, e.g. while a menu tracks. AppKit makes the
// tracking mode common in the renderer; this test process has no NSApp.
TEST(LatestCommandTest, RunsInTheEventTrackingMode) {
  CFRunLoopAddCommonMode(CFRunLoopGetCurrent(), (__bridge CFStringRef)NSEventTrackingRunLoopMode);
  std::vector<std::string> ran;
  LatestCommand latest(CFRunLoopGetCurrent(), [&](std::string c) { ran.push_back(c); });
  EXPECT_TRUE(latest.Post("shown"));
  CFRunLoopRunInMode((__bridge CFStringRef)NSEventTrackingRunLoopMode, 0, true);
  EXPECT_EQ(ran, std::vector<std::string>({"shown"}));
}

// Codex: drawing can run the run loop again. A newer command must not run
// inside an older one, or the older one would finish last.
TEST(LatestCommandTest, ANewerCommandWaitsForANestedRunLoopToEnd) {
  std::vector<std::string> ran;
  std::unique_ptr<LatestCommand> latest;
  latest = std::make_unique<LatestCommand>(CFRunLoopGetCurrent(), [&](std::string c) {
    ran.push_back(c + " start");
    if (c == "show") {
      EXPECT_TRUE(latest->Post("hide"));
      CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true);
    }
    ran.push_back(c + " end");
  });
  EXPECT_TRUE(latest->Post("show"));
  Drain();
  EXPECT_EQ(ran, std::vector<std::string>({"show start", "show end", "hide start", "hide end"}));
}

// Close drops what is pending, so nothing runs later.
TEST(LatestCommandTest, NothingRunsAfterClose) {
  std::vector<std::string> ran;
  LatestCommand latest(CFRunLoopGetCurrent(), [&](std::string c) { ran.push_back(c); });
  EXPECT_TRUE(latest.Post("pending"));
  latest.Close();
  EXPECT_FALSE(latest.Post("late"));
  Drain();
  EXPECT_TRUE(ran.empty());
}

TEST(LatestCommandTest, NothingRunsAfterItIsGone) {
  std::vector<std::string> ran;
  {
    LatestCommand latest(CFRunLoopGetCurrent(), [&](std::string c) { ran.push_back(c); });
    EXPECT_TRUE(latest.Post("pending"));
  }
  Drain();
  EXPECT_TRUE(ran.empty());
}

}  // namespace
}  // namespace mozc::renderer::mac
