#include "session/zenz_context_selector.h"

#include "testing/gunit.h"

namespace mozc {
namespace session {
namespace {

TEST(ZenzContextSelectorTest,
     LeftCrossesSingleLfWithinSameParagraph) {
  const ZenzContextSelector selector;

  EXPECT_EQ(
      selector.SelectLeft(
          "前の行\n現在の文脈",
          128),
      "前の行\n現在の文脈");
}

TEST(ZenzContextSelectorTest,
     LeftCrossesSingleCrLfWithinSameParagraph) {
  const ZenzContextSelector selector;

  EXPECT_EQ(
      selector.SelectLeft(
          "前の行\r\n現在の文脈",
          128),
      "前の行\r\n現在の文脈");
}

TEST(ZenzContextSelectorTest,
     LeftStopsAtBlankLine) {
  const ZenzContextSelector selector;

  EXPECT_EQ(
      selector.SelectLeft(
          "前の段落\n\n現在の段落",
          128),
      "現在の段落");
}

TEST(ZenzContextSelectorTest,
     LeftStopsAtCrLfBlankLine) {
  const ZenzContextSelector selector;

  EXPECT_EQ(
      selector.SelectLeft(
          "前の段落\r\n\r\n現在の段落",
          128),
      "現在の段落");
}

TEST(ZenzContextSelectorTest,
     LeftTreatsWhitespaceOnlyLineAsParagraphBoundary) {
  const ZenzContextSelector selector;

  EXPECT_EQ(
      selector.SelectLeft(
          "前の段落\n  \t\n現在の段落",
          128),
      "現在の段落");
}

TEST(ZenzContextSelectorTest,
     LeftTreatsIdeographicSpaceOnlyLineAsParagraphBoundary) {
  const ZenzContextSelector selector;

  EXPECT_EQ(
      selector.SelectLeft(
          "前の段落\n　\n現在の段落",
          128),
      "現在の段落");
}

TEST(ZenzContextSelectorTest,
     LeftSentenceTerminatorIsNotHardBoundary) {
  const ZenzContextSelector selector;

  EXPECT_EQ(
      selector.SelectLeft(
          "方式Aを提案した。その方法では",
          128),
      "方式Aを提案した。その方法では");
}

TEST(ZenzContextSelectorTest,
     LeftBudgetIsAppliedAfterParagraphSelection) {
  const ZenzContextSelector selector;

  EXPECT_EQ(
      selector.SelectLeft(
          "前の段落\n\n甲乙丙丁",
          2),
      "丙丁");
}

TEST(ZenzContextSelectorTest,
     LeftBudgetPreservesUnicodeCodepointBoundaries) {
  const ZenzContextSelector selector;

  EXPECT_EQ(
      selector.SelectLeft(
          "甲😀乙",
          2),
      "😀乙");
}

TEST(ZenzContextSelectorTest,
     LeftZeroBudgetIsEmpty) {
  const ZenzContextSelector selector;

  EXPECT_TRUE(
      selector.SelectLeft(
          "日本語",
          0).empty());
}

}  // namespace
}  // namespace session
}  // namespace mozc
