// Copyright 2010-2026, Google Inc.
// All rights reserved.

#include "session/zenz_prompt_builder.h"

#include <string>

#include "testing/gunit.h"

namespace mozc {
namespace session {
namespace {

constexpr char kZenzReadingBegin[] = "\xEE\xB8\x80";       // U+EE00
constexpr char kZenzOutputBegin[] = "\xEE\xB8\x81";        // U+EE01
constexpr char kZenzContextBegin[] = "\xEE\xB8\x82";       // U+EE02
constexpr char kZenzProfileBegin[] = "\xEE\xB8\x83";       // U+EE03
constexpr char kZenzTopicBegin[] = "\xEE\xB8\x84";         // U+EE04
constexpr char kZenzStyleBegin[] = "\xEE\xB8\x85";         // U+EE05
constexpr char kZenzSettingsBegin[] = "\xEE\xB8\x86";      // U+EE06

TEST(ZenzPromptBuilderTest, ForATextOnlyWhatIsBeforeIt) {
  const ZenzPromptBuilder builder;
  EXPECT_EQ(builder.BuildForText(""), kZenzContextBegin);
  EXPECT_EQ(builder.BuildForText(std::string("前") + kZenzReadingBegin + "文"),
            std::string(kZenzContextBegin) + "前文");
}

TEST(ZenzPromptBuilderCharacterizationTest,
     PreservesCurrentConditionFieldOrdering) {
  ZenzPromptOptions options;
  options.left_context = "left";
  options.profile = "profile";
  options.topic = "topic";
  options.style = "style";
  options.settings = "settings";

  const ZenzPromptBuilder builder;

  EXPECT_EQ(
      std::string(kZenzContextBegin) + "left" +
          kZenzProfileBegin + "profile" +
          kZenzTopicBegin + "topic" +
          kZenzStyleBegin + "style" +
          kZenzSettingsBegin + "settings" +
          kZenzReadingBegin + "reading" +
          kZenzOutputBegin,
      builder.Build("reading", options));
}

TEST(ZenzPromptBuilderCharacterizationTest,
     CurrentCrLfNormalizationProducesTwoSpaces) {
  ZenzPromptOptions options;
  options.left_context = "left\r\nright";

  const ZenzPromptBuilder builder;

  EXPECT_EQ(
      std::string(kZenzContextBegin) + "left  right" +
          kZenzReadingBegin + "reading" +
          kZenzOutputBegin,
      builder.Build("reading", options));
}

TEST(ZenzPromptBuilderCharacterizationTest,
     RemovesInjectedZenzControlCodepointsFromConditions) {
  ZenzPromptOptions options;
  options.left_context =
      std::string("a") + kZenzReadingBegin + "b";
  options.profile =
      std::string("e") + kZenzOutputBegin + "f";

  const ZenzPromptBuilder builder;

  EXPECT_EQ(
      std::string(kZenzContextBegin) + "ab" +
          kZenzProfileBegin + "ef" +
          kZenzReadingBegin + "reading" +
          kZenzOutputBegin,
      builder.Build("reading", options));
}

TEST(ZenzPromptBuilderCharacterizationTest,
     CurrentUnsafeControlHandlingPreservesWhitespaceAsSpaces) {
  ZenzPromptOptions options;
  options.left_context =
      std::string("a\tb\nc\rd") +
      "\x01" +
      "e" +
      "\x7F" +
      "f";

  const ZenzPromptBuilder builder;

  EXPECT_EQ(
      std::string(kZenzContextBegin) + "a b c def" +
          kZenzReadingBegin + "reading" +
          kZenzOutputBegin,
      builder.Build("reading", options));
}

TEST(ZenzPromptBuilderCharacterizationTest,
     ConditionHintsAreLimitedToSixtyFourCharacters) {
  ZenzPromptOptions options;
  options.profile = std::string(65, 'p');
  options.topic = std::string(64, 't');

  const ZenzPromptBuilder builder;

  EXPECT_EQ(
      std::string(kZenzContextBegin) +
          kZenzProfileBegin + std::string(64, 'p') +
          kZenzTopicBegin + std::string(64, 't') +
          kZenzReadingBegin + "reading" +
          kZenzOutputBegin,
      builder.Build("reading", options));
}

TEST(ZenzPromptBuilderCharacterizationTest,
     LeftContextIsNotLengthLimitedByPromptBuilder) {
  ZenzPromptOptions options;
  options.left_context = std::string(80, 'l');

  const ZenzPromptBuilder builder;

  EXPECT_EQ(
      std::string(kZenzContextBegin) + std::string(80, 'l') +
          kZenzReadingBegin + "reading" +
          kZenzOutputBegin,
      builder.Build("reading", options));
}

}  // namespace
}  // namespace session
}  // namespace mozc
