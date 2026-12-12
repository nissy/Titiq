// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "mac/live_editor_run.h"

#include "testing/gunit.h"

namespace mozc::mac::live_editor {
namespace {

TEST(LiveEditorRunTest, StopCancelsNewWorkAndRetries) {
  ScenarioQueue queue({"earlier", "unsafe", "running", "next"}, 3);
  const Attempt earlier = queue.Take();
  const Attempt unsafe = queue.Take();
  const Attempt running = queue.Take();
  EXPECT_FALSE(queue.Finish(earlier, 1, "FAIL"));
  EXPECT_TRUE(queue.Finish(unsafe, kSafetyStop, "FAIL"));
  EXPECT_TRUE(queue.Finish(running, 1, "FAIL"));
  EXPECT_TRUE(queue.stopped());
  EXPECT_FALSE(queue.CanLaunch(0));
  ASSERT_EQ(queue.pending().size(), 2);
  EXPECT_FALSE(queue.pending().front().retry);
  EXPECT_EQ(queue.pending().back().name, "earlier");
  EXPECT_TRUE(queue.pending().back().retry);
}

TEST(LiveEditorRunTest, SafetyStopDoesNotDependOnJsonOrParallelism) {
  for (int jobs : {1, 4}) {
    for (const char* status : {"", "KNOWN", "PASS", "FAIL"}) {
      ScenarioQueue queue({"unsafe", "next"}, jobs);
      EXPECT_TRUE(queue.Finish(queue.Take(), kSafetyStop, status));
      EXPECT_FALSE(queue.CanLaunch(0));
    }
  }
}

TEST(LiveEditorRunTest, StopDuringRetryEndsRun) {
  ScenarioQueue queue({"first", "second"}, 2);
  EXPECT_FALSE(queue.Finish(queue.Take(), 1, "FAIL"));
  EXPECT_FALSE(queue.Finish(queue.Take(), 1, "FAIL"));
  EXPECT_FALSE(queue.CanLaunch(1));
  ASSERT_TRUE(queue.CanLaunch(0));
  const Attempt retry = queue.Take();
  EXPECT_TRUE(retry.retry);
  EXPECT_TRUE(queue.Finish(retry, kSafetyStop, "FAIL"));
  EXPECT_FALSE(queue.CanLaunch(0));
}

TEST(LiveEditorRunTest, ScorerStartupFailureIsFinalEvenInParallel) {
  ScenarioQueue queue({"unavailable", "not_configured", "next"}, 2);
  EXPECT_TRUE(queue.Finish(queue.Take(), 2, "FAIL"));
  EXPECT_TRUE(queue.Finish(queue.Take(), 0, "SKIP"));
  ASSERT_TRUE(queue.CanLaunch(0));
  EXPECT_EQ(queue.Take().name, "next");
  EXPECT_FALSE(queue.CanLaunch(0));
}

TEST(LiveEditorRunTest, OnlyOrdinaryParallelFailuresGetOneRetry) {
  ScenarioQueue queue({"check", "crash", "missing", "known"}, 4);
  EXPECT_FALSE(queue.Finish(queue.Take(), 1, "FAIL"));
  EXPECT_TRUE(queue.Finish(queue.Take(), 9, ""));
  EXPECT_TRUE(queue.Finish(queue.Take(), 1, ""));
  EXPECT_TRUE(queue.Finish(queue.Take(), 0, "KNOWN"));
  EXPECT_TRUE(queue.Finish(queue.Take(), 1, "FAIL"));
  EXPECT_FALSE(queue.CanLaunch(0));
  ScenarioQueue single({"check"}, 1);
  EXPECT_TRUE(single.Finish(single.Take(), 1, "FAIL"));
  EXPECT_FALSE(single.CanLaunch(0));
}

}  // namespace
}  // namespace mozc::mac::live_editor
