// Copyright 2026, Titiq authors.
// All rights reserved.

#include "renderer/mac/mac_window_levels.h"

#import <AppKit/AppKit.h>

#include <cstdint>
#include <limits>
#include <optional>

#include "testing/gunit.h"

namespace mozc {
namespace renderer {
namespace mac {
namespace {

constexpr int64_t kPopup = 101;     // NSPopUpMenuWindowLevel
constexpr int64_t kCeiling = 1000;  // kCGScreenSaverWindowLevel

TEST(MacWindowLevelsTest, BaseLevelByClientLevel) {
  struct Case {
    std::optional<int32_t> client;
    int64_t base;
  };
  for (const Case &c : {
           Case{std::nullopt, kPopup},  // Unknown: as before.
           Case{-20, kPopup},           // kCGBackstopMenuLevel.
           Case{0, kPopup},             // A normal window.
           Case{24, kPopup},            // The menu bar: still above it.
           Case{98, kPopup},            // The shadow at 99 stays above 98.
           Case{99, 102},               // The first client the stack moves for.
           Case{101, 104},              // A pop-up menu.
           Case{103, 106},
           Case{994, 997},              // The top panel at 999.
           Case{995, kPopup},           // The top panel would reach 1000.
           Case{1000, kPopup},          // A screen saver: never covered.
           Case{std::numeric_limits<int32_t>::max(), kPopup},
           Case{std::numeric_limits<int32_t>::min(), kPopup},
       }) {
    EXPECT_EQ(CandidateBaseLevel(c.client, kPopup, kCeiling), c.base)
        << (c.client ? *c.client : -1);
  }
}

TEST(MacWindowLevelsTest, EveryPanelAndShadowIsAboveAHighClient) {
  for (int32_t client : {99, 101, 500, 994}) {
    const WindowLevels levels = LevelsForClient(client);
    EXPECT_GT(levels.shadow, client);
    EXPECT_LT(levels.shadow, levels.infolist);
    EXPECT_LT(levels.infolist, levels.candidate);
    EXPECT_LT(levels.candidate, levels.cascading);
    EXPECT_LT(levels.cascading, levels.correction);
    EXPECT_EQ(levels.correction, levels.ruby);
    EXPECT_LT(levels.ruby, kCeiling);
  }
}

TEST(MacWindowLevelsTest, UsualLevelsAreTheFixedOnes) {
  const WindowLevels levels = UsualLevels();
  EXPECT_EQ(levels.candidate, NSPopUpMenuWindowLevel);
  EXPECT_EQ(levels.shadow, 99);
  EXPECT_EQ(levels.infolist, 100);
  EXPECT_EQ(levels.candidate, 101);
  EXPECT_EQ(levels.cascading, 102);
  EXPECT_EQ(levels.correction, 103);
  EXPECT_EQ(levels.ruby, 103);
  EXPECT_EQ(LevelsForClient(std::nullopt), levels);
  EXPECT_EQ(LevelsForClient(0), levels);
  // The system levels LevelsForClient uses are those the table assumes.
  EXPECT_EQ(LevelsForClient(995), levels);
  EXPECT_NE(LevelsForClient(994), levels);
}

}  // namespace
}  // namespace mac
}  // namespace renderer
}  // namespace mozc
