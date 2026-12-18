// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "mac/swift_input/RendererLayout.h"

#include <optional>

#include "protocol/renderer_command.pb.h"
#include "testing/gunit.h"

namespace titiq {
namespace {

using mozc::commands::RendererCommand;

Rectangle Box(int left, int top) {
  Rectangle box;
  box.set_left(left);
  box.set_top(top);
  box.set_right(left + 10);
  box.set_bottom(top + 20);
  return box;
}

LineMeasure Line(int left, std::optional<bool> vertical = std::nullopt) {
  return LineMeasure{Box(left, 100), vertical};
}

bool HasDirection(const RendererCommand &command) {
  return command.application_info().composition_target().has_vertical_writing();
}

// #211: a candidate position in code points becomes UTF-16 units.
TEST(RendererLayoutOffsetTest, CodePointsBecomeUTF16Units) {
  EXPECT_EQ(UTF16Offset(u"いい天気", 2), 2u);
  EXPECT_EQ(UTF16Offset(u"\U0001F600天気", 1), 2u);
  EXPECT_EQ(UTF16Offset(u"\U00020BB7野家", 2), 3u);
  EXPECT_EQ(UTF16Offset(u"天気", 5), 2u);
  EXPECT_EQ(UTF16Offset(u"", 0), 0u);
}

// #282: a rectangle is used only when the range the application answered
// holds the character.
TEST(RendererLayoutActualRangeTest, OnlyAnAnsweredRangeWithTheCharacterIsUsed) {
  constexpr uint64_t kNotFound = 0x7fffffffffffffff;  // NSNotFound
  EXPECT_TRUE(RangeCovers(5, 5, 1, kNotFound));
  // Widened to a whole composed character, or a line, around it.
  EXPECT_TRUE(RangeCovers(5, 4, 2, kNotFound));
  EXPECT_TRUE(RangeCovers(5, 0, 64, kNotFound));
  EXPECT_FALSE(RangeCovers(5, kNotFound, 0, kNotFound));
  EXPECT_FALSE(RangeCovers(5, kNotFound, 1, kNotFound));
  EXPECT_FALSE(RangeCovers(5, 6, 1, kNotFound));
  EXPECT_FALSE(RangeCovers(5, 4, 1, kNotFound));
  EXPECT_FALSE(RangeCovers(5, 5, 0, kNotFound));
  EXPECT_TRUE(RangeCovers(kNotFound - 1, kNotFound - 2, 2, kNotFound));
}

// #211: a held prefix that grows in the same edit moves the reading, so its
// left edge is measured again; the direction stays with the edit.
TEST(RendererLayoutHeldTest, GrowingHeldPrefixForgetsTheReadingOnly) {
  LayoutMemory memory;
  FollowEdit(memory, 1, 0);
  memory.readingLeft = 40;
  memory.vertical = true;
  FollowEdit(memory, 1, 0);
  EXPECT_EQ(memory.readingLeft, 40);
  FollowEdit(memory, 1, 3);
  EXPECT_FALSE(memory.readingLeft.has_value());
  EXPECT_EQ(memory.vertical, true);
  // A hide in the same edit keeps the reading's left edge.
  memory.readingLeft = 55;
  FollowEdit(memory, 1);
  EXPECT_EQ(memory.readingLeft, 55);
  EXPECT_EQ(memory.held, 3u);
  memory.readingLeft = 70;
  FollowEdit(memory, 2, 3);
  EXPECT_FALSE(memory.readingLeft.has_value());
  EXPECT_FALSE(memory.vertical.has_value());
}

// Both live settings: a live reading also measures the ruby.
class RendererLayoutTest : public ::testing::TestWithParam<bool> {};

// #259: an unstated direction is left to the renderer's shape inference.
TEST_P(RendererLayoutTest, UnstatedDirectionIsNotWritten) {
  LayoutMemory memory;
  FollowEdit(memory, 1);
  RendererCommand command;
  ASSERT_TRUE(ComposeLayout({Line(50)}, GetParam(), command, memory));
  EXPECT_FALSE(HasDirection(command));
  EXPECT_FALSE(IsVertical(memory, 1));
}

// #259: a stated direction lasts for its edit, across a hidden window and
// a display that does not state it, and ends with the edit.
TEST_P(RendererLayoutTest, StatedDirectionLastsForItsEdit) {
  LayoutMemory memory;
  FollowEdit(memory, 1);
  RendererCommand first;
  ASSERT_TRUE(ComposeLayout({Line(50, true)}, GetParam(), first, memory));
  EXPECT_TRUE(first.application_info().composition_target().vertical_writing());
  EXPECT_TRUE(IsVertical(memory, 1));

  Withdraw(memory);
  FollowEdit(memory, 1);
  EXPECT_TRUE(IsVertical(memory, 1));
  RendererCommand second;
  ASSERT_TRUE(ComposeLayout({Line(60)}, GetParam(), second, memory));
  EXPECT_TRUE(second.application_info().composition_target().vertical_writing());

  // A request for another edit, or for none, is not vertical.
  EXPECT_FALSE(IsVertical(memory, 2));
  EXPECT_FALSE(IsVertical(memory, std::nullopt));
  FollowEdit(memory, 2);
  RendererCommand third;
  ASSERT_TRUE(ComposeLayout({Line(70)}, GetParam(), third, memory));
  EXPECT_FALSE(HasDirection(third));
  EXPECT_FALSE(IsVertical(memory, 1));
}

// No edit is never the same edit as another display with no edit.
TEST_P(RendererLayoutTest, NoEditNeverKeepsADirection) {
  LayoutMemory memory;
  FollowEdit(memory, std::nullopt);
  RendererCommand first;
  ASSERT_TRUE(ComposeLayout({Line(50, true)}, GetParam(), first, memory));
  EXPECT_FALSE(IsVertical(memory, std::nullopt));
  FollowEdit(memory, std::nullopt);
  RendererCommand second;
  ASSERT_TRUE(ComposeLayout({Line(60)}, GetParam(), second, memory));
  EXPECT_FALSE(HasDirection(second));
}

// #260: a shown window stays at its last line when the application cannot
// answer, without the ruby, word bounds or correction of an earlier display.
TEST_P(RendererLayoutTest, ShownWindowKeepsItsLastLine) {
  const bool reading = GetParam();
  LayoutMemory memory;
  FollowEdit(memory, 1);
  LayoutMeasures measured{Line(60, false), Line(40), Box(60, 100), Box(80, 100)};
  RendererCommand first;
  ASSERT_TRUE(ComposeLayout(measured, reading, first, memory));
  EXPECT_EQ(first.preedit_rectangle().left(), 60);
  EXPECT_EQ(first.has_ruby_preedit_rectangle(), reading);
  EXPECT_TRUE(first.has_conversion_status_preedit_bounds());
  EXPECT_TRUE(first.has_correction_rectangle());

  RendererCommand second;
  ASSERT_TRUE(ComposeLayout({}, reading, second, memory));
  EXPECT_EQ(second.preedit_rectangle().left(), 60);
  EXPECT_FALSE(second.has_ruby_preedit_rectangle());
  EXPECT_FALSE(second.has_conversion_status_preedit_bounds());
  EXPECT_FALSE(second.has_correction_rectangle());
  EXPECT_TRUE(HasDirection(second));
  EXPECT_FALSE(second.application_info().composition_target().vertical_writing());
}

// #260: a window that is not shown does not appear at an old position.
TEST_P(RendererLayoutTest, HiddenWindowNeedsAMeasuredLine) {
  LayoutMemory memory;
  RendererCommand never;
  EXPECT_FALSE(ComposeLayout({}, GetParam(), never, memory));
  RendererCommand shown;
  ASSERT_TRUE(ComposeLayout({Line(60)}, GetParam(), shown, memory));
  Withdraw(memory);
  RendererCommand after;
  EXPECT_FALSE(ComposeLayout({}, GetParam(), after, memory));
}

// A live reading keeps the list at the line where the reading began.
TEST_P(RendererLayoutTest, ReadingKeepsItsLeftEdge) {
  const bool reading = GetParam();
  LayoutMemory memory;
  RendererCommand command;
  ASSERT_TRUE(ComposeLayout({Line(60)}, reading, command, memory));
  EXPECT_EQ(memory.readingLeft.has_value(), reading);
  Withdraw(memory);
  EXPECT_FALSE(memory.readingLeft.has_value());
}

// The line at the candidate position states the direction; the ruby's line
// only when that one states none.
TEST(RendererLayoutReading, LineStatesTheDirectionBeforeTheRuby) {
  LayoutMemory memory;
  FollowEdit(memory, 1);
  RendererCommand command;
  ASSERT_TRUE(ComposeLayout({Line(50, false), Line(40, true)}, true, command, memory));
  EXPECT_FALSE(IsVertical(memory, 1));
  RendererCommand second;
  ASSERT_TRUE(ComposeLayout({Line(50), Line(40, true)}, true, second, memory));
  EXPECT_TRUE(IsVertical(memory, 1));
}

// A reading's left edge ends with its edit, and with a display that is not
// a reading even when the line could not be measured.
TEST(RendererLayoutReading, LeftEdgeEndsWithTheReading) {
  LayoutMemory memory;
  FollowEdit(memory, 1);
  RendererCommand reading;
  ASSERT_TRUE(ComposeLayout({Line(60)}, true, reading, memory));
  ASSERT_TRUE(memory.readingLeft.has_value());
  RendererCommand failed;
  ASSERT_TRUE(ComposeLayout({}, false, failed, memory));
  EXPECT_FALSE(memory.readingLeft.has_value());
  RendererCommand again;
  ASSERT_TRUE(ComposeLayout({Line(60)}, true, again, memory));
  FollowEdit(memory, 2);
  EXPECT_FALSE(memory.readingLeft.has_value());
}

INSTANTIATE_TEST_SUITE_P(BothLiveSettings, RendererLayoutTest, ::testing::Bool());

}  // namespace
}  // namespace titiq
