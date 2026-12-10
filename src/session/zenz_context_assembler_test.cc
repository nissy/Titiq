#include "session/zenz_context_assembler.h"

#include "testing/gunit.h"

namespace mozc {
namespace session {
namespace {

TEST(ZenzContextAssemblerTest,
     TakesCharacterBudgetFromTheEnd) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("甲乙丙丁", 2);

  EXPECT_EQ(
      result.prompt_context,
      "丙丁");

  EXPECT_TRUE(
      result.allowed_for_prompt);
}

TEST(ZenzContextAssemblerTest,
     CrossesSingleLineBreakWithinParagraph) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("前の行\n現在の文脈", 128);

  EXPECT_EQ(
      result.prompt_context,
      "前の行\n現在の文脈");

  EXPECT_TRUE(
      result.allowed_for_prompt);

  EXPECT_EQ(
      result.reason,
      "context_allowed");
}

TEST(ZenzContextAssemblerTest,
     CrossesSingleCrLfWithinParagraph) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("前の行\r\n現在の文脈", 128);

  EXPECT_EQ(
      result.prompt_context,
      "前の行\r\n現在の文脈");

  EXPECT_TRUE(
      result.allowed_for_prompt);
}

TEST(ZenzContextAssemblerTest,
     StopsAtBlankLine) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("前の段落\n\n現在の文脈", 128);

  EXPECT_EQ(
      result.prompt_context,
      "現在の文脈");

  EXPECT_TRUE(
      result.allowed_for_prompt);
}

TEST(ZenzContextAssemblerTest,
     StopsAtWhitespaceOnlyBlankLine) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("前の段落\n \t\n現在の文脈", 128);

  EXPECT_EQ(
      result.prompt_context,
      "現在の文脈");

  EXPECT_TRUE(
      result.allowed_for_prompt);
}

TEST(ZenzContextAssemblerTest,
     KeepsPrecedingSentenceInsideCurrentParagraph) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("方式Aを提案した。その方法では", 128);

  EXPECT_EQ(
      result.prompt_context,
      "方式Aを提案した。その方法では");

  EXPECT_TRUE(
      result.allowed_for_prompt);
}

TEST(ZenzContextAssemblerTest,
     BudgetIsAppliedAfterParagraphSelection) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("前の段落\n\n甲乙丙丁", 2);

  EXPECT_EQ(
      result.prompt_context,
      "丙丁");

  EXPECT_TRUE(
      result.allowed_for_prompt);
}

TEST(ZenzContextAssemblerTest,
     PreservesUnicodeCharacterBoundaries) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("甲😀乙", 2);

  EXPECT_EQ(
      result.prompt_context,
      "😀乙");
}

TEST(ZenzContextAssemblerTest,
     ZeroLimitProducesEmptyContext) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("日本語", 0);

  EXPECT_TRUE(
      result.prompt_context.empty());

  EXPECT_EQ(
      result.context_class,
      "empty");

  EXPECT_EQ(
      result.reason,
      "empty_context");
}

TEST(ZenzContextAssemblerTest,
     RejectsSensitiveContext) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("パスワードを変更", 128);

  EXPECT_TRUE(
      result.prompt_context.empty());

  EXPECT_EQ(
      result.context_class,
      "sensitive_like");

  EXPECT_FALSE(
      result.allowed_for_prompt);

  EXPECT_EQ(
      result.reason,
      "sensitive_context_rejected");
}

TEST(ZenzContextAssemblerTest,
     SelectionStillOccursBeforeSanitizerClassification) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("token=abcdef 日本語", 3);

  EXPECT_EQ(
      result.prompt_context,
      "日本語");

  EXPECT_EQ(
      result.context_class,
      "japanese_only");

  EXPECT_TRUE(
      result.allowed_for_prompt);

  EXPECT_EQ(
      result.reason,
      "context_allowed");
}

TEST(ZenzContextAssemblerTest,
     ParagraphSelectionCanExcludeEarlierSensitiveText) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("password=secret\n\n現在の安全な文脈", 128);

  EXPECT_EQ(
      result.prompt_context,
      "現在の安全な文脈");

  EXPECT_TRUE(
      result.allowed_for_prompt);

  EXPECT_EQ(
      result.reason,
      "context_allowed");
}

TEST(ZenzContextAssemblerTest,
     SelectedCurrentParagraphStillReceivesPrivacyProtection) {
  const ZenzAssembledContext result =
      ZenzContextAssembler().Assemble("前の段落\n\npasswordを変更", 128);

  EXPECT_TRUE(
      result.prompt_context.empty());

  EXPECT_EQ(
      result.context_class,
      "sensitive_like");

  EXPECT_FALSE(
      result.allowed_for_prompt);

  EXPECT_EQ(
      result.reason,
      "sensitive_context_rejected");
}

}  // namespace
}  // namespace session
}  // namespace mozc
